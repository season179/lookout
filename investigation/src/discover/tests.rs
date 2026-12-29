use std::fs;
use std::path::Path;
use std::sync::LazyLock;
use std::time::{Duration, Instant};

use proptest::prelude::*;
use tempfile::TempDir;

use super::*;
use crate::files::{CODE, CONFIG, CONFIG_NAMES};

/// Hostile input must not come near the ten-second limit of a search.
const PROMPT: Duration = Duration::from_secs(5);

struct Repo {
    _holder: TempDir,
    root: Root,
}

impl Repo {
    fn new(files: &[(&str, &str)]) -> Self {
        let holder = tempfile::tempdir().expect("a temporary folder");
        let path = holder.path().join("repo");
        fs::create_dir(&path).expect("a new repository folder");
        let root = Root::open(&path).expect("a temporary repository opens");
        let repo = Self {
            _holder: holder,
            root,
        };
        for (key, text) in files {
            repo.put(key, text);
        }
        repo
    }

    /// The exact test and source that most frame tests report.
    fn tax(files: &[(&str, &str)]) -> Self {
        let repo = Self::new(&[
            ("src/tax.ts", "export const tax = 1\n"),
            ("tests/tax.test.ts", "expect(tax).toBe(2)\n"),
        ]);
        for (key, text) in files {
            repo.put(key, text);
        }
        repo
    }

    fn put(&self, key: &str, text: &str) {
        let target = Path::new(&self.root.name).join(key);
        fs::create_dir_all(target.parent().expect("a parent folder")).expect("new folders");
        fs::write(target, text).expect("a new file");
    }

    fn noise(&self) {
        for i in 0..80 {
            self.put(
                &format!("noise/mod_{i}.py"),
                &format!("def helper_{i}():\n    return {i}\n"),
            );
        }
    }

    /// Search, and check what must hold for every result.
    #[track_caller]
    fn find(&self, question: &str, failure: &str) -> Found {
        let started = Instant::now();
        let found = discover(&self.root, question, failure, false);
        assert!(started.elapsed() < PROMPT, "took {:?}", started.elapsed());
        assert!(found.reasons.len() <= MAX_FILES);
        assert!(
            found
                .frame_keys
                .iter()
                .all(|key| found.reasons.contains_key(key))
        );
        for (key, why) in &found.reasons {
            assert!(
                !why.is_empty() && why.chars().count() <= 300,
                "{key}: {why}"
            );
            assert!(found.focus[key].len() <= 6);
            assert!(self.root.load(key).is_some(), "{key} must be readable");
        }
        found
    }

    #[track_caller]
    fn frames(&self, failure: &str, expected: &[&str]) -> Found {
        let found = self.find("", failure);
        assert_eq!(found.frame_keys, expected, "{failure}");
        found
    }
}

fn keys(found: &Found) -> Vec<&str> {
    found.reasons.keys().map(String::as_str).collect()
}

fn sorted_keys(found: &Found) -> Vec<&str> {
    let mut keys = keys(found);
    keys.sort_unstable();
    keys
}

const PAIR: &str = "tests/tax.test.ts:1\nsrc/tax.ts:1";

// --- Exact pair ------------------------------------------------------------

#[test]
fn exact_pair_skips_the_scan() {
    // The decoy matches every term, so only a skipped scan leaves it out.
    let repo = Repo::tax(&[("src/tax_rates.ts", "export const tax = expect(tax)\n")]);
    let root = repo.root.name.clone();
    let linked = root.strip_prefix("/private").unwrap_or(&root).to_owned();
    for prefix in ["", "./", &format!("{root}/"), &format!("{linked}/")] {
        let found = repo.frames(
            &format!(
                "at a ({prefix}tests/tax.test.ts:1:2)\nat b ({prefix}src/tax.ts:1:5)\n\
                 at Module._compile (node:internal/modules/cjs/loader:1469:14)"
            ),
            &["tests/tax.test.ts", "src/tax.ts"],
        );
        assert!(found.fast_path, "{prefix}");
        assert_eq!(sorted_keys(&found), ["src/tax.ts", "tests/tax.test.ts"]);
    }
}

