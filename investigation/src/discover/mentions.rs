//! Finds every file-like name in a report and says where each one lives.

use std::cell::LazyCell;
use std::iter;
use std::ops::Range;
use std::sync::LazyLock;

use regex::Regex;

use super::{INSIDE, base_name, first_chars, is_space, is_word, last_chars, pattern};
use crate::files::{CODE, CONFIG, CONFIG_NAMES, dir_allowed, fold};

const MAX_NAME_CHARS: usize = 600;
const MAX_QUERY_CHARS: usize = 80;
const MAX_LINE_DIGITS: usize = 7;

/// JVM frames print a package and a bare file name.
const JVM: [&str; 5] = [".java", ".kt", ".kts", ".scala", ".groovy"];
const WORKTREE_DIRS: [&str; 4] = [".t3", ".worktrees", ".claude", ".codex"];

// `[\s\x1c-\x1f]` is whitespace and `[\p{L}\p{N}_]` a word character. A word
// boundary is spelled out, because `\b` is slow on text that is not ASCII.
static STACK_LINE: LazyLock<Regex> = LazyLock::new(|| {
    pattern(r"^[\s\x1c-\x1f]*(?:(?:at|from|in|File|❯)[\s\x1c-\x1f]|#?\d+:?[\s\x1c-\x1f])")
});
static FRAME_TAIL: LazyLock<Regex> = LazyLock::new(|| {
    pattern(concat!(
        r#"^["'`]?(?::\d+){0,2}"#,
        r"(?::[\s\x1c-\x1f]*in(?:[^\p{L}\p{N}_].*)?|[\s\x1c-\x1f]+\+0x[\p{L}\p{N}_]+)?",
        r"[\s\x1c-\x1f]*$",
    ))
});
static PYTEST_ERROR: LazyLock<Regex> = LazyLock::new(|| {
    pattern(concat!(
        r"^:\d+(?::\d+)?:[\s\x1c-\x1f]*",
        r"(?:$|(?:[\p{L}\p{N}_.]*(?:Error|Exception|Failure)|Failed|assert|ERROR|FAIL)",
        r"(?:[^\p{L}\p{N}_]|$))",
    ))
});
static WARNING_LINE: LazyLock<Regex> = LazyLock::new(|| {
    pattern(concat!(
        r"(?:^[\s\x1c-\x1f]*\[?(?i:warn(?:ing)?s?)",
        r"|:[\s\x1c-\x1f]*(?:[\p{L}\p{N}_]*(?i:warning)|(?i:warn)))",
        r"(?:[^\p{L}\p{N}_]|$)",
    ))
});
static RUNTIME_FRAME: LazyLock<Regex> = LazyLock::new(|| {
    pattern(r"(?:^|[^\p{L}\p{N}_])node:[a-z]|<frozen |\(<anonymous>\)|\[native code\]|\(native\)")
});
/// Installed packages, matched on a folded path that starts and ends in "/".
static PACKAGE_PATH: LazyLock<Regex> = LazyLock::new(|| {
    pattern(concat!(
        r"/(?:lib(?:64)?/python\d[^/]*|python\d[^/]*/lib(?:64)?|ruby/\d[^/]*|gems|goroot",
        r"|go/pkg/mod|go\d[\d.]*/src|[^/]+@v?\d[^/]*)/",
        r"|^/internal/(?:modules|process|main|bootstrap|streams|per_context|timers|deps|util|fs)",
        r"/.*\.js/",
    ))
});

/// Where a named path lives, judged before any matching.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(super) enum Place {
    /// Below the repository root, written as an absolute path.
    Inside,
    Relative,
    /// Served by a bundler or a local web server.
    Url,
    Absolute,
    /// Installed code, or a path that the reader must never open.
    Foreign,
    /// Built into the language runtime.
    Runtime,
}

