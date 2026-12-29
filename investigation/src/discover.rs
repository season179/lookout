//! Maps a question and a failure report to the files most likely to explain it.
//!
//! The report is parsed once into mentions. Each mention resolves to at most one
//! repository file, and the wording that is left ranks the other files. Every
//! step has a fixed limit, so a long or hostile log cannot stall the search.

mod mentions;
mod rank;
mod resolve;
#[cfg(test)]
mod tests;
mod wording;

use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::LazyLock;
use std::time::{Duration, Instant};

use indexmap::IndexMap;
use memchr::memmem;
use regex::Regex;

use crate::files::{MANIFESTS, Root};
use mentions::Mention;
use rank::Ranked;
use resolve::Resolver;

const MAX_FILES: usize = 48;
const MAX_MANIFESTS: usize = 4;
const MAX_SECONDS: Duration = Duration::from_secs(10);
const MAX_QUESTION_CHARS: usize = 20_000;
const MAX_FAILURE_CHARS: usize = 80_000;
/// Frames that keep their place whatever the other files score.
const LATE_FRAMES: usize = 24;
const LATE_AMBIGUOUS: usize = 8;

/// Replaces the repository's own absolute path before a report is parsed.
const INSIDE: char = '\x01';

static TERMINAL_COLOR: LazyLock<Regex> = LazyLock::new(|| pattern(r"\x1b\[[0-9;:]*m"));

/// Files that the report names, best first, with the reported line numbers.
type Frames = IndexMap<String, Vec<usize>>;

/// The chosen files, best first, plus what `read` and the planner need to know.
#[derive(Debug, Default)]
pub struct Found {
    /// A short reason for each file.
    pub reasons: IndexMap<String, String>,
    /// The files that the report itself names.
    pub frame_keys: Vec<String>,
    /// True when the report named an exact test and source, so nothing was scanned.
    pub fast_path: bool,
    /// The lines worth showing for each file, most useful first.
    pub focus: HashMap<String, Vec<usize>>,
}

/// Return up to 48 likely relevant files, best first, with a reason for each.
pub fn discover(root: &Root, question: &str, failure: &str, truncated: bool) -> Found {
    let deadline = Instant::now() + MAX_SECONDS;
    discover_until(root, question, failure, truncated, deadline)
}

fn discover_until(
    root: &Root,
    question: &str,
    failure: &str,
    truncated: bool,
    deadline: Instant,
) -> Found {
    let (question, question_cut) = clip(question, MAX_QUESTION_CHARS);
    let (failure, failure_cut) = clip(failure, MAX_FAILURE_CHARS);
    let question = mark_root(&TERMINAL_COLOR.replace_all(&question, ""), &root.name);
    let failure = mark_root(&TERMINAL_COLOR.replace_all(&failure, ""), &root.name);
    let asked = mentions::parse(&question);
    let reported = mentions::parse(&failure);

    // Prioritize the error line when a file also emitted earlier warnings.
    let evidence: Vec<Evidence> = (asked.iter().map(|mention| (true, mention)))
        .chain(reported.iter().filter(|m| m.stack).map(|m| (false, m)))
        .chain(reported.iter().filter(|m| !m.stack).map(|m| (false, m)))
        .map(|(asked, mention)| Evidence { asked, mention })
        .collect();

    // An explicit test + implementation stack needs no repository scan.
    let pair = if truncated || question_cut || failure_cut {
        None
    } else {
        resolve::exact_pair(root, &evidence)
    };
    let exact = pair.is_some();
    let paths = match &pair {
        Some(frames) => frames.keys().cloned().collect(),
        None => root.walk(deadline),
    };
    let mut resolver = Resolver::new(root, &paths, asked.iter().chain(&reported), deadline);
    let frames = pair.unwrap_or_else(|| resolver.frames(&evidence));

    let question = wording::without_foreign(&question, &asked, &mut resolver, true);
    let failure = wording::without_foreign(&failure, &reported, &mut resolver, false);
    let ambiguous = &resolver.ambiguous;
    let stems = (frames.keys().take(LATE_FRAMES).map(|key| stem(key))).chain(
        ambiguous[ambiguous.len().saturating_sub(LATE_AMBIGUOUS)..]
            .iter()
            .map(String::as_str),
    );
    let terms = wording::terms(&question.bare, &failure.bare, stems);
    let phrases = wording::phrases(&question.full, &failure.full);
    let ranked = rank::rank(root, &paths, &frames, &terms, &phrases, deadline);
    select(ranked, &frames, exact)
}

/// A mention, and whether the user typed it in the question.
struct Evidence<'a> {
    asked: bool,
    mention: &'a Mention,
}