#[test]
fn truncated_or_clipped_reports_never_take_the_shortcut() {
    let repo = Repo::tax(&[]);
    assert!(repo.find("", PAIR).fast_path);
    assert!(!discover(&repo.root, "", PAIR, true).fast_path);
    let long = format!("{PAIR}\n{}", " ".repeat(MAX_FAILURE_CHARS));
    assert!(!repo.find("", &long).fast_path);
    assert!(
        !repo
            .find(&" ".repeat(MAX_QUESTION_CHARS + 1), PAIR)
            .fast_path
    );
}

#[test]
fn any_doubtful_mention_prevents_the_shortcut() {
    let repo = Repo::tax(&[("src/rates.ts", "export const rates = 1\n")]);
    for (question, extra) in [
        ("", "/srv/app/src/rates.ts:1"),
        ("", "src/gone.ts:4"),
        ("", "/usr/lib/python3/json/decoder.py:3"),
        ("", "node_modules/x/index.js:3"),
        ("", "../src/rates.ts:1"),
        ("", "src/rates.ts"),
        ("", "src/rates.ts:0"),
        ("", "docs/tax.md:3"),
        ("", "bin/deploy:3"),
        ("Is src/rates.ts right?", ""),
        ("Is src/tax.ts right?", ""),
        ("See src/gone.ts:3", ""),
        ("Is rates.ts right?", ""),
    ] {
        let found = repo.find(question, &format!("{PAIR}\n{extra}"));
        assert!(!found.fast_path, "{question} {extra}");
        for key in ["src/tax.ts", "tests/tax.test.ts"] {
            assert!(
                found.frame_keys.iter().any(|known| known == key),
                "{question} {extra}"
            );
        }
    }
}

#[test]
fn lines_are_deduplicated_and_zero_is_ignored() {
    let repo = Repo::tax(&[("src/tax.ts", &"a\n".repeat(9))]);
    let failure = "src/tax.ts:0\nsrc/tax.ts:7\n/app/src/tax.ts:7:1\nsrc/tax.ts:3";
    let found = repo.frames(failure, &["src/tax.ts"]);
    assert!(found.reasons["src/tax.ts"].contains("at line 7, 3"));
    assert_eq!(found.focus["src/tax.ts"][..2], [7, 3]);
    let found = repo.find("", &format!("{PAIR}\n{PAIR}"));
    assert!(found.fast_path);
    let why = &found.reasons["src/tax.ts"];
    assert!(
        why.ends_with("at line 1") || why.contains("at line 1;"),
        "{why}"
    );
}

// --- Frames ----------------------------------------------------------------

#[test]
fn frame_formats_across_languages() {
    let cases = [
        (
            "web/src/Cart.tsx",
            "at Cart (webpack-internal:///./src/Cart.tsx:3:9)",
        ),
        (
            "web/app/(shop)/[id]/page.tsx",
            "at Page (/srv/web/app/(shop)/[id]/page.tsx:3:1)",
        ),
        ("src/api.ts", "src/api.ts(3,5): error TS2345: bad"),
        (
            "src/dev.ts",
            "at f (http://localhost:5173/src/dev.ts?t=17&v=a1:3:9)",
        ),
        ("cmd/server.go", "\t/build/cmd/server.go:3 +0x1d"),
        (
            "core/src/lib.rs",
            "thread 'main' panicked at core/src/lib.rs:3:5:",
        ),
        ("java/com/x/Order.java", "at com.x.Order.sum(Order.java:3)"),
        ("app/kotlin/Pay.kt", "at com.x.pay.PayKt.run(Pay.kt:3)"),
        ("net/Job.cs", "at Job.Run() in C:\\ci\\net\\Job.cs:line 3"),
        ("rb/worker.rb", "rb/worker.rb:3:in `perform'"),
        (
            "php/pay.php",
            "PHP Fatal error: oops in /var/www/php/pay.php on line 3",
        ),
        ("py/job.py", "  File \"/srv/app/py/job.py\", line 3, in run"),
        (
            "lib/cart.ex",
            "    (shop 0.1.0) lib/cart.ex:3: Shop.Cart.total/1",
        ),
        ("docker/Dockerfile", "docker/Dockerfile:3"),
    ];
    let repo = Repo::new(&cases.map(|(key, _)| (key, "a\nb\nc\nd\n")));
    for (key, failure) in cases {
        let found = repo.find("", failure);
        assert_eq!(keys(&found).first(), Some(&key), "{failure}");
        assert!(
            found.reasons[key].contains("at line 3"),
            "{failure}: {}",
            found.reasons[key]
        );
        assert_eq!(found.focus[key][0], 3);
    }
}

