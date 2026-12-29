//! Scores files by path, wording and reported messages.

use std::cmp::Ordering;
use std::collections::HashSet;
use std::time::Instant;

use indexmap::IndexSet;
use memchr::{memchr_iter, memmem};

use super::wording::is_stop_word;
use super::{Frames, base_name, first_chars, is_ident, is_manifest, is_space, is_test, is_word};
use super::{stem, suffix};
use crate::files::{CODE, CONFIG, CONFIG_NAMES, Root, words};

const MAX_SCAN_BYTES: usize = 32_000_000;
const MAX_FOCUS: usize = 6;
const MAX_REASON_CHARS: usize = 300;
const MAX_RECEIVER_CHARS: usize = 80;

/// Words that come right before the name they define.
const DEFINING: [&str; 21] = [
    "def",
    "class",
    "function",
    "func",
    "fn",
    "fun",
    "const",
    "let",
    "var",
    "val",
    "type",
    "interface",
    "struct",
    "enum",
    "trait",
    "module",
    "object",
    "sub",
    "table",
    "model",
    "function*",
];

#[derive(Debug)]
pub(super) struct Ranked {
    score: f64,
    pub path: String,
    pub why: String,
    /// Line numbers worth showing, most useful first.
    pub focus: Vec<usize>,
}

impl Ranked {
    pub fn best_first(&self, other: &Self) -> Ordering {
        other
            .score
            .total_cmp(&self.score)
            .then_with(|| self.path.cmp(&other.path))
    }
}

/// Score every file that has evidence, best first.
pub(super) fn rank(
    root: &Root,
    paths: &[String],
    frames: &Frames,
    terms: &[(&str, f64)],
    phrases: &[String],
    deadline: Instant,
) -> Vec<Ranked> {
    let terms: Vec<Term> = terms
        .iter()
        .map(|&(text, weight)| Term::new(text, weight))
        .collect();
    let unique: IndexSet<&str> = paths
        .iter()
        .chain(frames.keys())
        .map(String::as_str)
        .collect();
    let mut candidates: Vec<Candidate> = unique
        .into_iter()
        .map(|path| Candidate::new(path, frames, &terms))
        .collect();
    // Spend the byte budget on the strongest paths first.
    candidates.sort_unstable_by(Candidate::scan_first);

    let phrases: Vec<_> = phrases.iter().map(memmem::Finder::new).collect();
    let mut hits = Vec::new();
    let mut scanned = 0;
    for (at, candidate) in candidates.iter().enumerate() {
        if scanned >= MAX_SCAN_BYTES || Instant::now() >= deadline {
            break;
        }
        if let Some((text, _)) = root.load(candidate.path) {
            scanned += text.len();
            hits.push(Hit::new(at, &text, &terms, &phrases));
        }
    }

    let mut files = vec![0_usize; terms.len()];
    for &(term, _) in hits.iter().flat_map(|hit| &hit.mentions) {
        files[term] += 1;
    }
    // A term without files gets an infinite value, which no file then uses.
    let rarity: Vec<f64> = (terms.iter().zip(files))
        .map(|(term, files)| term.weight * (1.0 + hits.len() as f64 / files as f64).ln())
        .collect();

    let mut ranked: Vec<Ranked> = (hits.iter())
        .filter_map(|hit| candidates[hit.candidate].judge(hit, frames, &terms, &rarity))
        .collect();
    ranked.sort_by(Ranked::best_first);
    ranked
}

/// One search term, prepared once for all files.
struct Term<'a> {
    text: &'a str,
    weight: f64,
    /// Letters and digits only, to compare with file names.
    squashed: String,
    /// The meaningful words of the term, in the singular.
    words: Vec<String>,
    lower: String,
    /// A plain word also matches its plural and longer names: workers, worker_id.
    plain: bool,
    finder: memmem::Finder<'static>,
    first_len: usize,
}

impl<'a> Term<'a> {
    fn new(text: &'a str, weight: f64) -> Self {
        let lower = text.to_lowercase();
        let plain = lower == text
            && text.contains(char::is_lowercase)
            && text.chars().all(char::is_alphabetic);
        let needle = if plain { singular(&lower) } else { &lower };
        let mut words: Vec<String> = (words(text).iter())
            .filter(|word| word.len() > 2 && !is_stop_word(word))
            .map(|word| singular(word).to_owned())
            .collect();
        words.dedup();
        Self {
            text,
            weight,
            squashed: squash(text),
            words,
            plain,
            finder: memmem::Finder::new(needle).into_owned(),
            first_len: lower.chars().next().map_or(1, char::len_utf8),
            lower,
        }
    }

    fn matches_path(&self, stem: &str, bare: &str, path_words: &HashSet<&str>) -> Option<f64> {
        if self.squashed.len() > 2 && (self.squashed == stem || self.squashed == bare) {
            Some(6.0 + 2.0 * self.weight)
        } else if !self.words.is_empty()
            && self
                .words
                .iter()
                .all(|word| path_words.contains(word.as_str()))
        {
            Some(2.0 + self.weight)
        } else {
            None
        }
    }

