use std::cell::RefCell;
use std::collections::HashSet;
use std::ffi::CStr;
use std::fs;
use std::mem::MaybeUninit;
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use proptest::prelude::*;
use tempfile::TempDir;

use super::render::{MAX_LINE_CHARS, MAX_READ_CHARS, render};
use super::*;

type Hook = Box<dyn FnMut(&CStr)>;

thread_local! {
    static BEFORE_OPEN: RefCell<Option<Hook>> = const { RefCell::new(None) };
}

/// Runs right before each open, so a test can change the disk at the worst moment.
pub(super) fn before_open(name: &CStr) {
    // Take the hook out while it runs, because it can open files itself.
    if let Some(mut hook) = BEFORE_OPEN.take() {
        hook(name);
        BEFORE_OPEN.set(Some(hook));
    }
}

/// Run `action` once, right before `name` is opened. Return whether it ran.
fn swapping<T>(name: &'static str, action: impl FnOnce() + 'static, run: impl FnOnce() -> T) -> T {
    let mut action = Some(action);
    BEFORE_OPEN.set(Some(Box::new(move |opened| {
        if opened.to_bytes() == name.as_bytes()
            && let Some(action) = action.take()
        {
            action();
        }
    })));
    let result = run();
    BEFORE_OPEN.set(None);
    result
}

struct Case {
    _holder: TempDir,
    base: PathBuf,
    root: PathBuf,
}

impl Case {
    fn new() -> Self {
        let holder = tempfile::tempdir_in("/tmp").unwrap();
        let base = holder.path().canonicalize().unwrap();
        let root = base.join("repo");
        fs::create_dir(&root).unwrap();
        Self {
            _holder: holder,
            base,
            root,
        }
    }

    fn put(&self, path: &str, content: impl AsRef<[u8]>) -> PathBuf {
        let target = self.root.join(path);
        fs::create_dir_all(target.parent().unwrap()).unwrap();
        fs::write(&target, content).unwrap();
        target
    }

    fn open(&self) -> Root {
        Root::open(&self.root).unwrap()
    }

    fn read(&self, key: &str) -> String {
        self.open().read(key, &[]).unwrap()
    }
}

fn soon() -> Instant {
    Instant::now() + Duration::from_secs(10)
}

fn assert_denied(root: &Root, key: &str) {
    assert_eq!(root.load(key), None, "load {key:?}");
    assert_eq!(root.read(key, &[]), None, "read {key:?}");
}

// --- Excluded files ------------------------------------------------------------

#[test]
fn excluded_paths_are_neither_listed_nor_readable() {
    let case = Case::new();
    let excluded = [
        ".env",
        ".env.py",
        ".git/config.py",
        ".github/x.yml",
        ".ssh/id.py",
        "pkg/.hidden.py",
        "node_modules/a/index.js",
        "Node_Modules2/../vendor/b.js",
        "vendor/a.go",
        "dist/a.js",
        "Foo.egg-info/a.py",
        "secrets/a.py",
        "private/a.py",
        "credentials.json",
        "credentials.py",
        "secrets.prod.yaml",
        "auth-token.json",
        "serviceAccountKey.json",
        "config/api_key.toml",
        "server.pem",
        "notes.txt",
        "README.md",
        "data.csv",
        "prod.env",
        "terraform.tfvars",
        "package-lock.json",
        "app.min.js",
        "api_pb2.py",
        "x.generated.ts",
        "back\\slash.py",
        "zero\u{200c}width.py",
    ];
    fs::create_dir(case.root.join("Node_Modules2")).unwrap();
    for path in excluded {
        case.put(path, "needle = 1\n");
    }
    case.put("myenv/pyvenv.cfg", "home = /usr\n");
    case.put("myenv/lib/needle.py", "needle = 1\n");
    for path in ["ok/token_refresh.py", "Dockerfile", "tsconfig.json"] {
        case.put(path, "needle = 1\n");
    }
    let root = case.open();
    assert_eq!(
        root.walk(soon()),
        ["Dockerfile", "tsconfig.json", "ok/token_refresh.py"]
    );
    for path in excluded
        .iter()
        .chain(&["myenv/lib/needle.py", "myenv/pyvenv.cfg"])
    {
        assert_denied(&root, path);
        assert_eq!(root.canonical(path), None, "{path:?}");
    }
    assert!(root.read("ok/token_refresh.py", &[]).is_some());
}