#[test]
fn mixed_container_exact_and_question_paths_all_resolve() {
    let repo = Repo::tax(&[("src/rates.ts", "rates\n"), ("src/money.ts", "money\n")]);
    let failure = "tests/tax.test.ts:1\n/srv/app/src/tax.ts:1\nsrc/rates.ts:1";
    let found = repo.find("Does src/money.ts round?", failure);
    let expected = [
        "src/money.ts",
        "tests/tax.test.ts",
        "src/tax.ts",
        "src/rates.ts",
    ];
    assert_eq!(found.frame_keys, expected);
    assert!(found.reasons["src/tax.ts"].contains("at line 1"));
    assert!(found.reasons["src/money.ts"].contains("named in the report"));
}

#[test]
fn error_line_precedes_warnings_in_the_same_file() {
    let source = "export const x = 1\n".repeat(949) + "throw new Error('wrong result')\n";
    let repo = Repo::tax(&[("src/tax.ts", &source)]);
    let warnings: String = (1..15)
        .map(|line| format!("src/tax.ts:{line}: warning: obsolete\n"))
        .collect();
    for (prefix, fast) in [("", true), ("/srv/app/", false)] {
        let found = repo.find(
            "",
            &format!("{warnings} ❯ calc {prefix}src/tax.ts:950:2\n ❯ tests/tax.test.ts:1:4\n"),
        );
        assert_eq!(found.fast_path, fast);
        assert!(found.reasons["src/tax.ts"].contains("at line 950"));
        assert_eq!(found.focus["src/tax.ts"][0], 950);
    }
}

#[test]
fn late_frames_and_terms_survive_verbose_logs() {
    let repo = Repo::tax(&[
        ("src/ledger.ts", "x\nexport function settleRefund() {}\n"),
        ("src/deep.ts", "export function lateHelper() {}\n"),
    ]);
    for i in 0..260 {
        repo.put(
            &format!("noise/mod_{i}.ts"),
            &format!("export const early_{i} = {i}\n"),
        );
    }
    let late = "\nError: refund settled twice\n  at lateHelper (/srv/app/src/ledger.ts:2:9)\n";
    let log = |row: &dyn Fn(usize) -> String| (0..260).map(row).collect::<String>() + late;
    for failure in [
        log(&|i| format!("PASS other/gone_{i}.ts early_{i}()\n")),
        log(&|i| format!("PASS noise/mod_{i}.ts early_{i}()\n")),
        log(&|i| format!("noise/mod_{i}.ts:1: warning early_{i}()\n")),
        log(&|i| format!("at early_{i} (node_modules/p/mod_{i}.ts:1:1)\n")),
    ] {
        let found = repo.find("", &failure);
        let place = found
            .frame_keys
            .iter()
            .position(|key| key == "src/ledger.ts");
        assert!(place.is_some_and(|at| at < LATE_FRAMES), "{:.60}", failure);
        assert!(found.reasons["src/ledger.ts"].contains("at line 2"));
        assert!(
            found.reasons.contains_key("src/deep.ts"),
            "late terms must survive"
        );
    }
}

#[test]
fn error_line_terms_survive_long_output_after_them() {
    let repo = Repo::new(&[("src/deep.ts", "export function lateHelper() {}\n")]);
    let after: String = (0..200).map(|i| format!("info step_{i}()\n")).collect();
    let found = repo.find("", &format!("Error: lateHelper is not ready\n{after}"));
    assert_eq!(keys(&found), ["src/deep.ts"]);
}

