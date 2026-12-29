//! Keep the start, the end and failure frames without buffering a whole build log.
use memchr::{memchr, memmem, memrchr};
use std::io::{self, Read};

const SCAN: usize = 32 * 1024 * 1024;
const LIMIT: usize = 80_000;
const CUT: &[u8] = b"\n[cut]\n";
const TRACES: &[&[u8]] = &[
    b"Traceback (most recent call last)",
    b"AssertionError",
    b"\n    at ",
    b"\n\tat ",
    b"panicked at ",
    b"\npanic: ",
    b"_test.go:",
    b"--- FAIL",
    b"\nFAIL",
    b"\nE   ",
];
const VAGUE: &[&[u8]] = &[b"Error", b"Exception", b"error:", b"failed"];

pub fn read(mut source: impl Read) -> io::Result<(String, bool)> {
    let mut bytes = Vec::new();
    source
        .by_ref()
        .take((2 * SCAN) as u64)
        .read_to_end(&mut bytes)?;
    if bytes.len() == 2 * SCAN {
        // Keep a circular buffer for the last 32 MiB, even for an unseekable pipe.
        let mut pos = 0;
        let mut wrapped = false;
        loop {
            let n = match source.read(&mut bytes[SCAN + pos..]) {
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                other => other?,
            };
            if n == 0 {
                break;
            }
            wrapped = true;
            pos = (pos + n) % SCAN;
        }
        if wrapped {
            bytes[SCAN..].rotate_left(pos);
            bytes.splice(SCAN..SCAN, CUT.iter().copied());
        }
    }
    if bytes.len() <= 4 * LIMIT {
        let whole = String::from_utf8_lossy(&bytes);
        if whole.chars().count() <= LIMIT {
            return Ok((whole.into_owned(), false));
        }
    }
    Ok((shorten(&bytes), true))
}

fn shorten(bytes: &[u8]) -> String {
    let head = 8_000;
    let tail = bytes.len() - 39_000;
    let mut spans = vec![(0, head), (tail, bytes.len())];
    let middle = &bytes[head..tail];
    for marks in [TRACES, VAGUE] {
        if let Some(first) = marks.iter().filter_map(|m| memmem::find(middle, m)).min() {
            let last = marks
                .iter()
                .filter_map(|m| memmem::rfind(middle, m))
                .max()
                .unwrap();
            spans.push((head + first - 2_000, head + first + 14_000));
            spans.push((head + last - 8_000, head + last + 8_000));
            break;
        }
    }
    spans.sort_unstable();
    let mut merged: Vec<(usize, usize)> = Vec::new();
    for (start, end) in spans {
        if let Some(prev) = merged.last_mut()
            && start <= prev.1
        {
            prev.1 = prev.1.max(end);
        } else {
            merged.push((start, end));
        }
    }
    // Dropping partial lines prevents a path fragment turning into another filename.
    let mut result = Vec::with_capacity(LIMIT);
    for (mut start, mut end) in merged {
        if start > 0 {
            result.extend_from_slice(CUT);
            if let Some(nl) = memchr(b'\n', &bytes[start..start + 1_000]) {
                start += nl + 1;
            }
        }
        if end < bytes.len()
            && let Some(nl) = memrchr(b'\n', &bytes[end - 1_000..end])
        {
            end = end - 1_000 + nl;
        }
        result.extend_from_slice(&bytes[start..end]);
    }
    String::from_utf8_lossy(&result).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn keep_unicode_and_distinct_frames_over_noise() {
        let short = "🍎".repeat(LIMIT);
        assert_eq!(read(short.as_bytes()).unwrap(), (short, false));
        let noise = "error: previous attempt\n".repeat(8000);
        let log =
            format!("start\n{noise}AssertionError: first\n{noise}panicked at second\n{noise}end");
        let (text, cut) = read(log.as_bytes()).unwrap();
        assert!(cut && text.len() <= LIMIT && text.starts_with("start") && text.ends_with("end"));
        assert!(text.contains("first") && text.contains("second"));
    }

    #[test]
    fn huge_stream_retains_tail() {
        let log = (&b"begin\n"[..])
            .chain(io::repeat(b'x').take((2 * SCAN + 777) as u64))
            .chain(&b"\nassertion at src/order.rs:5"[..]);
        let (text, cut) = read(log).unwrap();
        assert!(cut && text.starts_with("begin") && text.ends_with("src/order.rs:5"));
        assert!(text.len() <= LIMIT);
    }
}
