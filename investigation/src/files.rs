//! Bounded, read-only access to project files.
//!
//! Every open goes component by component through directory descriptors with
//! O_NOFOLLOW, so a symlink swapped in mid-run cannot escape the root.
//! Nothing here executes project code, starts a process or writes a file.

use std::collections::VecDeque;
use std::ffi::{CStr, CString};
use std::fs::{self, File};
use std::io::{self, Read};
use std::mem::MaybeUninit;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd, FromRawFd, IntoRawFd, OwnedFd};
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::ptr::{self, NonNull};
use std::sync::LazyLock;
use std::time::Instant;

use regex::Regex;
use unicode_casefold::UnicodeCaseFold;
use unicode_normalization::UnicodeNormalization;

mod render;
#[cfg(test)]
mod tests;

const MAX_FILE_BYTES: usize = 1_000_000;
const MAX_ENTRIES: usize = 20_000;
const MAX_DIR_ENTRIES: usize = 4_000;
const MAX_DEPTH: usize = 16;
const MAX_KEY_CHARS: usize = 1024;

/// Source file suffixes and their languages.
#[rustfmt::skip]
pub const CODE: &[(&str, &str)] = &[
    (".py", "Python"), (".pyi", "Python"), (".js", "JavaScript"), (".jsx", "JavaScript"),
    (".mjs", "JavaScript"), (".cjs", "JavaScript"), (".ts", "TypeScript"), (".tsx", "TypeScript"),
    (".mts", "TypeScript"), (".cts", "TypeScript"), (".vue", "Vue"), (".svelte", "Svelte"),
    (".astro", "Astro"), (".go", "Go"), (".rs", "Rust"), (".java", "Java"), (".kt", "Kotlin"),
    (".kts", "Kotlin"), (".scala", "Scala"), (".groovy", "Groovy"), (".swift", "Swift"),
    (".m", "Objective-C"), (".mm", "Objective-C"), (".c", "C"), (".h", "C/C++"), (".cc", "C++"),
    (".cpp", "C++"), (".cxx", "C++"), (".hh", "C++"), (".hpp", "C++"), (".cs", "C#"), (".fs", "F#"),
    (".rb", "Ruby"), (".rake", "Ruby"), (".php", "PHP"), (".pl", "Perl"), (".pm", "Perl"),
    (".lua", "Lua"), (".dart", "Dart"), (".ex", "Elixir"), (".exs", "Elixir"), (".erl", "Erlang"),
    (".clj", "Clojure"), (".hs", "Haskell"), (".ml", "OCaml"), (".r", "R"), (".jl", "Julia"),
    (".zig", "Zig"), (".sh", "Shell"), (".bash", "Shell"), (".zsh", "Shell"), (".fish", "Shell"),
    (".ps1", "PowerShell"), (".sql", "SQL"), (".prisma", "Prisma"), (".graphql", "GraphQL"),
    (".proto", "Protobuf"), (".css", "CSS"), (".scss", "SCSS"), (".less", "Less"),
    (".html", "HTML"), (".erb", "ERB"),
];
#[rustfmt::skip]
pub const CONFIG: &[&str] = &[
    ".json", ".jsonc", ".yaml", ".yml", ".toml", ".ini", ".cfg", ".conf",
    ".properties", ".xml", ".gradle", ".cmake", ".mod", ".tf", ".csproj",
];
#[rustfmt::skip]
pub const CONFIG_NAMES: &[&str] = &[
    "dockerfile", "makefile", "gnumakefile", "justfile", "procfile",
    "rakefile", "gemfile", "jenkinsfile", "requirements.txt", "cmakelists.txt",
];
#[rustfmt::skip]
pub const MANIFESTS: &[&str] = &[
    "package.json", "tsconfig.json", "pyproject.toml", "setup.cfg", "setup.py",
    "requirements.txt", "cargo.toml", "go.mod", "pom.xml", "build.gradle",
    "build.gradle.kts", "gemfile", "composer.json", "makefile", "dockerfile",
];