#[test]
fn foreign_paths_never_match_repository_files() {
    let files = [
        "src/decoder.py",
        "decoder.py",
        "src/index.js",
        "index.js",
        "main.py",
        "src/main.py",
        "src/cart.ts",
        "cart.ts",
        "src/Assert.java",
    ];
    let repo = Repo::new(&files.map(|key| (key, "def raw_decode(): pass\n")));
    let root = &repo.root.name;
    let nothing = [
        "at raw_decode (/srv/app/node_modules/shop/src/cart.ts:1:2)",
        "at raw_decode (node_modules/shop/src/cart.ts:1:2)",
        "at raw_decode (/srv/app/node_modules/.pnpm/shop@1.2.3/node_modules/shop/index.js:1:2)",
        "at raw_decode (node_modules/../src/cart.ts:1:2)",
        "at raw_decode (../src/cart.ts:1:2)",
        "at raw_decode (/srv/app/../src/cart.ts:1:2)",
        "at raw_decode (C:\\ci\\node_modules\\src\\cart.ts:1:2)",
        "at raw_decode (/srv/app/private/src/cart.ts:1:2)",
        "at raw_decode (/home/bob/.ssh/src/cart.ts:1:2)",
        "at raw_decode (/srv/app/dist/src/cart.ts:1:2)",
        "at raw_decode (/opt/other/lib/thing/cart.ts:1:2)",
        "at raw_decode (/opt/other/index.js:1:2)",
        "at raw_decode (/opt/other/main.py:1:2)",
        "File \"/usr/lib/python3.12/json/decoder.py\", line 1, in raw_decode\n    raw_decode(cart)",
        "File \"/opt/python3.12/lib/json/decoder.py\", line 1, in raw_decode",
        "File \"/srv/venv/lib/python3.12/site-packages/src/main.py\", line 1, in raw_decode",
        "/usr/lib/ruby/3.2.0/src/cart.ts:1:in `raw_decode'",
        "raw_decode(0x1)\n\t/usr/local/go/src/cart.ts:1 +0x1d",
        "  4: raw_decode\n             at /rustc/abc/library/src/cart.ts:1:5",
        "at org.junit.Assert.raw_decode(Assert.java:1)",
        "at raw_decode (node:internal/src/cart.ts:1:2)",
        &format!("at raw_decode ({root}/node_modules/src/cart.ts:1:2)"),
    ];
    for failure in nothing {
        assert_eq!(keys(&repo.frames(failure, &[])), [""; 0], "{failure}");
    }
    // The path is not foreign, only unknown, so the function name still counts.
    for failure in [
        "at raw_decode (other/index.js:1:2)",
        "at raw_decode (other/cart.ts:1:2)",
        &format!("at raw_decode ({root}/gone/index.js:1)"),
    ] {
        repo.frames(failure, &[]);
    }
}

#[test]
fn message_beside_a_foreign_path_is_kept() {
    let repo = Repo::new(&[("src/totals.py", "def total_due(): pass\n")]);
    let failure = "/venv/lib/python3.12/site-packages/x.py:3: DeprecationWarning: total_due is old";
    assert_eq!(keys(&repo.frames(failure, &[])), ["src/totals.py"]);
}

#[test]
fn generic_and_ambiguous_names() {
    let repo = Repo::tax(
        &[
            "a/index.ts",
            "b/index.ts",
            "a/view.ts",
            "b/view.ts",
            "solo/index.ts",
            "j/com/x/Order.java",
            "j/com/y/Order.java",
            "main.py",
            "pkg/main.py",
        ]
        .map(|key| (key, "x = 1\n")),
    );
    for (failure, expected) in [
        ("index.ts:1", &[][..]),
        ("at f (view.ts:1:1)", &[]),
        ("/app/main.py:1", &["main.py"]),
        ("/app/pkg/main.py:1", &["pkg/main.py"]),
        ("/app/other/main.py:1", &[]),
        ("at com.y.Order.sum(Order.java:1)", &["j/com/y/Order.java"]),
        ("at org.z.Order.sum(Order.java:1)", &[]),
        ("/srv/app/b/index.ts:1", &["b/index.ts"]),
        (
            "/ci/shop/src/tax.ts:1\n/ci/shop/main.py:1",
            &["src/tax.ts", "main.py"],
        ),
        // The later frame proves the checkout for the earlier one.
        (
            "/ci/shop/main.py:1\n/ci/shop/src/tax.ts:1",
            &["main.py", "src/tax.ts"],
        ),
        ("/ci/shop/main.py:1", &[]),
    ] {
        repo.frames(failure, expected);
    }
    // The report fits both files, so both are offered and neither is certain.
    let found = repo.frames("at f (view.ts:1:1)", &[]);
    assert_eq!(sorted_keys(&found), ["a/view.ts", "b/view.ts"]);
}