#[derive(Debug)]
pub(super) struct Mention {
    /// Byte offsets in the report.
    pub span: Range<usize>,
    /// 0 when the report gives no usable line.
    pub line: usize,
    pub place: Place,
    /// Normal path pieces joined by "/". It can be empty.
    pub path: String,
    /// JVM frames name a package instead of folders. Joined by "/", or empty.
    pub package: Option<String>,
    /// False for a path-like name that only an exact match can confirm.
    pub known_type: bool,
    /// The line is a stack frame or an error location, not a warning.
    pub stack: bool,
}

impl Mention {
    pub fn is_external(&self) -> bool {
        matches!(self.place, Place::Foreign | Place::Runtime)
    }

    /// The package, when the frame gives one that is not empty.
    pub fn named_package(&self) -> Option<&str> {
        self.package.as_deref().filter(|name| !name.is_empty())
    }
}

/// Find every file-like name in the text, in order of appearance.
pub(super) fn parse(text: &str) -> Vec<Mention> {
    let mut found = Vec::new();
    let mut start = 0;
    let mut warnings = false;
    for row in text.split('\n') {
        if row.trim_start_matches(is_space).starts_with("==") {
            warnings = row.to_lowercase().contains("warnings summary");
        }
        parse_row(row, start, warnings, &mut found);
        start += row.len() + 1;
    }
    found
}

fn parse_row(row: &str, start: usize, warnings: bool, found: &mut Vec<Mention>) {
    let first = row.len() - row.trim_start_matches(is_space).len();
    // Few names carry a line number, so most rows never need these answers.
    let warning = LazyCell::new(|| warnings || WARNING_LINE.is_match(row));
    let stack_line = LazyCell::new(|| STACK_LINE.is_match(row));
    for run in runs(row) {
        let before = &row[..run.start];
        // Only protocol markers such as 'node:' need the immediate prefix.
        if before.ends_with("node:") {
            found.push(Mention {
                span: start + run.start..start + run.end,
                line: 0,
                place: Place::Runtime,
                path: String::new(),
                package: None,
                known_type: false,
                stack: false,
            });
            continue;
        }
        let token =
            first_chars(&row[run.clone()], MAX_NAME_CHARS).trim_end_matches(['.', ')', ']']);
        let known = file_name_end(token);
        let name = &token[..known.unwrap_or(token.len())];
        let end = run.start + name.len();
        let rest = &row[end..];
        let line = line_after(rest);
        if known.is_none() && !looks_like_file(name, line > 0) {
            continue;
        }
        let (caller, name) = name.split_at(open_bracket_end(name));
        let (place, path) = locate(&name.replace('\\', "/"), before);
        let package = (place == Place::Relative
            && !caller.is_empty()
            && !path.contains('/')
            && is_jvm(&path))
        .then(|| package_of(caller));
        let path_first =
            || run.start == first && (FRAME_TAIL.is_match(rest) || PYTEST_ERROR.is_match(rest));
        found.push(Mention {
            span: start + run.start..start + end,
            line,
            place,
            path,
            package,
            known_type: known.is_some(),
            stack: line > 0 && !*warning && (*stack_line || path_first()),
        });
    }
}

/// Split a row into unbroken runs of the characters that paths use.
fn runs(row: &str) -> impl Iterator<Item = Range<usize>> {
    let in_run = |c: char| {
        is_word(c)
            || matches!(
                c,
                '@' | '.' | '~' | '+' | '-' | '/' | '\\' | '[' | ']' | '(' | ')' | '$'
            )
            || c == INSIDE
    };
    let mut at = 0;
    iter::from_fn(move || {
        let start = at + row[at..].find(in_run)?;
        let length = row[start..].find(|c| !in_run(c));
        at = length.map_or(row.len(), |length| start + length);
        Some(start..at)
    })
}

/// Return where a name with a known type ends. A "(12,3)" position can follow it.
pub(super) fn file_name_end(token: &str) -> Option<usize> {
    let ends = || {
        let positions = token.rmatch_indices('(').map(|(at, _)| at);
        iter::once(token.len())
            .chain(positions.filter(|at| token[at + 1..].starts_with(|c: char| c.is_ascii_digit())))
    };
    let known_type = |end: &usize| {
        token[..*end].rfind('.').is_some_and(|dot| {
            let mut types = CODE.iter().map(|(suffix, _)| suffix).chain(CONFIG);
            types.any(|suffix| suffix.eq_ignore_ascii_case(&token[dot..*end]))
        })
    };
    let known_name = |end: &usize| {
        let name = token[..*end].rsplit(['/', '\\', '(', '[']).next();
        name.is_some_and(|name| {
            CONFIG_NAMES
                .iter()
                .any(|known| known.eq_ignore_ascii_case(name))
        })
    };
    ends().find(known_type).or_else(|| ends().find(known_name))
}