#[test]
fn folder_case_does_not_bypass_an_exclusion() {
    for name in [
        "Node_Modules",
        "SECRETS",
        "ſecrets",
        "Private",
        "a.XCASSETS",
        ".git",
    ] {
        assert!(!dir_allowed(name), "{name}");
    }
    // Private use and unassigned characters are not printable.
    for name in ["a\u{e000}", "a\u{378}", "a\nb", "a\tb", "a\u{a0}b"] {
        assert!(
            !dir_allowed(name) && !file_allowed(&format!("{name}.py")),
            "{name:?}"
        );
    }
    for name in ["src", "(shop)", "[id]", "modules", "secretary", ""] {
        assert!(dir_allowed(name), "{name}");
    }
}

#[test]
fn unsuitable_content_is_refused() {
    let case = Case::new();
    let example_type = "RSA";
    // Synthetic marker for the content filter. No key material is needed.
    let key = format!("-----BEGIN {example_type} PRIVATE KEY-----");
    let body = "EXAMPLE".repeat(9);
    let noise: Vec<u8> = (128..=255).collect();
    let refused: &[(&str, Vec<u8>)] = &[
        (
            "gen.go",
            b"// Code generated by tool. DO NOT EDIT.\nx\n".to_vec(),
        ),
        ("gen.ts", b"/* @generated */\nx\n".to_vec()),
        (
            "gen.py",
            b"# do not modify: this file is auto-generated\nx\n".to_vec(),
        ),
        ("mini.js", b"needle;".repeat(3000)),
        ("bin.py", b"needle\0\x01".to_vec()),
        ("noise.py", [b"needle".to_vec(), noise.repeat(20)].concat()),
        ("key.py", format!("k = '''{key}\n{body}'''\n").into_bytes()),
        (
            "escaped.json",
            format!("{{\"k\": \"{key}\\n{body}\"}}\n").into_bytes(),
        ),
        (
            "windows.py",
            format!("k = '''{key}\r\n{body}'''\n").into_bytes(),
        ),
        ("id_rsa", b"needle\n".to_vec()),
    ];
    let accepted: &[(&str, Vec<u8>)] = &[
        ("tool", b"#!/bin/sh\necho hi\n".to_vec()),
        ("Makefile", b"all:\n".to_vec()),
        (
            "marker.py",
            format!("if '{key}' in text: raise\n").into_bytes(),
        ),
        (
            "late.py",
            [b"x = 1\n".repeat(400), b"# @generated\n".to_vec()].concat(),
        ),
        ("latin.py", b"# caf\xe9\n".to_vec()),
        ("empty.py", Vec::new()),
    ];
    for (path, content) in refused.iter().chain(accepted) {
        case.put(path, content);
    }
    let root = case.open();
    for (path, _) in refused {
        assert_denied(&root, path);
    }
    for (path, _) in accepted {
        assert!(root.load(path).is_some(), "{path}");
    }
}

#[test]
fn text_is_decoded_and_line_ends_are_normalized() {
    let case = Case::new();
    case.put("a.py", b"\xef\xbb\xbfone\r\ntwo\rthree\xff\n");
    let text = "one\ntwo\nthree\u{fffd}\n".to_owned();
    assert_eq!(case.open().load("a.py"), Some((text, false)));
    assert_eq!(
        case.read("a.py"),
        "a.py (3 lines)\n1: one\n2: two\n3: three\u{fffd}"
    );
}

// --- Escapes ---------------------------------------------------------------------

#[test]
fn escapes_and_malformed_keys_are_denied() {
    let case = Case::new();
    case.put("a/b.py", "x = 1\n");
    let outside = case.base.join("outside.py");
    fs::write(&outside, "needle\n").unwrap();
    let root = case.open();
    let long = format!("{}.py", "x".repeat(2000));
    let deep = format!("{}b.py", "a/".repeat(17));
    for key in [
        "",
        ".",
        "..",
        "a/",
        "/a/b.py",
        "a//b.py",
        "a/./b.py",
        "a/../a/b.py",
        "../outside.py",
        "a/../../outside.py",
        outside.to_str().unwrap(),
        "a\\b.py",
        "a/b.py\0",
        "a/b.py\n",
        "\u{200c}.git/x.py",
        "missing.py",
        "a/b.py/c.py",
        &long,
        &deep,
    ] {
        assert_denied(&root, key);
        assert_eq!(root.canonical(key), None, "{key:?}");
    }
    assert_denied(&root, "a");
    assert!(root.load("a/b.py").is_some());
}