#[test]
fn one_canonical_key_per_file() {
    let repo = Repo::tax(&[("src/cart.ts", "x = 1\n")]);
    let failure = "src/Cart.ts:1\nsrc/cart.ts:1\n/app/SRC/cart.ts:1\nCART.ts:1";
    repo.frames(failure, &["src/cart.ts"]);
    let ignores_case = Path::new(&repo.root.name).join("src/Tax.ts").exists();
    let found = repo.frames(
        "src/Tax.ts:1\ntests/tax.test.ts:1",
        &["src/tax.ts", "tests/tax.test.ts"],
    );
    assert_eq!(found.fast_path, ignores_case);
}

#[test]
fn links_are_never_frames() {
    let repo = Repo::tax(&[]);
    let base = Path::new(&repo.root.name);
    let outside = base.parent().expect("a parent folder").join("outside.ts");
    fs::write(&outside, "x\n").expect("a new file");
    std::os::unix::fs::symlink(&outside, base.join("src/link.ts")).expect("a symbolic link");
    fs::hard_link(&outside, base.join("src/hard.ts")).expect("a hard link");
    let failure = format!("{PAIR}\nsrc/link.ts:1\nsrc/hard.ts:1\n../outside.ts:1");
    repo.frames(&failure, &["tests/tax.test.ts", "src/tax.ts"]);
}

// --- Relevance -------------------------------------------------------------

#[test]
fn traceback_ranks_frames_definitions_and_tests() {
    let repo = Repo::new(&[
        (
            "billing/invoice.py",
            "import os\n\n\ndef total_due(rows):\n    raise ValueError('negative total for invoice')\n",
        ),
        (
            "billing/ledger.py",
            "def post_entry(rows):\n    return total_due(rows)\n",
        ),
        (
            "tests/test_invoice.py",
            "from billing.invoice import total_due\n",
        ),
        ("pyproject.toml", "[project]\nname='x'\n"),
    ]);
    repo.noise();
    let found = repo.find(
        "Why does total_due reject refunds?",
        &format!(
            "Traceback (most recent call last):\n  \
             File \"{}/billing/ledger.py\", line 2, in post_entry\n  \
             File \"/srv/app/billing/invoice.py\", line 5, in total_due\n\
             ValueError: negative total for invoice\n",
            repo.root.name
        ),
    );
    let mut top = keys(&found);
    assert!(top.contains(&"pyproject.toml"));
    assert!(!top.iter().any(|key| key.starts_with("noise/")));
    top.truncate(3);
    top.sort_unstable();
    assert_eq!(
        top,
        [
            "billing/invoice.py",
            "billing/ledger.py",
            "tests/test_invoice.py"
        ]
    );
    let why = &found.reasons["billing/invoice.py"];
    assert!(
        why.contains("line 5") && why.contains("defines total_due"),
        "{why}"
    );
    assert!(why.contains("contains the reported message"), "{why}");
    assert_eq!(found.focus["billing/invoice.py"], [5, 4]);
    assert!(found.reasons["tests/test_invoice.py"].starts_with("Python test: "));
    assert_eq!(found.reasons["pyproject.toml"], "Config: project manifest");
}

#[test]
fn named_frame_beats_heavier_wording_match() {
    let repo = Repo::new(&[
        ("quiet.py", "a\nb\n"),
        (
            "loud.py",
            "def retry(): pass\ndef timeout(): pass\ndef backoff(): pass\n",
        ),
    ]);
    let found = repo.find(
        "retry timeout backoff",
        "File \"/srv/quiet.py\", line 2, in <module>",
    );
    assert_eq!(keys(&found), ["quiet.py", "loud.py"]);
}