#[rustfmt::skip]
const SKIP_DIRS: &[&str] = &[
    "node_modules", "bower_components", "jspm_packages", "vendor", "vendored",
    "third_party", "third-party", "thirdparty", "external", "externals", "pods",
    "carthage", "deriveddata", "venv", "virtualenv", "site-packages", "dist-packages",
    "__pycache__", "__pypackages__", "dist", "build", "out", "target", "obj", "coverage",
    "htmlcov", "generated", "__generated__", "storybook-static", "logs", "tmp",
];
#[rustfmt::skip]
const PRIVATE_DIRS: &[&str] = &["secret", "secrets", "credential", "credentials", "private", "certs"];
#[rustfmt::skip]
const PRIVATE_ROOTS: &[&str] = &[
    ".git", ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", "keychains",
];
const HOME_CONFIG: &[&str] = &["library", ".config", ".local"];
#[rustfmt::skip]
const PRIVATE_STEMS: &[&str] = &[
    "secret", "secrets", "credential", "credentials", "password", "passwords",
];
/// Private in configuration names, together with PRIVATE_STEMS.
#[rustfmt::skip]
const PRIVATE_WORDS: &[&str] = &[
    "passwd", "token", "tokens", "apikey", "apikeys", "auth",
    "oauth", "serviceaccount", "kubeconfig", "keystore",
];

const UNREADABLE_ROOT: &str = "Unable to read the project directory. Use ordinary tools.";

/// Resolved, case-folded locations that hold system or personal settings, not projects.
static SYSTEM_ROOT: LazyLock<Regex> = LazyLock::new(|| {
    regex(concat!(
        r"^(?:/(?:private/)?(?:etc|var|tmp)(?:/|$)|/private$",
        r"|/(?:system|library|usr|bin|sbin|dev|proc|sys|boot|run|lib|lib64|applications)(?:/|$))",
    ))
});
static TEMP_ROOT: LazyLock<Regex> =
    LazyLock::new(|| regex(r"^/(?:private/)?(?:tmp|var/tmp|var/folders/[^/]+/[^/]+/t)/."));
static GENERATED_NAME: LazyLock<Regex> = LazyLock::new(|| {
    regex(concat!(
        r"(?i)^(?:package-lock|npm-shrinkwrap|pnpm-lock|packages\.lock)\.",
        r"|[.\-](?:min|bundle|chunk)\.(?:js|mjs|cjs|css)$",
        r"|_pb2(?:_grpc)?\.pyi?$|\.pb\.(?:go|cc|h)$",
        r"|[._](?:generated|gen|g)\.[\p{L}\p{N}_]+$",
    ))
});
// Patterns here and in render.rs use ASCII word boundaries. Next to an ASCII word they
// hold wherever a Unicode boundary holds, so they can only exclude or redact more.
static GENERATED_TEXT: LazyLock<Regex> = LazyLock::new(|| {
    regex(concat!(
        r"(?i)@generated(?-u:\b)",
        r"|(?-u:\b)(?:auto-?)?generated(?-u:\b)[^\n]{0,120}(?-u:\b)do not (?:edit|modify)",
        r"|(?-u:\b)do not (?:edit|modify)(?-u:\b)[^\n]{0,120}(?-u:\b)generated(?-u:\b)",
    ))
});
static PRIVATE_KEY: LazyLock<Regex> = LazyLock::new(|| {
    regex(r"-----BEGIN [A-Z ]*PRIVATE KEY-----(?:[\s\x1c-\x1f]|\\n|\\r)*[A-Za-z0-9+/=]{16}")
});
/// Control, format, unassigned and separator characters, except the plain space.
static UNPRINTABLE: LazyLock<Regex> = LazyLock::new(|| regex(r"[\p{C}\p{Z}--\x20]"));
static WORD_BREAK: LazyLock<Regex> =
    LazyLock::new(|| regex(r"([a-z0-9])([A-Z])|([A-Z])([A-Z][a-z])"));
static WORD: LazyLock<Regex> = LazyLock::new(|| regex(r"[A-Za-z]+|\d+"));

fn regex(pattern: &str) -> Regex {
    Regex::new(pattern).expect("the pattern is a valid constant")
}