#[test]
fn links_and_special_files_are_denied() {
    let case = Case::new();
    let outside = case.base.join("outside");
    fs::create_dir(&outside).unwrap();
    fs::write(outside.join("needle.py"), "outside\n").unwrap();
    case.put("real/needle.py", "needle\n");
    symlink(outside.join("needle.py"), case.root.join("file_link.py")).unwrap();
    symlink(&outside, case.root.join("dir_link")).unwrap();
    symlink(case.root.join("real"), case.root.join("inner_link")).unwrap();
    symlink(&case.root, case.root.join("real/up")).unwrap();
    fs::hard_link(outside.join("needle.py"), case.root.join("hard.py")).unwrap();
    make_fifo(&case.root.join("pipe.py"));
    let _socket = UnixListener::bind(case.root.join("sock.py")).unwrap();
    let root = case.open();
    for key in [
        "file_link.py",
        "dir_link/needle.py",
        "inner_link/needle.py",
        "real/up/real/needle.py",
        "hard.py",
        "pipe.py",
        "sock.py",
        "real",
    ] {
        assert_denied(&root, key);
    }
    // Only an open file shows its link count, so the walk still lists the hard link.
    assert_eq!(root.walk(soon()), ["hard.py", "real/needle.py"]);
}

fn make_fifo(path: &Path) {
    let path = CString::new(path.to_str().unwrap()).unwrap();
    // SAFETY: `path` is NUL-terminated.
    assert_eq!(unsafe { libc::mkfifo(path.as_ptr(), 0o600) }, 0);
}

#[test]
fn a_directory_swapped_for_a_link_during_a_read_is_denied() {
    for operation in ["load", "canonical", "walk"] {
        let case = Case::new();
        let outside = case.base.join("outside");
        fs::create_dir(&outside).unwrap();
        fs::write(outside.join("a.py"), "outside\n").unwrap();
        fs::write(outside.join("other.py"), "outside\n").unwrap();
        case.put("pkg/a.py", "inside\n");
        let root = case.open();
        let (pkg, old) = (case.root.join("pkg"), case.root.join("old"));
        let swap = move || {
            fs::rename(&pkg, old).unwrap();
            symlink(outside, &pkg).unwrap();
        };
        swapping("pkg", swap, || match operation {
            "load" => assert_denied(&root, "pkg/a.py"),
            "canonical" => assert_eq!(root.canonical("pkg/a.py"), None),
            _ => assert_eq!(root.walk(soon()), Vec::<String>::new()),
        });
        assert!(case.root.join("old").exists(), "{operation}: no swap");
    }
}

#[test]
fn a_file_swapped_during_a_read_is_denied() {
    type Swap = fn(&Path, &Path);
    let swaps: [(&str, Swap); 3] = [
        ("link", |file, outside| symlink(outside, file).unwrap()),
        ("hard link", |file, outside| {
            fs::hard_link(outside, file).unwrap()
        }),
        // Opening a pipe without O_NONBLOCK would wait for a writer forever.
        ("pipe", |file, _| make_fifo(file)),
    ];
    for (name, swap) in swaps {
        let case = Case::new();
        let outside = case.base.join("outside.py");
        fs::write(&outside, "outside\n").unwrap();
        let file = case.put("a.py", "inside\n");
        let root = case.open();
        let replace = move || {
            fs::remove_file(&file).unwrap();
            swap(&file, &outside);
        };
        let (tx, rx) = std::sync::mpsc::channel();
        let reader = std::thread::spawn(move || {
            let loaded = swapping("a.py", replace, || root.load("a.py"));
            let _ = tx.send(loaded);
        });
        let result = rx.recv_timeout(Duration::from_secs(3));
        if result.is_err() && name == "pipe" {
            // Release an accidentally blocking open so the test can fail cleanly.
            use std::os::unix::fs::OpenOptionsExt;
            let _ = fs::OpenOptions::new()
                .write(true)
                .custom_flags(libc::O_NONBLOCK)
                .open(case.root.join("a.py"));
        }
        assert_eq!(
            result.expect("the replaced file blocked the reader"),
            None,
            "{name}"
        );
        reader.join().unwrap();
    }
}