    /// Find the first mention and the first definition in lower-case text.
    fn locate(&self, text: &str) -> (Option<usize>, Option<usize>) {
        let mut mention = None;
        let mut from = 0;
        while let Some(offset) = self.finder.find(&text.as_bytes()[from..]) {
            let at = from + offset;
            if mention.is_none() && self.is_whole(text, at) {
                mention = Some(at);
            }
            if self.is_complete(text, at)
                && let Some(start) = definition_start(&text[..at])
            {
                return (mention, Some(start));
            }
            // Matches can overlap, so continue one character later.
            from = at + self.first_len;
        }
        (mention, None)
    }

    /// Accept a match only where a name starts, and where it ends unless plain.
    fn is_whole(&self, text: &str, at: usize) -> bool {
        let above = &text[..at];
        if self.plain {
            !above.ends_with(|c: char| c.is_ascii_alphanumeric() || c == '$')
        } else {
            !above.ends_with(is_ident) && self.is_complete(text, at)
        }
    }

    /// The full term is here and no longer name continues it.
    fn is_complete(&self, text: &str, at: usize) -> bool {
        text[at..]
            .strip_prefix(&self.lower)
            .is_some_and(|rest| !rest.starts_with(is_ident))
    }
}

/// Return where the definition of the name that follows `above` starts.
pub(super) fn definition_start(above: &str) -> Option<usize> {
    let head = above.trim_end_matches(is_space);
    if head.len() < above.len()
        && let Some(start) = defining_word(head)
    {
        return Some(start);
    }
    // Go puts a receiver between "func" and the name of a method.
    let receiver = head.strip_suffix(')')?;
    let mut found = None;
    for (distance, (at, c)) in receiver.char_indices().rev().enumerate() {
        if c == '(' {
            let outer = &receiver[..at];
            let head = outer.trim_end_matches(is_space);
            if head.len() < outer.len() {
                found = defining_word(head).or(found);
            }
        }
        if distance >= MAX_RECEIVER_CHARS || matches!(c, ')' | '\n') {
            break;
        }
    }
    found
}

/// Return where a trailing "def", "class" or similar word starts.
fn defining_word(head: &str) -> Option<usize> {
    let name = head.strip_suffix('*').unwrap_or(head);
    // The longest defining word has 9 letters, so 10 show that a word is longer.
    let letters = name
        .char_indices()
        .rev()
        .take(10)
        .take_while(|&(_, c)| is_word(c));
    let (start, _) = letters.last()?;
    DEFINING.contains(&&head[start..]).then_some(start)
}

struct Candidate<'a> {
    path: &'a str,
    /// The place in the frames, or their number for any other file.
    position: usize,
    score: f64,
    /// The terms that the path matches.
    matched: Vec<usize>,
}

impl<'a> Candidate<'a> {
    fn new(path: &'a str, frames: &Frames, terms: &[Term]) -> Self {
        let name = squash(stem(path));
        let bare = without_test_marks(&name);
        let path_words = words(path);
        let path_words: HashSet<&str> = path_words.iter().map(|word| singular(word)).collect();
        let mut score = 0.0;
        let mut matched = Vec::new();
        for (at, term) in terms.iter().enumerate() {
            if let Some(points) = term.matches_path(&name, bare, &path_words) {
                score += points;
                matched.push(at);
            }
        }
        let position = frames.get_index_of(path).unwrap_or(frames.len());
        Self {
            path,
            position,
            score,
            matched,
        }
    }

    fn scan_first(&self, other: &Self) -> Ordering {
        (self.position.cmp(&other.position))
            .then_with(|| other.score.total_cmp(&self.score))
            .then_with(|| self.depth().cmp(&other.depth()))
            .then_with(|| self.path.cmp(other.path))
    }

    fn depth(&self) -> usize {
        self.path.matches('/').count()
    }

    /// Combine all evidence about one file. Return nothing when there is none.
    fn judge(&self, hit: &Hit, frames: &Frames, terms: &[Term], rarity: &[f64]) -> Option<Ranked> {
        let weigh = |found: &[(usize, usize)]| sum(found.iter().map(|&(term, _)| rarity[term]));
        let mut score = self.score + weigh(&hit.mentions) + 1.5 * weigh(&hit.definitions);
        score += 15.0 * hit.messages.len() as f64;
        let reported = frames.get(self.path);
        if reported.is_some() {
            score += 100.0 - self.position.min(50) as f64;
        }
        if is_manifest(self.path) {
            score += 1.0 / (1 + self.depth()) as f64;
        }
        if score <= 0.0 {
            return None;
        }

        let mut mentions = hit.mentions.clone();
        mentions.sort_by(|a, b| rarity[b.0].total_cmp(&rarity[a.0]));
        let mut definitions = hit.definitions.clone();
        definitions.sort_by(|a, b| rarity[b.0].total_cmp(&rarity[a.0]));
        let lines = (reported.into_iter().flatten().copied())
            .chain(hit.messages.iter().copied())
            .chain(definitions.iter().chain(&mentions).map(|&(_, line)| line));
        let mut focus = Vec::with_capacity(MAX_FOCUS);
        for line in lines {
            if focus.len() == MAX_FOCUS {
                break;
            }
            if !focus.contains(&line) {
                focus.push(line);
            }
        }

        let name = |term: usize| terms[term].text;
        let defined: Vec<&str> = definitions.iter().map(|&(term, _)| name(term)).collect();
        let others: Vec<&str> = (mentions.iter().map(|&(term, _)| name(term)))
            .filter(|term| !defined.contains(term))
            .collect();
        let matched: Vec<&str> = self.matched.iter().map(|&term| name(term)).collect();
        let why = describe(
            self.path,
            reported,
            !hit.messages.is_empty(),
            &defined,
            &matched,
            &others,
        );
        Some(Ranked {
            score,
            path: self.path.to_owned(),
            why,
            focus,
        })
    }
}