/// Split a name at case changes, digits and punctuation, in lower case.
pub fn words(name: &str) -> Vec<String> {
    let spaced = WORD_BREAK.replace_all(name, "${1}${3} ${2}${4}");
    WORD.find_iter(&spaced)
        .map(|word| word.as_str().to_ascii_lowercase())
        .collect()
}

/// Whether a folder with this name may be listed and read.
pub fn dir_allowed(name: &str) -> bool {
    let folded = casefold(name);
    is_plain(name)
        && !SKIP_DIRS.contains(&folded.as_str())
        && !PRIVATE_DIRS.contains(&folded.as_str())
        && !folded.ends_with(".egg-info")
        && !folded.ends_with(".xcassets")
}

/// Normalize a path so that spellings macOS treats as one file compare equal.
pub fn fold(path: &str) -> String {
    if path.is_ascii() {
        return path.to_ascii_lowercase();
    }
    path.nfc().case_fold().collect()
}

fn casefold(name: &str) -> String {
    if name.is_ascii() {
        return name.to_ascii_lowercase();
    }
    name.case_fold().collect()
}

fn is_plain(name: &str) -> bool {
    !name.starts_with('.') && !name.contains('\\') && !UNPRINTABLE.is_match(name)
}

/// The last suffix with its dot. Callers have already rejected leading dots.
fn suffix(name: &str) -> &str {
    name.rfind('.').map_or("", |at| &name[at..])
}

fn is_code(suffix: &str) -> bool {
    CODE.iter().any(|(known, _)| *known == suffix)
}

fn file_allowed(name: &str) -> bool {
    if !is_plain(name) || GENERATED_NAME.is_match(name) {
        return false;
    }
    let folded = casefold(name);
    let stem = folded.split('.').next().unwrap_or_default();
    if PRIVATE_STEMS.contains(&stem) {
        return false;
    }
    let suffix = suffix(&folded);
    if is_code(suffix) {
        return true;
    }
    let is_private = |word: &str| PRIVATE_STEMS.contains(&word) || PRIVATE_WORDS.contains(&word);
    let words = words(name);
    if words.iter().any(|word| is_private(word))
        || words.windows(2).any(|pair| is_private(&pair.concat()))
    {
        return false;
    }
    // Extensionless files need a shebang; decode() checks it.
    suffix.is_empty() || CONFIG.contains(&suffix) || CONFIG_NAMES.contains(&folded.as_str())
}

/// Split a key into its folders and file name. Return None for an excluded path.
fn split_key(key: &str) -> Option<(Vec<&str>, &str)> {
    if key.chars().nth(MAX_KEY_CHARS).is_some() {
        return None;
    }
    let mut folders: Vec<&str> = key.split('/').collect();
    let is_normal = |part: &&str| !matches!(*part, "" | "." | "..");
    if !folders.iter().all(is_normal) || folders.len() > MAX_DEPTH + 1 {
        return None;
    }
    let name = folders.pop()?;
    (folders.iter().all(|folder| dir_allowed(folder)) && file_allowed(name))
        .then_some((folders, name))
}

/// An open project directory. All reads are relative to its descriptor.
pub struct Root {
    /// Canonical absolute path.
    pub name: String,
    fd: OwnedFd,
}