#[test]
fn a_moved_root_keeps_its_open_directory() {
    let case = Case::new();
    case.put("a.py", "inside\n");
    let root = case.open();
    fs::rename(&case.root, case.base.join("moved")).unwrap();
    fs::create_dir(&case.root).unwrap();
    case.put("a.py", "replacement\n");
    assert_eq!(root.load("a.py"), Some(("inside\n".to_owned(), false)));
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    /// Whatever the key, a read returns the one inside file or nothing.
    #[test]
    fn no_key_reaches_an_outside_file(
        keys in prop::collection::vec(prop::collection::vec(
            prop::sample::select(vec![
                "", ".", "..", "/", "pkg", "PKG", "link", "file.py", "File.py", "link.py",
                "hard.py", "outside", "repo", ".git", "node_modules", "\0", "\\", "a\u{301}",
            ]), 1..7), 32),
    ) {
        let case = Case::new();
        let outside = case.base.join("outside");
        fs::create_dir(&outside).unwrap();
        fs::write(outside.join("file.py"), "outside\n").unwrap();
        for folder in ["", "pkg/", "pkg/pkg/"] {
            case.put(&format!("{folder}file.py"), "inside\n");
            symlink(&outside, case.root.join(folder).join("link")).unwrap();
            symlink(outside.join("file.py"), case.root.join(folder).join("link.py")).unwrap();
            fs::hard_link(outside.join("file.py"), case.root.join(folder).join("hard.py")).unwrap();
        }
        case.put(".git/file.py", "private\n");
        case.put("node_modules/file.py", "package\n");
        let root = case.open();
        for key in keys.iter().map(|parts| parts.join("/")) {
            if let Some((text, _)) = root.load(&key) {
                prop_assert_eq!(text, "inside\n", "{:?}", key);
            }
            if let Some(real) = root.canonical(&key) {
                // The last part can be any entry, but no folder above it can be a link.
                let (folders, _) = real.rsplit_once('/').unwrap_or_default();
                prop_assert!(folders.split('/').all(|part| matches!(part, "" | "pkg")));
                prop_assert_eq!(fold(&real), fold(&key));
            }
        }
    }
}

// --- Roots -----------------------------------------------------------------------

fn refusal(path: &Path, home: &Path) -> &'static str {
    match Root::open_outside(path, home) {
        Ok(root) => panic!("{} was opened", root.name),
        Err(reason) => reason,
    }
}

#[test]
fn private_and_missing_roots_are_refused() {
    let case = Case::new();
    let home = std::env::home_dir().unwrap();
    for name in [".git", ".SSH/x", "Keychains", "a/.aws/b"] {
        let inside = case.root.join(name);
        fs::create_dir_all(&inside).unwrap();
        assert_eq!(
            refusal(&inside, &home),
            "root is inside a private directory"
        );
    }
    symlink(case.root.join(".git"), case.root.join("alias")).unwrap();
    let alias = case.root.join("alias");
    assert_eq!(refusal(&alias, &home), "root is inside a private directory");
    for root in [&home, Path::new("/"), home.parent().unwrap()] {
        assert!(refusal(root, &home).starts_with("root must be a project directory"));
        assert!(Root::open(root).is_err());
    }
    let file = case.put("a.py", "x\n");
    for root in [case.root.join("gone"), file] {
        assert_eq!(refusal(&root, &home), UNREADABLE_ROOT);
    }
}

#[test]
fn a_root_swapped_while_it_opens_is_refused() {
    // The first case swaps a folder above the root, the second one the root itself.
    for swapped in ["parent", "project"] {
        let case = Case::new();
        for (side, text) in [("repo", "inside\n"), ("outside", "outside\n")] {
            let project = case.base.join(side).join("parent/project");
            fs::create_dir_all(&project).unwrap();
            fs::write(project.join("a.py"), text).unwrap();
        }
        let project = case.root.join("parent/project");
        assert!(Root::open(&project).is_ok());
        let [target, outside] = ["repo", "outside"].map(|side| {
            let parent = case.base.join(side).join("parent");
            if swapped == "parent" {
                parent
            } else {
                parent.join("project")
            }
        });
        let old = case.base.join("old");
        let moved = old.clone();
        let swap = move || {
            fs::rename(&target, moved).unwrap();
            symlink(outside, &target).unwrap();
        };
        let result = swapping(swapped, swap, || Root::open(&project).map(|root| root.name));
        assert_eq!(result, Err(UNREADABLE_ROOT), "{swapped}");
        assert!(old.exists(), "{swapped}: no swap");
        // Without a race, the link is resolved first and the project behind it opens.
        let root = Root::open(&project).unwrap();
        assert!(root.name.contains("/outside/"), "{}", root.name);
    }
}

