//! Numbered, redacted excerpts of a file, within a fixed number of characters.

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::sync::LazyLock;

use regex::{Captures, Regex};

use super::{MAX_FILE_BYTES, UNPRINTABLE, is_code, regex, suffix};

pub(super) const MAX_READ_CHARS: usize = 5000;
pub(super) const MAX_LINE_CHARS: usize = 300;

/// The full token pattern is slow to compile, so this decides whether a line needs it.
static TOKEN_START: LazyLock<Regex> = LazyLock::new(|| {
    regex(concat!(
        r"(?-u:\b)(?:sk-|[sr]k_live_|gh[pousr]_|github_pat_|glpat-|AKIA|ASIA|AIza",
        r"|xox[abprs]-|eyJ)",
    ))
});
static TOKEN: LazyLock<Regex> = LazyLock::new(|| {
    regex(concat!(
        r"(?-u:\b)(?:sk-[\p{L}\p{N}_-]{20,}|[sr]k_live_[\p{L}\p{N}_]{16,}|gh[pousr]_[\p{L}\p{N}_]{30,}",
        r"|github_pat_[\p{L}\p{N}_]{30,}|glpat-[\p{L}\p{N}_-]{20,}|(?:AKIA|ASIA)[0-9A-Z]{16}",
        r"|AIza[\p{L}\p{N}_-]{35}|xox[abprs]-[\p{L}\p{N}_-]{10,}",
        r"|eyJ[\p{L}\p{N}_-]{10,}\.eyJ[\p{L}\p{N}_-]{10,}\.[\p{L}\p{N}_-]{10,})",
    ))
});
static URL_PASSWORD: LazyLock<Regex> =
    LazyLock::new(|| regex(r"(://[^\s\x1c-\x1f:/@]{0,100}:)[^\s\x1c-\x1f/@]{1,200}@"));
/// The last group is any value of four or more characters that does not start with "${".
static CONFIG_SECRET: LazyLock<Regex> = LazyLock::new(|| {
    regex(concat!(
        r"(?i)((?:password|passwd|secret|token|ap[iıİ][_-]?key)[\p{L}\p{N}_-]{0,40}",
        r#"["']?[\s\x1c-\x1f]{0,8}[:=][\s\x1c-\x1f]{0,8})"#,
        r"(?:[^\s\x1c-\x1f,}<$][^\s\x1c-\x1f,}<]{3,}",
        r"|\$[^\s\x1c-\x1f,}<{][^\s\x1c-\x1f,}<]{2,})",
    ))
});

fn redact(line: &str, is_config: bool) -> String {
    let line = if TOKEN_START.is_match(line) {
        TOKEN.replace_all(line, "[redacted]")
    } else {
        Cow::Borrowed(line)
    };
    let line = URL_PASSWORD.replace_all(&line, "${1}[redacted]@");
    if is_config {
        CONFIG_SECRET
            .replace_all(&line, "${1}[redacted]")
            .into_owned()
    } else {
        line.into_owned()
    }
}

/// Cut a line at a character count. The second value says whether anything is missing.
fn clip(text: &str, limit: usize) -> (&str, bool) {
    match text.char_indices().nth(limit) {
        Some((at, _)) => (&text[..at], true),
        None => (text, false),
    }
}

fn show(number: usize, line: &str, is_config: bool) -> String {
    // Redact before the cut, so a cut cannot leave a partial secret.
    let line = redact(line, is_config);
    let (line, is_cut) = clip(&line, MAX_LINE_CHARS);
    let line = UNPRINTABLE.replace_all(line, |found: &Captures| match &found[0] {
        "\t" => "\t",
        _ => "\u{fffd}",
    });
    let rest = if is_cut {
        " [rest of line omitted]"
    } else {
        ""
    };
    format!("{number}: {line}{rest}")
}

/// Yield line numbers from most to least useful. Numbers can repeat.
fn line_order(total: usize, focus: &[usize]) -> impl Iterator<Item = usize> {
    let exists = move |line: &usize| (1..=total).contains(line);
    let centres: Vec<usize> = focus.iter().copied().filter(exists).take(4).collect();
    let mut near = Vec::new();
    for centre in &centres {
        near.push(*centre);
        for step in 1..=8 {
            near.push(centre + step);
            if step <= 6 {
                near.push(centre.saturating_sub(step));
            }
        }
    }
    if !centres.is_empty() {
        near.extend(1..=8);
    }
    let centre = centres.first().copied().unwrap_or(1);
    let outward = (0..total).flat_map(move |step| [centre + step, centre.saturating_sub(step)]);
    near.into_iter().chain(outward).filter(exists)
}

pub(super) fn render(key: &str, text: &str, truncated: bool, focus: &[usize]) -> String {
    let mut lines: Vec<&str> = text.split('\n').collect();
    lines.pop_if(|last| last.is_empty());
    let total = lines.len();
    let is_config = !is_code(suffix(&key.to_lowercase()));
    let (short, is_cut) = clip(key, 200);
    let head = format!(
        "{short}{} ({total}{} lines)",
        if is_cut { "..." } else { "" },
        if truncated { "+" } else { "" },
    );
    let tail = if truncated {
        format!("[file continues after {MAX_FILE_BYTES} bytes; rest omitted]")
    } else {
        String::new()
    };

    let gap = format!("[lines {total}-{total} omitted]").len() + 1;
    let mut room = MAX_READ_CHARS - head.chars().count() - tail.len() - 2 - 2 * gap;
    let mut chosen = BTreeMap::new();
    for number in line_order(total, focus) {
        if chosen.contains_key(&number) {
            continue;
        }
        let shown = show(number, lines[number - 1], is_config);
        // Charge a gap marker for every isolated line; merged runs only cost less.
        let is_joined = chosen.contains_key(&(number - 1)) || chosen.contains_key(&(number + 1));
        let cost = shown.chars().count() + 1 + if is_joined { 0 } else { gap };
        let Some(left) = room.checked_sub(cost) else {
            break;
        };
        room = left;
        chosen.insert(number, shown);
    }

    let mut output = vec![head];
    let mut next = 1;
    for (number, shown) in chosen {
        if number > next {
            output.push(format!("[lines {next}-{} omitted]", number - 1));
        }
        output.push(shown);
        next = number + 1;
    }
    if next <= total {
        output.push(format!("[lines {next}-{total} omitted]"));
    }
    if truncated {
        output.push(tail);
    }
    output.join("\n")
}