impl Root {
    /// Open a project directory. Refuse home, system, private and settings directories.
    pub fn open(path: &Path) -> Result<Self, &'static str> {
        let home = std::env::home_dir().ok_or(UNREADABLE_ROOT)?;
        Self::open_outside(path, &home)
    }

    fn open_outside(path: &Path, home: &Path) -> Result<Self, &'static str> {
        let real = fs::canonicalize(path).map_err(|_| UNREADABLE_ROOT)?;
        let home = fs::canonicalize(home).unwrap_or_else(|_| home.to_path_buf());
        let name = real.to_str().ok_or(UNREADABLE_ROOT)?;
        if home.starts_with(&real) {
            return Err("root must be a project directory, not a home or system directory");
        }
        if name
            .split('/')
            .any(|part| PRIVATE_ROOTS.contains(&casefold(part).as_str()))
        {
            return Err("root is inside a private directory");
        }
        let folded = casefold(name);
        if SYSTEM_ROOT.is_match(&folded) && !TEMP_ROOT.is_match(&folded) {
            return Err("root is inside a system directory");
        }
        let in_home = real.strip_prefix(&home).ok();
        let top = in_home.and_then(|inner| inner.iter().next()?.to_str());
        if top.is_some_and(|top| HOME_CONFIG.contains(&casefold(top).as_str())) {
            return Err("root is inside a personal settings directory");
        }
        let fd = open_absolute(name).ok_or(UNREADABLE_ROOT)?;
        Ok(Self {
            name: name.to_owned(),
            fd,
        })
    }

    /// List allowed files breadth first, so shallow files survive the entry limit.
    pub fn walk(&self, deadline: Instant) -> Vec<String> {
        self.walk_within(deadline, MAX_ENTRIES)
    }

    fn walk_within(&self, deadline: Instant, mut budget: usize) -> Vec<String> {
        let mut found = Vec::new();
        let mut queue = VecDeque::from([Vec::<String>::new()]);
        while budget > 0 && Instant::now() < deadline {
            let Some(parts) = queue.pop_front() else {
                break;
            };
            let Some((mut files, mut folders)) = self.list(&parts, &mut budget) else {
                continue;
            };
            files.sort_unstable();
            folders.sort_unstable();
            let join = |name| [parts.as_slice(), &[name]].concat();
            found.extend(files.into_iter().map(|name| join(name).join("/")));
            queue.extend(folders.into_iter().map(join));
        }
        found
    }

    /// Return the allowed files and folders in one directory, without following links.
    fn list(&self, parts: &[String], budget: &mut usize) -> Option<(Vec<String>, Vec<String>)> {
        let dir = self.open_dir(parts)?;
        let (mut files, mut folders) = (Vec::new(), Vec::new());
        for entry in Entries::open(dir.as_fd()).ok()?.take(MAX_DIR_ENTRIES) {
            let (name, kind) = entry.ok()?;
            *budget -= 1;
            // A name that is not UTF-8 cannot be a key.
            if let Ok(text) = name.to_str() {
                match resolve_kind(dir.as_fd(), &name, kind) {
                    libc::S_IFDIR if parts.len() < MAX_DEPTH && dir_allowed(text) => {
                        folders.push(text.to_owned());
                    }
                    libc::S_IFREG if file_allowed(text) => files.push(text.to_owned()),
                    _ => {}
                }
            }
            if *budget == 0 {
                break;
            }
        }
        Some((files, folders))
    }

    /// Return the key as spelled on disk: macOS opens src/Cart.ts for src/cart.ts.
    /// The entry exists and its path is allowed, but only load() checks what it is.
    pub fn canonical(&self, key: &str) -> Option<String> {
        let (folders, name) = split_key(key)?;
        let mut dir = self.fd.try_clone().ok()?;
        let mut real = Vec::new();
        for folder in folders {
            let spelled = spelling(dir.as_fd(), folder)?;
            dir = open_child(dir.as_fd(), &spelled)?;
            real.push(spelled);
        }
        real.push(spelling(dir.as_fd(), name)?);
        let key = real.join("/");
        split_key(&key)?;
        Some(key)
    }

    /// Read one allowed text file, and say whether it was cut at the size limit.
    pub fn load(&self, key: &str) -> Option<(String, bool)> {
        let (folders, name) = split_key(key)?;
        let parent = self.open_dir(&folders)?;
        let path = CString::new(name).ok()?;
        // Check before opening too: opening a device can have side effects.
        if kind_at(parent.as_fd(), &path)? != libc::S_IFREG {
            return None;
        }
        let file = File::from(open_at(Some(parent.as_fd()), &path, libc::O_NONBLOCK).ok()?);
        let info = file.metadata().ok()?;
        if !info.is_file() || info.nlink() != 1 {
            return None;
        }
        let mut data = Vec::new();
        file.take(MAX_FILE_BYTES as u64 + 1)
            .read_to_end(&mut data)
            .ok()?;
        let truncated = data.len() > MAX_FILE_BYTES;
        data.truncate(MAX_FILE_BYTES);
        Some((decode(name, &data)?, truncated))
    }

    /// Return at most 5000 characters of numbered lines, with omissions marked.
    /// The lines nearest to the focus line numbers come first.
    pub fn read(&self, key: &str, focus: &[usize]) -> Option<String> {
        let (text, truncated) = self.load(key)?;
        Some(render::render(key, &text, truncated, focus))
    }

    fn open_dir(&self, parts: &[impl AsRef<str>]) -> Option<OwnedFd> {
        let mut dir = self.fd.try_clone().ok()?;
        for part in parts {
            dir = open_child(dir.as_fd(), part.as_ref())?;
        }
        Some(dir)
    }
}