#[test]
fn a_root_behind_an_alias_or_an_unlisted_folder_opens() {
    let case = Case::new();
    let project = case.put("hall/project/a.py", "inside\n");
    let project = project.parent().unwrap();
    // On macOS /tmp is a link to /private/tmp.
    let alias = Path::new("/tmp").join(project.strip_prefix(case.base.parent().unwrap()).unwrap());
    symlink(project, case.base.join("alias")).unwrap();
    let hall = case.root.join("hall");
    for mode in [0o700, 0o100] {
        fs::set_permissions(&hall, fs::Permissions::from_mode(mode)).unwrap();
        for path in [project, &alias, &case.base.join("alias")] {
            let root = Root::open(path).unwrap();
            assert_eq!(Path::new(&root.name), project);
            assert!(root.load("a.py").is_some());
        }
    }
    fs::set_permissions(&hall, fs::Permissions::from_mode(0o700)).unwrap();
}

#[test]
fn system_and_settings_roots_are_refused() {
    let case = Case::new();
    let home = case.base.join("home");
    for name in [
        "Library/x",
        ".config/x",
        ".local/share/x",
        ".t3/worktrees/repo",
        "code/Library",
    ] {
        fs::create_dir_all(home.join(name)).unwrap();
    }
    let system = [
        "/etc",
        "/private/etc",
        "/System",
        "/System/Library",
        "/Library",
        "/usr",
        "/usr/lib",
        "/var",
        "/private/var",
        "/var/log",
        "/private",
        "/tmp",
        "/private/tmp",
        "/var/tmp",
    ];
    for root in system
        .map(Path::new)
        .into_iter()
        .filter(|root| root.exists())
    {
        // The test home is inside /private/tmp, which would match the home rule first.
        let elsewhere = Path::new("/Users/nobody/home");
        assert_eq!(
            refusal(root, elsewhere),
            "root is inside a system directory"
        );
    }
    for name in ["Library", "Library/x", ".config/x", ".local/share/x"] {
        assert_eq!(
            refusal(&home.join(name), &home),
            "root is inside a personal settings directory"
        );
    }
    let default_temp = tempfile::tempdir().unwrap();
    for path in [
        home.join(".t3/worktrees/repo"),
        home.join("code/Library"),
        case.root.clone(),
        default_temp.path().to_path_buf(),
    ] {
        fs::write(path.join("needle.py"), "x = 1\n").unwrap();
        let root = Root::open_outside(&path, &home).unwrap();
        assert_eq!(Path::new(&root.name), path.canonicalize().unwrap());
        assert_eq!(root.walk(soon()), ["needle.py"]);
    }
}

// --- Listing ---------------------------------------------------------------------

#[test]
fn the_walk_is_sorted_and_lists_shallow_files_first() {
    let case = Case::new();
    for path in [
        "b/a.py",
        "z.py",
        "a/deep/x.py",
        "a/b.py",
        "B.py",
        "a/a.py",
        "é.py",
    ] {
        case.put(path, "x\n");
    }
    // A worktree has a .git file instead of a folder.
    case.put(".git", "gitdir: /elsewhere/.git/worktrees/x\n");
    let root = case.open();
    let expected = [
        "B.py",
        "z.py",
        "é.py",
        "a/a.py",
        "a/b.py",
        "b/a.py",
        "a/deep/x.py",
    ];
    // A shared read position would leave the second listing empty.
    for _ in 0..2 {
        assert_eq!(root.walk(soon()), expected);
    }
}

#[test]
fn the_walk_stops_at_its_limits() {
    let case = Case::new();
    for i in 0..60 {
        case.put(&format!("noise/mod_{i}.py"), "x\n");
    }
    let deep = format!("{}a.py", "d/".repeat(MAX_DEPTH));
    let too_deep = format!("{}b.py", "d/".repeat(MAX_DEPTH + 1));
    case.put(&deep, "x\n");
    case.put(&too_deep, "x\n");
    let root = case.open();
    let all = root.walk(soon());
    assert_eq!(all.len(), 61);
    assert!(all.contains(&deep));
    assert!(root.load(&deep).is_some());
    assert_denied(&root, &too_deep);
    // Two of the ten entries are the folders "noise" and "d".
    let some = root.walk_within(soon(), 10);
    assert!(some.len() <= 8, "{some:?}");
    assert_eq!(root.walk(Instant::now()), Vec::<String>::new());
}