/// Accept an unknown type only when folders or a line number support it.
fn looks_like_file(name: &str, has_line: bool) -> bool {
    let has_folder = name.contains(['/', '\\']);
    let supported = if has_folder {
        has_line || has_suffix(name)
    } else {
        has_line && has_suffix(name)
    };
    supported && last_chars(name, 12).contains(|c: char| c.is_ascii_alphabetic())
}

fn has_suffix(name: &str) -> bool {
    name.rsplit_once('.').is_some_and(|(_, suffix)| {
        suffix.starts_with(|c: char| c.is_ascii_alphabetic())
            && suffix.chars().all(is_word)
            && suffix.chars().nth(10).is_none()
    })
}

/// Read the line number that follows a name, in any of the usual notations.
pub(super) fn line_after(rest: &str) -> usize {
    const NOTATIONS: [&str; 9] = [
        ", on line ",
        ", line ",
        " on line ",
        " line ",
        ":line ",
        ": line ",
        ":",
        "(",
        "#L",
    ];
    let mut rest = rest;
    if let Some(query) = rest.strip_prefix('?') {
        let in_query = |c: char| is_word(c) || matches!(c, '=' | '&' | '.' | '-');
        rest = query.trim_start_matches(in_query);
        if query[..query.len() - rest.len()]
            .chars()
            .nth(MAX_QUERY_CHARS)
            .is_some()
        {
            return 0;
        }
    }
    rest = rest.strip_prefix(['"', '\'', '`']).unwrap_or(rest);
    let digits = NOTATIONS.iter().find_map(|notation| {
        let number = rest.strip_prefix(notation)?;
        let length = number
            .bytes()
            .take(MAX_LINE_DIGITS)
            .take_while(u8::is_ascii_digit)
            .count();
        (length > 0).then(|| &number[..length])
    });
    digits.and_then(|digits| digits.parse().ok()).unwrap_or(0)
}

/// Return the offset after the last bracket that is still open: "at f (src/a.ts".
fn open_bracket_end(name: &str) -> usize {
    let mut opened = Vec::new();
    for (at, byte) in name.bytes().enumerate() {
        match byte {
            b'(' | b'[' => opened.push(at),
            b')' | b']' => {
                opened.pop();
            }
            _ => {}
        }
    }
    opened.last().map_or(0, |at| at + 1)
}

fn is_jvm(name: &str) -> bool {
    let name = name.to_lowercase();
    JVM.iter().any(|suffix| name.ends_with(suffix))
}

/// "com.x.Order.sum(" names the package com/x.
fn package_of(caller: &str) -> String {
    let caller = caller.strip_suffix(['(', '[']).unwrap_or(caller);
    let folders = base_name(caller)
        .rsplit_once('.')
        .map_or("", |(folders, _)| folders);
    let package = folders
        .split('.')
        .take_while(|part| part.starts_with(char::is_lowercase));
    package.collect::<Vec<_>>().join("/")
}

/// Say where a named path lives. Installed code is foreign before any matching.
fn locate(name: &str, before: &str) -> (Place, String) {
    let (place, name) = if let Some((_, path)) = name.rsplit_once(INSIDE) {
        (Place::Inside, path)
    } else if follows_webpack(before) {
        (Place::Url, webpack_path(name))
    } else if let Some(path) = local_server_path(name, before) {
        (Place::Url, path)
    } else if let Some(path) = name
        .strip_prefix("//")
        .filter(|path| !path.is_empty() && !path.starts_with('/'))
    {
        (Place::Absolute, path)
    } else if name.starts_with('/') || starts_with_host(name) {
        (Place::Absolute, name)
    } else {
        (Place::Relative, name)
    };
    let pieces: Vec<&str> = name
        .split('/')
        .filter(|piece| !matches!(*piece, "" | "."))
        .collect();
    let path = pieces.join("/");
    let foreign = path.is_empty() || is_foreign(place, &fold(&path));
    (if foreign { Place::Foreign } else { place }, path)
}