/// Return the text of an allowed file. Refuse binary, generated and private content.
fn decode(name: &str, data: &[u8]) -> Option<String> {
    if memchr::memchr(0, data).is_some() {
        return None;
    }
    let is_known = name.contains('.') || CONFIG_NAMES.contains(&casefold(name).as_str());
    if !is_known && !data.starts_with(b"#!") {
        return None;
    }
    let text = String::from_utf8_lossy(data.strip_prefix(b"\xef\xbb\xbf").unwrap_or(data));
    let replaced = text.matches('\u{fffd}').count();
    if replaced > 8 && replaced > 8 + text.chars().count() / 20 {
        return None;
    }
    let text = if text.contains('\r') {
        text.replace("\r\n", "\n").replace('\r', "\n")
    } else {
        text.into_owned()
    };
    let head = text
        .char_indices()
        .nth(1500)
        .map_or(&*text, |(at, _)| &text[..at]);
    if GENERATED_TEXT.is_match(head) || is_minified(&text) || PRIVATE_KEY.is_match(&text) {
        return None;
    }
    Some(text)
}

fn is_minified(text: &str) -> bool {
    if text.len() <= 5000 {
        return false;
    }
    let chars = text.chars().count();
    chars > 5000 && chars > 500 * (memchr::memchr_iter(b'\n', text.as_bytes()).count() + 1)
}

/// Find the one entry that names this file on disk.
fn spelling(dir: BorrowedFd, part: &str) -> Option<String> {
    kind_at(dir, &CString::new(part).ok()?)?;
    let folded = fold(part);
    let mut same = Vec::new();
    for entry in Entries::open(dir).ok()?.take(MAX_ENTRIES) {
        let (name, _) = entry.ok()?;
        let Ok(name) = name.to_str() else { continue };
        if name == part {
            return Some(name.to_owned());
        }
        if fold(name) == folded {
            same.push(name.to_owned());
        }
    }
    (same.len() == 1).then(|| same.remove(0))
}

/// Open a resolved directory one component at a time. A component that became a link
/// after the checks on the path cannot redirect it.
fn open_absolute(path: &str) -> Option<OwnedFd> {
    let mut parts = path.split('/').filter(|part| !part.is_empty()).peekable();
    let mut dir = open_at(None, c"/", SEARCH_ONLY).ok()?;
    while let Some(part) = parts.next() {
        let flags = match parts.peek() {
            Some(_) => SEARCH_ONLY,
            None => libc::O_DIRECTORY,
        };
        dir = open_at(Some(dir.as_fd()), &CString::new(part).ok()?, flags).ok()?;
    }
    Some(dir)
}

/// Open a subdirectory. Refuse links and virtual environments.
fn open_child(dir: BorrowedFd, name: &str) -> Option<OwnedFd> {
    let child = open_at(Some(dir), &CString::new(name).ok()?, libc::O_DIRECTORY).ok()?;
    kind_at(child.as_fd(), c"pyvenv.cfg")
        .is_none()
        .then_some(child)
}

// --- System calls ------------------------------------------------------------

/// Enough to open an entry inside a directory that this user may enter but not list.
#[cfg(any(target_os = "linux", target_os = "android"))]
const SEARCH_ONLY: libc::c_int = libc::O_DIRECTORY | libc::O_PATH;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const SEARCH_ONLY: libc::c_int = libc::O_SEARCH;