#[test]
fn one_large_folder_does_not_hide_the_others() {
    let case = Case::new();
    fs::create_dir(case.root.join("a")).unwrap();
    for i in 0..MAX_DIR_ENTRIES + 50 {
        fs::File::create(case.root.join(format!("a/{i}.py"))).unwrap();
    }
    case.put("b/x.py", "x\n");
    let found = case.open().walk(soon());
    assert_eq!(found.len(), MAX_DIR_ENTRIES + 1);
    assert_eq!(found.last().unwrap(), "b/x.py");
}

#[test]
fn a_shared_root_gives_every_thread_the_same_answer() {
    let case = Case::new();
    for i in 0..200 {
        case.put(&format!("p{}/mod_{i}.py", i % 10), "x\n");
    }
    let root = case.open();
    let expected = root.walk(soon());
    assert_eq!(expected.len(), 200);
    std::thread::scope(|scope| {
        for _ in 0..8 {
            scope.spawn(|| {
                assert_eq!(root.walk(soon()), expected);
                assert_eq!(root.canonical("p3/mod_3.py").unwrap(), "p3/mod_3.py");
                assert!(root.load("p3/mod_3.py").is_some());
            });
        }
    });
}

#[test]
fn canonical_returns_the_spelling_on_disk() {
    let case = Case::new();
    case.put("src/cart.ts", "x\n");
    case.put("src/cafe\u{301}.ts", "x\n");
    let ignores_case = case.root.join("SRC/Cart.ts").exists();
    let ignores_form = case.root.join("src/caf\u{e9}.ts").exists();
    let root = case.open();
    let on_disk = |key: &str, exists: bool| exists.then(|| key.to_owned());
    assert_eq!(root.canonical("src/cart.ts"), on_disk("src/cart.ts", true));
    assert_eq!(
        root.canonical("SRC/Cart.ts"),
        on_disk("src/cart.ts", ignores_case)
    );
    assert_eq!(
        root.canonical("src/caf\u{e9}.ts"),
        on_disk("src/cafe\u{301}.ts", ignores_form)
    );
    assert_eq!(root.canonical("src/gone.ts"), None);
}

#[test]
fn reads_write_nothing_and_close_every_descriptor() {
    let case = Case::new();
    case.put("a.py", "needle\n");
    case.put("pkg/b.py", "needle\n");
    symlink("/etc", case.root.join("link")).unwrap();
    let state = || {
        ["", "a.py", "pkg", "pkg/b.py"].map(|path| {
            let info = fs::metadata(case.root.join(path)).unwrap();
            (
                info.dev(),
                info.ino(),
                info.mtime(),
                info.mtime_nsec(),
                info.len(),
            )
        })
    };
    let before = state();
    let ids: HashSet<_> = before.iter().map(|state| (state.0, state.1)).collect();
    {
        let root = case.open();
        for _ in 0..5 {
            root.walk(soon());
            assert!(root.read("pkg/b.py", &[1]).is_some());
            assert!(root.canonical("pkg/b.py").is_some());
            assert_denied(&root, "missing/a.py");
            assert_denied(&root, "link/a.py");
        }
        // Tests share a process, so count only descriptors for this project.
        assert_eq!(open_descriptors(&ids), 1, "only the root stays open");
    }
    assert_eq!(open_descriptors(&ids), 0);
    assert_eq!(state(), before);
}

fn open_descriptors(ids: &HashSet<(u64, u64)>) -> usize {
    (0..4096)
        .filter(|fd| {
            let mut info = MaybeUninit::<libc::stat>::uninit();
            // SAFETY: fstat accepts any number and fills the record when it returns 0.
            let status = unsafe { libc::fstat(*fd, info.as_mut_ptr()) };
            // SAFETY: see above.
            status == 0 && {
                let info = unsafe { info.assume_init() };
                ids.contains(&(info.st_dev as u64, info.st_ino))
            }
        })
        .count()
}

// --- Names -----------------------------------------------------------------------