/// Keep the best files, a few manifests and the leading frames within the limit.
fn select(ranked: Vec<Ranked>, frames: &Frames, exact: bool) -> Found {
    let mut manifests = Vec::new();
    let mut chosen = Vec::new();
    for item in ranked {
        if manifests.len() < MAX_MANIFESTS && is_manifest(&item.path) {
            manifests.push(item);
        } else {
            chosen.push(item);
        }
    }
    chosen.sort_by_key(|item| {
        frames
            .get_index_of(&item.path)
            .is_none_or(|at| at >= LATE_FRAMES)
    });
    chosen.truncate(MAX_FILES - manifests.len());
    chosen.append(&mut manifests);
    chosen.sort_by(Ranked::best_first);

    let mut found = Found::default();
    for item in chosen {
        found.focus.insert(item.path.clone(), item.focus);
        found.reasons.insert(item.path, item.why);
    }
    found.frame_keys = (frames.keys())
        .filter(|key| found.reasons.contains_key(*key))
        .cloned()
        .collect();
    found.fast_path = exact && found.frame_keys.len() == frames.len();
    found
}

/// Keep the start and the end of a long text. Say whether anything was cut.
fn clip(text: &str, limit: usize) -> (Cow<'_, str>, bool) {
    if text.len() <= limit || text.chars().count() <= limit {
        return (Cow::Borrowed(text), false);
    }
    let head = first_chars(text, limit / 2);
    let tail = last_chars(text, limit / 2);
    (Cow::Owned(format!("{head}\n{tail}")), true)
}

/// Replace the repository's own path, also when it is written without `/private`.
fn mark_root(text: &str, root: &str) -> String {
    let text = text.replace(INSIDE, " ");
    // On macOS /tmp and /var are links into /private. Search for the shorter
    // spelling, then widen the match when the prefix is there too.
    let (prefix, name) = match root.strip_prefix("/private") {
        Some(name) if name.starts_with('/') => ("/private", name),
        _ => ("", root),
    };
    let finder = memmem::Finder::new(name);
    let starts_path = |at: usize| !text[..at].ends_with(|c| is_word(c) || matches!(c, '.' | '-'));
    let mut marked = String::with_capacity(text.len());
    let (mut copied, mut from) = (0, 0);
    while let Some(offset) = finder.find(&text.as_bytes()[from..]) {
        let at = from + offset;
        let end = at + name.len();
        let wide = text[..at].strip_suffix(prefix).map(str::len);
        let start = (wide.into_iter().chain([at])).find(|&at| at >= copied && starts_path(at));
        match start {
            Some(start) if text[end..].starts_with(['/', '\\']) => {
                marked.push_str(&text[copied..start]);
                marked.push(INSIDE);
                (copied, from) = (end, end);
            }
            // The name starts with an ASCII slash, so the next byte is a boundary.
            _ => from = at + 1,
        }
    }
    marked.push_str(&text[copied..]);
    marked
}

// --- Shared text rules -----------------------------------------------------

fn pattern(source: &str) -> Regex {
    Regex::new(source).expect("the pattern is a valid constant")
}

fn is_word(c: char) -> bool {
    c == '_' || c.is_alphanumeric()
}

/// A character that can continue an identifier in any of the known languages.
fn is_ident(c: char) -> bool {
    c == '$' || is_word(c)
}

/// Whitespace, including the four ASCII separators that logs can contain.
fn is_space(c: char) -> bool {
    c.is_whitespace() || matches!(c, '\x1c'..='\x1f')
}

fn first_chars(text: &str, limit: usize) -> &str {
    match text.char_indices().nth(limit) {
        Some((end, _)) => &text[..end],
        None => text,
    }
}

fn last_chars(text: &str, limit: usize) -> &str {
    match text.char_indices().rev().take(limit).last() {
        Some((start, _)) => &text[start..],
        None => "",
    }
}

fn base_name(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}

/// The file name up to its first dot.
fn stem(path: &str) -> &str {
    base_name(path).split('.').next().unwrap_or_default()
}

/// The last extension in lower case with its dot, or nothing.
fn suffix(path: &str) -> String {
    let name = base_name(path);
    match name.rfind('.') {
        Some(at) if at > 0 => name[at..].to_lowercase(),
        _ => String::new(),
    }
}

fn is_manifest(path: &str) -> bool {
    MANIFESTS.contains(&base_name(path).to_lowercase().as_str())
}

fn is_test(path: &str) -> bool {
    static LOWER: LazyLock<Regex> =
        LazyLock::new(|| pattern(r"^test_|^conftest\.|[._-](?:test|spec)s?\."));
    static CAMEL: LazyLock<Regex> = LazyLock::new(|| pattern(r"[a-z0-9]Tests?\."));
    let lower = path.to_lowercase();
    let (folders, name) = lower.rsplit_once('/').unwrap_or(("", &lower));
    let in_test_folder = folders.split('/').any(|folder| {
        matches!(
            folder,
            "test" | "tests" | "spec" | "specs" | "__tests__" | "e2e"
        )
    });
    in_test_folder || LOWER.is_match(name) || CAMEL.is_match(base_name(path))
}