#[test]
fn folders_and_builtin_errors_are_not_evidence() {
    let repo = Repo::new(&[
        ("src/unrelated.ts", "throw new TypeError('x')\n"),
        ("src/cart.ts", "a\nb\n"),
    ]);
    repo.noise();
    let found = repo.find("", "TypeError: boom\n  at pay (/srv/src/cart.ts:2:1)");
    assert_eq!(keys(&found), ["src/cart.ts"]);
}

#[test]
fn plain_words_match_plurals_and_longer_names() {
    let repo = Repo::new(&[("a.py", "worker_id = 1\n"), ("b.py", "coworker = 1\n")]);
    assert_eq!(keys(&repo.find("why do workers stall", "")), ["a.py"]);
}

#[test]
fn plain_question_and_camel_or_snake_names() {
    let repo = Repo::new(&[
        ("src/session_store.py", "x = 1\n"),
        ("src/SessionStore.ts", "export class SessionStore {}\n"),
        ("bin/lookout", "#!/bin/sh\necho hi\n"),
    ]);
    repo.noise();
    let found = repo.find("Is SessionStore evicted when lookout restarts?", "");
    assert_eq!(
        sorted_keys(&found),
        ["bin/lookout", "src/SessionStore.ts", "src/session_store.py"]
    );
    assert!(found.reasons["bin/lookout"].starts_with("Script source: "));
}

#[test]
fn no_evidence_gives_no_files_and_an_expired_search_is_empty() {
    let repo = Repo::new(&[]);
    repo.noise();
    assert_eq!(keys(&repo.find("", "")), [""; 0]);
    let expired = discover_until(&repo.root, "helper mod", "", false, Instant::now());
    assert!(expired.reasons.is_empty() && !expired.fast_path);
}

#[test]
fn results_are_capped_and_repeatable() {
    let repo = Repo::new(&[("package.json", "{}\n")]);
    for i in 0..300 {
        repo.put(&format!("pkg/widget_{i}.js"), "widget()\n");
    }
    let found = repo.find("widget", "");
    assert_eq!(found.reasons.len(), MAX_FILES);
    assert!(
        found.reasons.contains_key("package.json"),
        "a manifest keeps its place"
    );
    let again = repo.find("widget", "");
    assert_eq!(keys(&again), keys(&found));
    assert_eq!(again.reasons, found.reasons);
}

// --- Limits ----------------------------------------------------------------

#[test]
fn hostile_reports_stay_bounded() {
    let repo = Repo::tax(&[]);
    for i in 0..1500 {
        repo.put(&format!("p{i}/index.ts"), "x = 1\n");
    }
    let many = |row: &dyn Fn(usize) -> String| (0..9000).map(row).collect::<String>();
    for failure in [
        many(&|i| format!("/x{i}/y/index.ts:{i} ")),
        many(&|i| format!("q{i}/index.ts:1\n")),
        many(&|i| format!("src/tax.ts:{i}\n")),
        "([/a.ts".repeat(20_000),
        "x/".repeat(300_000) + &"(".repeat(300_000),
        "a.ts(1".repeat(20_000),
        "Error".repeat(20_000),
        "\"'`".repeat(30_000),
        "Error: ".repeat(12_000),
        ":warn".repeat(20_000),
        "a.ts?".repeat(20_000),
        " ".repeat(79_000) + "a.ts:1",
        "é/".repeat(40_000),
        "$".repeat(80_000),
    ] {
        repo.find(&"a".repeat(500_000), &failure);
    }
}

#[test]
fn the_scan_stops_after_the_file_that_reaches_the_byte_limit() {
    let repo = Repo::new(&[]);
    let text = "widget = 1\n".to_owned() + &"# filler\n".repeat(110_000);
    for i in 0..40 {
        repo.put(&format!("w{i}.py"), &text);
    }
    // 32 files hold 31.7 MB, so the limit of 32 MB allows one more. Only the
    // byte limit can apply, because the deadline is far away.
    let deadline = Instant::now() + Duration::from_secs(300);
    let found = discover_until(&repo.root, "widget", "", false, deadline);
    assert_eq!(found.reasons.len(), 33);
}