fn is_foreign(place: Place, folded: &str) -> bool {
    let pieces: Vec<&str> = folded.split('/').collect();
    let mut folders = &pieces[..pieces.len() - 1];
    if place == Place::Absolute {
        while let ["private" | "tmp" | "build", rest @ ..] = folders {
            folders = rest;
        }
    }
    let allowed = |folder: &&str| {
        place == Place::Absolute && WORKTREE_DIRS.contains(folder) || dir_allowed(folder)
    };
    !folders.iter().all(allowed) // This also rejects "..".
        || place == Place::Absolute && is_system_path(&pieces)
        || place != Place::Inside && PACKAGE_PATH.is_match(&format!("/{folded}/"))
}

/// Installed runtimes and system folders, given the folded pieces of a path.
pub(super) fn is_system_path(pieces: &[&str]) -> bool {
    match pieces {
        ["usr", "src", ..] | ["usr", "local", "app" | "src", ..] => false,
        ["var", "lib", "jenkins", ..] => false,
        ["usr", ..]
        | ["system" | "library" | "lib" | "lib64" | "bin" | "sbin", ..]
        | ["etc" | "nix" | "snap" | "rustc", ..]
        | ["opt", "homebrew" | "hostedtoolcache" | "local", ..]
        | ["var", "lib" | "cache" | "runtime" | "lang", ..]
        | ["users", _, "library", ..] => true,
        _ => false,
    }
}

/// "webpack-internal:" and "webpack:" come right before the path.
fn follows_webpack(before: &str) -> bool {
    before.strip_suffix(':').is_some_and(|scheme| {
        let name = last_chars(scheme, 79)
            .rsplit(|c| !is_word(c) && c != '-')
            .next();
        name.is_some_and(|name| name.contains("webpack"))
    })
}

fn webpack_path(name: &str) -> &str {
    if let Some((_, path)) = name.split_once("/./") {
        path
    } else if let Some(path) = name.strip_prefix("//") {
        path.find('/').map_or("", |at| &path[at..])
    } else {
        name
    }
}

/// "http://localhost:3000/src/a.ts" leaves "3000/src/a.ts" after the colon.
fn local_server_path<'a>(name: &'a str, before: &str) -> Option<&'a str> {
    let hosts = ["://localhost:", "://127.0.0.1:", "://0.0.0.0:"];
    if !hosts.iter().any(|host| before.ends_with(host)) {
        return None;
    }
    let (port, path) = name.split_once('/')?;
    (!port.is_empty() && port.bytes().all(|byte| byte.is_ascii_digit())).then_some(path)
}

/// "example.com/app/src/a.ts" is a location on a server, not a relative path.
fn starts_with_host(name: &str) -> bool {
    let mut pieces = name.splitn(3, '/');
    let (Some(host), Some(folder), Some(_)) = (pieces.next(), pieces.next(), pieces.next()) else {
        return false;
    };
    is_host(host) && !folder.is_empty()
}

pub(super) fn is_host(name: &str) -> bool {
    name.contains('.')
        && name
            .split('.')
            .all(|label| !label.is_empty() && label.chars().all(|c| is_word(c) || c == '-'))
}

/// True when a line starts the way a stack frame does.
pub(super) fn starts_like_frame(line: &str) -> bool {
    STACK_LINE.is_match(line)
}

/// True when only a position, a caller or an offset follows the path.
pub(super) fn ends_like_frame(rest: &str) -> bool {
    FRAME_TAIL.is_match(rest)
}

/// True for a frame inside the language runtime, which names no file.
pub(super) fn is_runtime_frame(line: &str) -> bool {
    RUNTIME_FRAME.is_match(line)
}