/// What one file says. Terms are positions in the term list, with a line number.
struct Hit {
    candidate: usize,
    mentions: Vec<(usize, usize)>,
    definitions: Vec<(usize, usize)>,
    messages: Vec<usize>,
}

impl Hit {
    fn new(candidate: usize, text: &str, terms: &[Term], phrases: &[memmem::Finder]) -> Self {
        let lower = text.to_lowercase();
        let mut mentions = Vec::new();
        let mut definitions = Vec::new();
        for (at, term) in terms.iter().enumerate() {
            let (mention, definition) = term.locate(&lower);
            mentions.extend(mention.map(|offset| (at, line_at(&lower, offset))));
            definitions.extend(definition.map(|offset| (at, line_at(&lower, offset))));
        }
        let messages = (phrases.iter())
            .filter_map(|phrase| phrase.find(text.as_bytes()))
            .map(|offset| line_at(text, offset))
            .collect();
        Self {
            candidate,
            mentions,
            definitions,
            messages,
        }
    }
}

fn line_at(text: &str, offset: usize) -> usize {
    memchr_iter(b'\n', &text.as_bytes()[..offset]).count() + 1
}

/// Add with compensation, so equal evidence ties whatever its order.
fn sum(values: impl Iterator<Item = f64>) -> f64 {
    let (total, lost) = values.fold((0.0_f64, 0.0_f64), |(total, lost), value| {
        let next = total + value;
        let error = if total.abs() >= value.abs() {
            (total - next) + value
        } else {
            (value - next) + total
        };
        (next, lost + error)
    });
    total + lost
}

fn singular(word: &str) -> &str {
    match word.strip_suffix('s') {
        Some(short) if !short.ends_with('s') && short.chars().nth(2).is_some() => short,
        _ => word,
    }
}

fn squash(name: &str) -> String {
    let lower = name.to_lowercase();
    lower
        .chars()
        .filter(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
        .collect()
}

/// "testinvoice", "invoicetest" and "invoicespecs" are all about "invoice".
fn without_test_marks(name: &str) -> &str {
    let name = name.strip_prefix("test").unwrap_or(name);
    let marks = ["tests", "specs", "test", "spec"];
    marks
        .iter()
        .find_map(|mark| name.strip_suffix(mark))
        .unwrap_or(name)
}

fn describe(
    path: &str,
    reported: Option<&Vec<usize>>,
    has_message: bool,
    defined: &[&str],
    matched: &[&str],
    mentioned: &[&str],
) -> String {
    let suffix = suffix(path);
    let language = CODE
        .iter()
        .find(|(known, _)| *known == suffix)
        .map(|(_, language)| *language);
    let is_config = CONFIG.contains(&suffix.as_str())
        || CONFIG_NAMES.contains(&base_name(path).to_lowercase().as_str())
        || language.is_none() && !suffix.is_empty();
    let label = if is_config {
        "Config".to_owned()
    } else {
        let role = if is_test(path) { "test" } else { "source" };
        format!("{} {role}", language.unwrap_or("Script"))
    };

    let first = |names: &[&str], limit: usize| names[..names.len().min(limit)].join(", ");
    let mut reasons = Vec::new();
    match reported.map(Vec::as_slice) {
        None => {}
        Some([]) => reasons.push("named in the report".to_owned()),
        Some(lines) => {
            let lines: Vec<String> = lines.iter().take(4).map(usize::to_string).collect();
            reasons.push(format!("named in the report at line {}", lines.join(", ")));
        }
    }
    if has_message {
        reasons.push("contains the reported message".to_owned());
    }
    if !defined.is_empty() {
        reasons.push(format!("defines {}", first(defined, 3)));
    }
    if !matched.is_empty() {
        reasons.push(format!("path matches {}", first(matched, 3)));
    }
    if !mentioned.is_empty() {
        reasons.push(format!("mentions {}", first(mentioned, 4)));
    }
    if reasons.is_empty() {
        reasons.push("project manifest".to_owned());
    }
    first_chars(
        &format!("{label}: {}", reasons.join("; ")),
        MAX_REASON_CHARS,
    )
    .to_owned()
}
