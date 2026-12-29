//! Takes search terms and messages from the wording that is left of a report.

use std::collections::HashSet;
use std::sync::LazyLock;

use indexmap::{IndexMap, IndexSet};
use regex::Regex;

use super::mentions::{self, Mention, Place};
use super::resolve::Resolver;
use super::{INSIDE, base_name, is_ident, is_space, pattern, stem};

const MAX_TERMS: usize = 48;
const MAX_PHRASES: usize = 8;
const MAX_ERRORS: usize = 4;
const MAX_IDENT_CHARS: usize = 80;

static ERROR_LINE: LazyLock<Regex> = LazyLock::new(|| {
    pattern(concat!(
        r"(?:^|[^\p{L}\p{N}_])",
        r"(?:[\p{L}\p{N}_]*(?i:error|exception)|(?i:panic|assert)[\p{L}\p{N}_]*",
        r"|(?i:fatal|expected|fail(?:ed|ure)?))",
        r"(?:[^\p{L}\p{N}_]|$)",
    ))
});
static ERROR_TEXT: LazyLock<Regex> =
    LazyLock::new(|| pattern(r"(?:Error|Exception|panic|fatal)[\p{L}\p{N}_]*: [^\n]{8,160}"));
static GO_FUNCTION: LazyLock<Regex> = LazyLock::new(|| pattern(r"^(?:\S+\(.*\)$|created by )"));
static RUST_FUNCTION: LazyLock<Regex> = LazyLock::new(|| pattern(r"^\s*\d+: +\S+$"));

static STOP: LazyLock<HashSet<&str>> = LazyLock::new(|| {
    "
    the and for are was were why how what when where which who does did not with without from
    into this that these those then than have has had can cannot could should would will its
    our you your they them there here some any all but only just also after before because
    get gets got set use used uses using make makes made run runs running new old
    error errors exception traceback most recent call last file files line lines test tests
    testing failed fails failing failure fail pass passed expected received actual assert
    assertion undefined null none true false self return returns import code source bug issue
    broken wrong work works working find fix cause caused happen happens problem usr lib app
    node_modules internal site packages python node native module modules object function
    string number type value values process typeerror valueerror keyerror attributeerror
    referenceerror syntaxerror runtimeerror indexerror nameerror importerror oserror
    assertionerror modulenotfounderror rangeerror nullpointerexception properties property
    "
    .split_whitespace()
    .collect()
});

/// True for a word too common to say anything about a file.
pub(super) fn is_stop_word(word: &str) -> bool {
    STOP.contains(word)
}

/// A report without its foreign stack frames.
pub(super) struct Wording {
    /// The text without its paths. Folders such as src say nothing about relevance.
    pub bare: String,
    /// The text with its paths.
    pub full: String,
}

/// Drop foreign stack frames from a report.
///
/// `keep_names` leaves the stem of a path the user typed, because it can name a
/// file that was moved or renamed.
pub(super) fn without_foreign<'a>(
    text: &str,
    mentions: &'a [Mention],
    resolver: &mut Resolver<'a>,
    keep_names: bool,
) -> Wording {
    let mut bare: Vec<String> = Vec::new();
    let mut full: Vec<&str> = Vec::new();
    let mut left = mentions;
    let mut start = 0;
    let mut source_indent = None;
    for line in text.split('\n') {
        let line_start = start;
        let stop = line_start + line.len();
        start = stop + 1;
        let here;
        (here, left) = left.split_at(left.partition_point(|mention| mention.span.start < stop));

        let indent = line.len() - line.trim_start_matches(is_space).len();
        if source_indent.is_some_and(|frame| indent > frame) {
            continue; // Python prints the source of the frame below it.
        }
        source_indent = None;

        let named: Vec<(&Mention, bool)> = (here.iter())
            .filter(|mention| mention.known_type || mention.is_external())
            .map(|mention| (mention, is_foreign(mention, resolver)))
            .collect();
        let all_foreign = named.iter().all(|&(_, foreign)| foreign);
        if all_foreign
            && is_frame(line, line_start, here)
            && (!named.is_empty() || mentions::is_runtime_frame(line))
        {
            if line.trim_start_matches(is_space).starts_with("File ") {
                source_indent = Some(indent);
            }
            if full
                .last()
                .is_some_and(|above| names_function_of(above, line))
            {
                bare.pop();
                full.pop();
            }
            continue;
        }

        let mut rest = String::with_capacity(line.len());
        let mut position = line_start;
        for (mention, foreign) in named {
            rest.push_str(&text[position..mention.span.start]);
            rest.push(' ');
            if keep_names && !foreign {
                rest.push_str(stem(&mention.path));
            }
            rest.push(' ');
            position = mention.span.end;
        }
        rest.push_str(&text[position..stop]);
        bare.push(rest);
        full.push(line);
    }
    Wording {
        bare: bare.join("\n"),
        full: full.join("\n"),
    }
}

/// A path is foreign when it is installed code or belongs to another project.
fn is_foreign<'a>(mention: &'a Mention, resolver: &mut Resolver<'a>) -> bool {
    if mention.is_external() {
        return true;
    }
    let from_package = mention.named_package().is_some();
    if mention.place != Place::Absolute && !from_package || resolver.find(mention).is_some() {
        return false;
    }
    mention.place == Place::Absolute || {
        let name = stem(base_name(&mention.path));
        !resolver.ambiguous.iter().any(|known| known == name)
    }
}