#[test]
fn words_split_at_case_changes_and_digits() {
    for (name, expected) in [
        ("SessionStore.ts", vec!["session", "store", "ts"]),
        ("HTTPServer2", vec!["http", "server", "2"]),
        ("api_key-v10", vec!["api", "key", "v", "10"]),
        ("serviceAccountKey", vec!["service", "account", "key"]),
        ("caf\u{e9}Bar", vec!["caf", "bar"]),
        ("__", vec![]),
    ] {
        assert_eq!(words(name), expected, "{name}");
    }
}

#[test]
fn fold_ignores_case_and_composition() {
    assert_eq!(fold("SRC/Cart.ts"), "src/cart.ts");
    assert_eq!(fold("cafe\u{301}"), fold("CAF\u{c9}"));
    assert_eq!(fold("Straße"), fold("STRASSE"));
    assert_ne!(fold("cafe"), fold("caf\u{e9}"));
}

// --- Rendering -------------------------------------------------------------------

#[test]
fn a_read_centres_on_the_focus_line() {
    let case = Case::new();
    let mut body: Vec<String> = (1..=3000).map(|i| format!("value_{i} = {i}")).collect();
    body[2499] = "def rare_target(): pass".to_owned();
    case.put("big.py", body.join("\n"));
    let root = case.open();
    assert!(!root.read("big.py", &[]).unwrap().contains("rare_target"));
    let shown = root.read("big.py", &[2500]).unwrap();
    assert!(shown.starts_with("big.py (3000 lines)\n1: value_1 = 1\n"));
    assert!(shown.contains("\n2500: def rare_target(): pass\n"));
    assert!(shown.ends_with("-3000 omitted]"));
    // Several distant matches must all appear with their neighbours.
    let shown = root.read("big.py", &[900, 0, 9999, 2500, 1700]).unwrap();
    for line in [894, 900, 908, 1700, 2500] {
        assert!(shown.contains(&format!("\n{line}: ")), "{line}");
    }
}

#[test]
fn long_lines_and_oversized_files_are_marked() {
    let case = Case::new();
    let long = format!("{}{}\n", "a = 1\n".repeat(50), "b".repeat(900));
    case.put("long.py", long);
    let cut = format!("\n51: {} [rest of line omitted]", "b".repeat(300));
    assert!(case.read("long.py").ends_with(&cut));
    case.put("huge.py", "a = 1\n".repeat(200_000));
    let (text, truncated) = case.open().load("huge.py").unwrap();
    assert_eq!((text.len(), truncated), (MAX_FILE_BYTES, true));
    let shown = case.read("huge.py");
    assert!(shown.starts_with("huge.py (166667+ lines)\n"));
    assert!(shown.ends_with("\n[file continues after 1000000 bytes; rest omitted]"));
    case.put("exact.py", "a = 12345\n".repeat(100_000));
    assert!(!case.open().load("exact.py").unwrap().1);
}

#[test]
fn control_characters_are_replaced() {
    let shown = render(
        "a.py",
        "a\tb\x1b[31m\u{202e}c\u{a0}d e\u{301}\n",
        false,
        &[],
    );
    assert_eq!(
        shown,
        "a.py (1 lines)\n1: a\tb\u{fffd}[31m\u{fffd}c\u{fffd}d e\u{301}"
    );
}

#[test]
fn secret_values_are_redacted() {
    let case = Case::new();
    // Built at run time so this file holds no token-shaped text.
    let token = format!("gh{}{}", "p_", "a1".repeat(18));
    case.put(
        "client.py",
        format!("KEY = '{token}'\nURL = 'postgres://bob:hunter22@db/x'\npassword = compute()\n"),
    );
    case.put(
        "settings.yaml",
        "password: hunter22\nport: 80\nsecret: ${FROM_ENV}\nAPI-KEY = \"hunter22\"\n\
         tokens: abc\nsecret: $hunter22\nurl: https://a:hunter22@b, https://c:hunter22@d\n",
    );
    assert_eq!(
        case.read("client.py"),
        "client.py (3 lines)\n1: KEY = '[redacted]'\n\
         2: URL = 'postgres://bob:[redacted]@db/x'\n3: password = compute()"
    );
    assert_eq!(
        case.read("settings.yaml"),
        "settings.yaml (7 lines)\n1: password: [redacted]\n2: port: 80\n3: secret: ${FROM_ENV}\n\
         4: API-KEY = [redacted]\n5: tokens: abc\n6: secret: [redacted]\n\
         7: url: https://a:[redacted]@b, https://c:[redacted]@d"
    );
}