/// Open read-only without following a link in the last component.
fn open_at(dir: Option<BorrowedFd>, name: &CStr, flags: libc::c_int) -> io::Result<OwnedFd> {
    #[cfg(test)]
    tests::before_open(name);
    let dir = dir.map_or(libc::AT_FDCWD, |dir| dir.as_raw_fd());
    let flags = flags | libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    loop {
        // SAFETY: `name` is NUL-terminated and `dir` stays open during the call.
        let fd = unsafe { libc::openat(dir, name.as_ptr(), flags) };
        if fd >= 0 {
            // SAFETY: openat returned a new descriptor that nothing else owns.
            return Ok(unsafe { OwnedFd::from_raw_fd(fd) });
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
}

/// Return the S_IFMT type of an entry without following a link. None if it is absent.
fn kind_at(dir: BorrowedFd, name: &CStr) -> Option<libc::mode_t> {
    let mut info = MaybeUninit::<libc::stat>::uninit();
    // SAFETY: `name` is NUL-terminated and `info` has room for one stat record.
    let status = unsafe {
        libc::fstatat(
            dir.as_raw_fd(),
            name.as_ptr(),
            info.as_mut_ptr(),
            libc::AT_SYMLINK_NOFOLLOW,
        )
    };
    // SAFETY: fstatat fills the record when it returns 0.
    (status == 0).then(|| unsafe { info.assume_init() }.st_mode & libc::S_IFMT)
}

/// Some file systems do not report entry types, so ask for the missing ones.
fn resolve_kind(dir: BorrowedFd, name: &CStr, kind: u8) -> libc::mode_t {
    match kind {
        libc::DT_DIR => libc::S_IFDIR,
        libc::DT_REG => libc::S_IFREG,
        libc::DT_UNKNOWN => kind_at(dir, name).unwrap_or(0),
        _ => 0,
    }
}

/// The names and DT_ types in a directory, without "." and "..".
struct Entries(NonNull<libc::DIR>);

impl Entries {
    fn open(dir: BorrowedFd) -> io::Result<Self> {
        // A duplicate would share its read position with `dir`. A new descriptor does not.
        let fd = open_at(Some(dir), c".", libc::O_DIRECTORY)?;
        // SAFETY: `fd` is an open directory.
        let stream = NonNull::new(unsafe { libc::fdopendir(fd.as_raw_fd()) })
            .ok_or_else(io::Error::last_os_error)?;
        // The stream owns the descriptor now, and closedir closes it.
        let _ = fd.into_raw_fd();
        Ok(Self(stream))
    }
}

impl Iterator for Entries {
    type Item = io::Result<(CString, u8)>;

    fn next(&mut self) -> Option<Self::Item> {
        loop {
            clear_errno();
            // SAFETY: the stream is open, and `&mut self` prevents concurrent reads.
            let entry = unsafe { libc::readdir(self.0.as_ptr()) };
            if entry.is_null() {
                let error = io::Error::last_os_error();
                return (error.raw_os_error() != Some(0)).then_some(Err(error));
            }
            // SAFETY: the entry is valid until the next readdir call. Its name is
            // NUL-terminated and can be shorter than the declared array, so no
            // reference to the whole record is made.
            let (name, kind) = unsafe {
                let name = CStr::from_ptr(ptr::addr_of!((*entry).d_name).cast());
                (name, (*entry).d_type)
            };
            if name != c"." && name != c".." {
                return Some(Ok((name.to_owned(), kind)));
            }
        }
    }
}

impl Drop for Entries {
    fn drop(&mut self) {
        // SAFETY: the stream is open and is not used again.
        unsafe { libc::closedir(self.0.as_ptr()) };
    }
}

/// readdir reports an error only through errno, so it must start at zero.
fn clear_errno() {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    // SAFETY: the pointer refers to this thread's errno.
    unsafe {
        *libc::__errno_location() = 0;
    }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    // SAFETY: the pointer refers to this thread's errno.
    unsafe {
        *libc::__error() = 0;
    }
}