fn is_frame(line: &str, line_start: usize, here: &[Mention]) -> bool {
    mentions::starts_like_frame(line)
        || here.first().is_some_and(|mention| {
            let before = &line[..mention.span.start - line_start];
            before.chars().all(is_space)
                && mentions::ends_like_frame(&line[mention.span.end - line_start..])
        })
}

/// Go and Rust print the function on the line above its path.
fn names_function_of(above: &str, line: &str) -> bool {
    let is_go = line.starts_with("\t/");
    let path = line.trim_start_matches(is_space);
    let is_rust = path.len() < line.len() && path.starts_with("at /");
    is_go && GO_FUNCTION.is_match(above) || is_rust && RUST_FUNCTION.is_match(above)
}

/// Weigh the words that can identify code. The strongest term comes first.
pub(super) fn terms<'a>(
    question: &'a str,
    failure: &'a str,
    stems: impl Iterator<Item = &'a str>,
) -> Vec<(&'a str, f64)> {
    struct Weight {
        relevance: f64,
        /// Decides which terms survive the limit.
        urgency: f64,
    }
    let mut weights: IndexMap<&str, Weight> = IndexMap::new();
    let mut add = |word: &'a str, relevance: f64, boost: f64| {
        let lower = word.to_lowercase();
        if word.chars().nth(2).is_none()
            || is_stop_word(&lower)
            || matches!(lower.as_str(), "index" | "main" | "__init__")
        {
            return;
        }
        let weight = weights.entry(word).or_insert(Weight {
            relevance: 0.0,
            urgency: 0.0,
        });
        weight.relevance = weight.relevance.max(relevance);
        weight.urgency = weight.urgency.max(relevance * boost);
    };

    // Equal terms keep this order when the limit applies: the end of a log comes first.
    let asked = question.split('\n').map(|line| (line, 1.5, 2.0));
    let reported = (failure.rsplit('\n'))
        .map(|line| (line, 1.0, if ERROR_LINE.is_match(line) { 2.0 } else { 1.0 }));
    for (line, factor, boost) in asked.chain(reported) {
        for (word, called) in identifiers(line) {
            let base = if called || is_code_like(word) {
                5.0
            } else {
                1.0
            };
            add(word, base * factor, boost);
        }
    }
    for stem in stems {
        add(stem, 3.0, 4.0);
    }

    let mut kept: Vec<(&str, Weight)> = weights.into_iter().collect();
    kept.sort_by(|(_, a), (_, b)| b.urgency.total_cmp(&a.urgency));
    kept.truncate(MAX_TERMS);
    kept.sort_by(|(_, a), (_, b)| b.relevance.total_cmp(&a.relevance));
    kept.into_iter()
        .map(|(word, weight)| (word, weight.relevance))
        .collect()
}

/// Every identifier of 3 to 80 characters, and whether a "(" follows it.
pub(super) fn identifiers(line: &str) -> impl Iterator<Item = (&str, bool)> {
    let mut rest = line;
    std::iter::from_fn(move || {
        loop {
            let start = rest.find(|c: char| c.is_ascii_alphabetic() || matches!(c, '_' | '$'))?;
            let tail = &rest[start..];
            let mut length = 0;
            let mut end = 0;
            for c in tail
                .chars()
                .take(MAX_IDENT_CHARS)
                .take_while(|&c| is_ident(c))
            {
                length += 1;
                end += c.len_utf8();
            }
            let word;
            (word, rest) = tail.split_at(end);
            if length > 2 {
                return Some((word, rest.starts_with('(')));
            }
        }
    })
}

/// snake_case and camelCase names come from code, not from prose.
fn is_code_like(word: &str) -> bool {
    word.trim_matches('_').contains('_')
        || word.as_bytes().windows(2).any(|pair| {
            (pair[0].is_ascii_lowercase() || pair[0].is_ascii_digit())
                && pair[1].is_ascii_uppercase()
        })
}

/// Return reported messages. The latest ones come first, so a long log keeps them.
pub(super) fn phrases(question: &str, failure: &str) -> Vec<String> {
    let text = format!("{question}\n{failure}");
    let errors: Vec<&str> = (ERROR_TEXT.find_iter(&text))
        .filter_map(|error| error.as_str().split_once(": "))
        .map(|(_, message)| message)
        .collect();
    let found: IndexSet<&str> = (errors.into_iter().rev().take(MAX_ERRORS))
        .chain(quoted(question))
        .chain(quoted(failure).into_iter().rev())
        .map(|phrase| phrase.trim_matches(is_space))
        .filter(|phrase| phrase.contains(' ') && !phrase.contains(INSIDE))
        .collect();
    found
        .into_iter()
        .take(MAX_PHRASES)
        .map(str::to_owned)
        .collect()
}

/// Every text of 8 to 120 characters between two equal quotes on one line.
pub(super) fn quoted(text: &str) -> Vec<&str> {
    let mut found = Vec::new();
    let mut rest = text;
    while let Some(open) = rest.find(['"', '\'', '`']) {
        let quote = char::from(rest.as_bytes()[open]);
        rest = &rest[open + 1..];
        let close = (rest.char_indices().take(121).enumerate())
            .find(|&(_, (_, c))| c == quote || c == '\n');
        if let Some((length, (end, c))) = close
            && c == quote
            && length >= 8
        {
            found.push(&rest[..end]);
            rest = &rest[end + 1..];
        }
    }
    found
}