#[test]
fn hostile_sources_stay_bounded() {
    let repo = Repo::new(&[]);
    // Long rows count as minified files, so every shape has short rows.
    for (at, row) in [
        "func (",
        "func ( value",
        "value value",
        ") value",
        "(",
        "valuevalue",
        "   ",
    ]
    .into_iter()
    .enumerate()
    {
        let row = row.repeat(400 / row.len()) + "\n";
        repo.put(&format!("s{at}.go"), &row.repeat(990_000 / row.len()));
    }
    let found = repo.find("Where is value set by valuevalue()?", "");
    assert!(found.reasons.contains_key("s2.go"));
}

// --- The hand-written scanners against the patterns they replace -----------

const FRAGMENTS: &str = r#"(\.ts|\.tsx|\.py|\.json|\.test|Dockerfile|makefile|/|\\|\(|\)|\[|\]|\.|a|Z|_|é|1|23|:|\?|"|'|,| |line |on line |#L|=|\$|\n|@){0,14}"#;

proptest! {
    #![proptest_config(ProptestConfig { failure_persistence: None, ..ProptestConfig::with_cases(4000) })]

    #[test]
    fn file_names_end_where_the_pattern_ends(token in FRAGMENTS) {
        static NAMED: LazyLock<Regex> = LazyLock::new(|| {
            let mut types: Vec<&str> =
                CODE.iter().map(|(suffix, _)| *suffix).chain(CONFIG.iter().copied()).map(|s| &s[1..]).collect();
            types.sort_by_key(|suffix| std::cmp::Reverse(suffix.len()));
            let names = CONFIG_NAMES.join("|").replace('.', r"\.");
            pattern(&format!(
                r"(?i)\A(.*\.(?:{})|(?:.*[/\\(\[])?(?:{names}))(?:\(\d.*)?\z",
                types.join("|")
            ))
        });
        let token = token.replace('\n', "");
        let expected = NAMED.captures(&token).map(|found| found.get(1).unwrap().end());
        prop_assert_eq!(mentions::file_name_end(&token), expected);
    }

    #[test]
    fn line_numbers_follow_the_pattern(rest in FRAGMENTS) {
        static LINE: LazyLock<Regex> = LazyLock::new(|| pattern(
            r#"\A(?:\?[\w=&.\-]{0,80})?["'`]?(?:,? (?:on )?line |:line |: line |:|\(|#L)(\d{1,7})"#));
        let expected = LINE.captures(&rest).map_or(0, |found| found[1].parse().unwrap());
        prop_assert_eq!(mentions::line_after(&rest), expected);
    }

    #[test]
    fn identifiers_follow_the_pattern(line in r"[ab_$1é(\. ]{0,30}([a-c]{70,90})?[a_1(]{0,5}") {
        static IDENT: LazyLock<Regex> =
            LazyLock::new(|| pattern(r"[A-Za-z_$][\w$]{2,79}"));
        let expected: Vec<(&str, bool)> = IDENT.find_iter(&line).map(|found| (found.as_str(), line[found.end()..].starts_with('('))).collect();
        prop_assert_eq!(wording::identifiers(&line).collect::<Vec<_>>(), expected);
    }

    #[test]
    fn quotes_follow_the_pattern(text in "(\"|'|`|\n|é|word |[a-z]{6,9}|[a-z]{115,121}){0,12}") {
        static QUOTED: LazyLock<Regex> = LazyLock::new(|| pattern(
            "\"([^\"\\n]{8,120})\"|'([^'\\n]{8,120})'|`([^`\\n]{8,120})`"));
        let expected: Vec<&str> = QUOTED.captures_iter(&text).map(|found| {
            found.iter().skip(1).flatten().next().unwrap().as_str()
        }).collect();
        prop_assert_eq!(wording::quoted(&text), expected);
    }

    #[test]
    fn definitions_follow_the_pattern(
        above in r"(func|function|\*|def|x| |\(|\)|\n|\(a \*B\)|[a-z ]{78,82}){0,8}",
    ) {
        static DEFINES: LazyLock<Regex> = LazyLock::new(|| pattern(concat!(
            r"\b(?:def|class|function\*?|func|fn|fun|const|let|var|val|type|interface|struct",
            r"|enum|trait|module|object|sub|table|model)\s+(?:\([^)\n]{0,80}\)\s*)?\z")));
        let expected = DEFINES.find(&above).map(|found| found.start());
        prop_assert_eq!(rank::definition_start(&above), expected);
    }

    #[test]
    fn system_and_checkout_paths_follow_the_patterns(pieces in prop::collection::vec(
        prop::sample::select(vec![
            "usr", "src", "local", "app", "lib", "var", "www", "html", "task", "opt", "homebrew",
            "jenkins", "cache", "users", "home", "bob", "library", "private", "tmp", "srv", "work",
            "runner", "__w", "builds", "workspaces", "github", "workspace", "example.com", "a..b",
        ]), 1..6)) {
        static SYSTEM: LazyLock<Regex> = LazyLock::new(|| pattern(concat!(
            r"\A/(?:(?:usr|system|library|lib|lib64|bin|sbin|etc|nix|snap|rustc)/",
            r"|opt/(?:homebrew|hostedtoolcache|local)/",
            r"|var/(?:lib|cache|runtime|lang)/|users/[^/]+/library/)")));
        static PROJECT: LazyLock<Regex> = LazyLock::new(|| pattern(
            r"\A/(?:usr/(?:src|local/(?:app|src))|var/lib/jenkins)/"));
        static CHECKOUT: LazyLock<Regex> = LazyLock::new(|| pattern(concat!(
            r"\A/(?:app|code|src|srv|build|repo|project|workspace|work|srv/app|opt/app|var/task",
            r"|var/www(?:/html)?|usr/src(?:/app)?|usr/local/app|github/workspace|workspaces/[^/]+",
            r"|builds/[^/]+/[^/]+|(?:__w|home/runner/work)/([^/]+)/([^/]+))\z")));
        static LIKELY: LazyLock<Regex> = LazyLock::new(|| pattern(concat!(
            r"\A/(?:srv|opt|tmp|private/tmp|(?:home|users)/[^/]+|[\w-]+(?:\.[\w-]+)+/[^/]+)",
            r"/[^/]+\z")));
        let path = pieces.join("/");
        let rooted = format!("/{path}");
        let folder = format!("{rooted}/");
        let system = SYSTEM.is_match(&folder) && !PROJECT.is_match(&folder);
        let checkout = CHECKOUT.captures(&rooted).is_some_and(|found| found.get(1).map(|m| m.as_str())
            == found.get(2).map(|m| m.as_str()));
        prop_assert_eq!(mentions::is_system_path(&pieces), system);
        prop_assert_eq!(resolve::is_checkout(&path), checkout);
        prop_assert_eq!(resolve::is_likely_checkout(&path), LIKELY.is_match(&rooted));
    }

    #[test]
    fn the_root_is_marked_at_every_path_start(
        text in r"(/private|/tmp/a|/tmp/a/|\\|x|-| |/src|\n|é){0,10}",
        root in prop::sample::select(vec!["/private/tmp/a", "/tmp/a"]),
    ) {
        // Read the rule one character at a time: the longest spelling comes first.
        let mut expected = String::new();
        let mut rest = text.as_str();
        while let Some(next) = rest.chars().next() {
            let before = text[..text.len() - rest.len()].chars().next_back();
            let free = before.is_none_or(|c| !c.is_alphanumeric() && !"_.-".contains(c));
            let after = [root, "/tmp/a"].into_iter()
                .filter_map(|name| rest.strip_prefix(name))
                .find(|after| free && after.starts_with(['/', '\\']));
            expected.push(if after.is_some() { INSIDE } else { next });
            rest = after.unwrap_or(&rest[next.len_utf8()..]);
        }
        prop_assert_eq!(mark_root(&text, root), expected);
    }

    #[test]
    fn mentions_stay_in_order_and_inside_the_report(text in FRAGMENTS) {
        let mut last = 0;
        for mention in mentions::parse(&text) {
            prop_assert!(last <= mention.span.start && mention.span.start <= mention.span.end);
            prop_assert!(text.get(mention.span.clone()).is_some());
            prop_assert!(!mention.path.split('/').any(|piece| piece == "."));
            last = mention.span.end;
        }
    }
}