/// Token shapes, split so that this file holds no token-shaped text.
fn any_token() -> impl Strategy<Value = String> {
    prop_oneof![
        "[A-Za-z0-9_-]{20,60}".prop_map(|body| format!("sk{}{body}", "-")),
        "[A-Za-z0-9]{16,30}".prop_map(|body| format!("sk{}{body}", "_live_")),
        "[pousr]_[A-Za-z0-9]{30,50}".prop_map(|body| format!("g{}{body}", "h")),
        "[A-Za-z0-9_]{30,50}".prop_map(|body| format!("github{}{body}", "_pat_")),
        "[0-9A-Z]{16}".prop_map(|body| format!("AK{}{body}", "IA")),
        "[A-Za-z0-9_-]{35}".prop_map(|body| format!("AI{}{body}", "za")),
        "[abprs]-[A-Za-z0-9-]{10,50}".prop_map(|body| format!("xo{}{body}", "x")),
        "[A-Za-z0-9_-]{10,20}".prop_map(|body| format!("ey{0}{body}.ey{0}{body}.{body}", "J")),
    ]
}

proptest! {
    /// A token never shows, not even the part before the end of a cut line.
    #[test]
    fn tokens_are_redacted_at_any_position(
        token in any_token(),
        before in "([ -~é\u{301}\t]{0,320}[ '\"=(,;é\u{301}])?",
        after in "([ '\"),;][ -~]{0,40})?",
        name in prop::sample::select(vec!["a.py", "a.yaml"]),
    ) {
        let shown = render(name, &format!("{before}{token}{after}\n"), false, &[]);
        prop_assert!(!shown.contains(&token[..12]), "{}", shown);
    }

    /// A read stays within its limit, and each line is shown whole or counted as omitted.
    #[test]
    fn output_is_bounded_and_accounts_for_every_line(
        lines in prop_oneof![
            prop::collection::vec("[ -~é\t]{0,40}", 0..80),
            prop::collection::vec("[ -~é\t]{0,40}", 500..1200),
            prop::collection::vec("[a-zé]{250,350}", 0..40),
            prop::collection::vec("[a-z]{0,3}", 0..2000),
        ],
        focus in prop::collection::vec(0..1500usize, 0..6),
        truncated: bool,
    ) {
        let text: String = lines.iter().map(|line| format!("{line}\n")).collect();
        let shown = render("f.py", &text, truncated, &focus);
        prop_assert!(shown.chars().count() <= MAX_READ_CHARS);

        let mut rows: Vec<&str> = shown.split('\n').skip(1).collect();
        if truncated {
            prop_assert!(rows.pop().unwrap().starts_with("[file continues"));
        }
        let mut next = 1;
        for row in rows {
            if let Some(gap) = row.strip_prefix("[lines ") {
                let (first, last) = gap.strip_suffix(" omitted]").unwrap().split_once('-').unwrap();
                prop_assert_eq!(first.parse::<usize>().unwrap(), next);
                next = last.parse::<usize>().unwrap() + 1;
            } else {
                let (number, line) = row.split_once(": ").unwrap();
                prop_assert_eq!(number.parse::<usize>().unwrap(), next);
                let source: String = lines[next - 1].chars().take(MAX_LINE_CHARS).collect();
                // A random line can look like a URL password, which render() hides.
                prop_assert!(line.starts_with(&source) || line.contains("[redacted]"));
                next += 1;
            }
        }
        prop_assert_eq!(next, lines.len() + 1);
        if let Some(first) = focus.iter().find(|line| (1..=lines.len()).contains(*line)) {
            let row = format!("\n{first}: ");
            prop_assert!(shown.contains(&row), "line {} is missing", first);
        }
    }
}

#[test]
fn hostile_lines_do_not_stall_a_read() {
    let case = Case::new();
    let root = case.open();
    for (i, unit) in [
        "ask-",
        "sk-é",
        "://a:b",
        "://",
        "token-",
        "password= ",
        "eyJa.",
        "AKIA",
    ]
    .iter()
    .enumerate()
    {
        let key = format!("h{i}.yaml");
        let line = unit.repeat(900_000 / unit.len());
        case.put(&key, format!("{}{line}\n", "x\n".repeat(1900)));
        let started = Instant::now();
        assert!(root.read(&key, &[1901]).is_some());
        let took = started.elapsed();
        assert!(took < Duration::from_secs(5), "{unit:?} took {took:?}");
    }
}
