//! Matches mentions to repository files. A match must be unique to count.

use std::collections::{HashMap, HashSet};
use std::time::Instant;

use indexmap::IndexMap;

use super::mentions::{Mention, Place, is_host};
use super::{Evidence, Frames, MAX_FILES, base_name, is_test, stem, suffix};
use crate::files::{CODE, Root, fold};

const MAX_DEPTH: usize = 16;
const MAX_DISK_LOOKUPS: usize = 64;
const MAX_PAIR_FILES: usize = 3;
/// A trace this small keeps the order of the report.
const SMALL_TRACE: usize = 3;

/// Names shared by unrelated folders: the name alone never identifies a file.
const GENERIC: [&str; 11] = [
    "index", "main", "__init__", "__main__", "mod", "lib", "page", "layout", "route", "setup",
    "conftest",
];

/// Return the frames when the report names only an exact test and source.
pub(super) fn exact_pair(root: &Root, evidence: &[Evidence]) -> Option<Frames> {
    let mut frames = Frames::new();
    for &Evidence { asked, mention } in evidence {
        match mention.place {
            Place::Runtime => continue,
            Place::Inside | Place::Relative => {}
            Place::Url | Place::Absolute | Place::Foreign => return None,
        }
        if mention.named_package().is_some() || asked && mention.line == 0 {
            return None;
        }
        let at = match frames.get_index_of(&mention.path) {
            Some(at) => at,
            None => {
                let entry = frames.entry(root.canonical(&mention.path)?);
                let at = entry.index();
                entry.or_default();
                at
            }
        };
        if frames.len() > MAX_PAIR_FILES {
            return None;
        }
        add_line(&mut frames[at], mention.line);
    }
    let is_code = |key: &&String| CODE.iter().any(|(known, _)| *known == suffix(key));
    let (tests, sources): (Vec<_>, Vec<_>) =
        frames.keys().filter(is_code).partition(|key| is_test(key));
    let complete = !tests.is_empty()
        && !sources.is_empty()
        && frames.values().all(|lines| !lines.is_empty())
        && frames.keys().all(|key| root.load(key).is_some());
    complete.then_some(frames)
}

/// Record a usable line once. The report uses 0 when it gives none.
fn add_line(lines: &mut Vec<usize>, line: usize) {
    if line > 0 && !lines.contains(&line) {
        lines.push(line);
    }
}

/// Everything about a mention that decides which file it matches.
type Identity<'a> = (Place, &'a str, Option<&'a str>, bool);

pub(super) struct Resolver<'a> {
    root: &'a Root,
    /// The name of the repository's own folder.
    base: &'a str,
    known: HashSet<&'a str>,
    /// Folded path endings, for the files whose name occurs in the report.
    endings: HashMap<String, Vec<&'a str>>,
    /// Folders above the repository that an earlier match proved.
    checkouts: HashSet<&'a str>,
    /// Names that fit several files, in order of discovery.
    pub ambiguous: Vec<String>,
    cache: HashMap<Identity<'a>, Option<String>>,
    lookups: usize,
    deadline: Instant,
}

impl<'a> Resolver<'a> {
    pub fn new(
        root: &'a Root,
        paths: &'a [String],
        mentions: impl Iterator<Item = &'a Mention> + Clone,
        deadline: Instant,
    ) -> Self {
        let names: HashSet<String> = (mentions.clone())
            .filter(|mention| !mention.path.is_empty())
            .map(|mention| fold(base_name(&mention.path)))
            .collect();
        let mut endings: HashMap<String, Vec<&str>> = HashMap::new();
        for path in paths {
            if names.contains(&fold(base_name(path))) {
                let folded = fold(path);
                for start in piece_starts(&folded) {
                    endings
                        .entry(folded[start..].to_owned())
                        .or_default()
                        .push(path);
                }
            }
        }
        let mut resolver = Self {
            root,
            base: base_name(&root.name),
            known: paths.iter().map(String::as_str).collect(),
            endings,
            checkouts: HashSet::new(),
            ambiguous: Vec::new(),
            cache: HashMap::new(),
            lookups: MAX_DISK_LOOKUPS,
            deadline,
        };
        // A frame with folders can prove the checkout path that a root-level
        // frame needs, so a miss in this pass is not final.
        for mention in mentions {
            resolver.find(mention);
        }
        resolver.cache.retain(|_, hit| hit.is_some());
        resolver
    }

    /// Return the one file that a mention names.
    pub fn find(&mut self, mention: &'a Mention) -> Option<&str> {
        let identity = (
            mention.place,
            mention.path.as_str(),
            mention.package.as_deref(),
            mention.known_type,
        );
        if !self.cache.contains_key(&identity) {
            let hit = self.search(mention);
            self.cache.insert(identity, hit);
        }
        self.cache[&identity].as_deref()
    }

    /// Order the named files: question paths, then stack frames, then other
    /// locations, then bare names.
    pub fn frames(&mut self, evidence: &[Evidence<'a>]) -> Frames {
        struct Named {
            lines: Vec<usize>,
            tier: usize,
            last: usize,
        }
        let mut named: IndexMap<String, Named> = IndexMap::new();
        for (at, &Evidence { asked, mention }) in evidence.iter().enumerate() {
            let Some(key) = self.find(mention) else {
                continue;
            };
            let tier = match mention {
                _ if asked => 0,
                Mention { stack: true, .. } => 1,
                Mention { line: 1.., .. } => 2,
                _ => 3,
            };
            if !named.contains_key(key) {
                named.insert(
                    key.to_owned(),
                    Named {
                        lines: Vec::new(),
                        tier,
                        last: at,
                    },
                );
            }
            let entry = &mut named[key];
            add_line(&mut entry.lines, mention.line);
            if tier <= entry.tier {
                (entry.tier, entry.last) = (tier, at);
            }
        }

        let mut order = Vec::with_capacity(named.len());
        for tier in 0..4 {
            let mut keys: Vec<usize> = (0..named.len())
                .filter(|&at| named[at].tier == tier)
                .collect();
            if tier > 0 && keys.len() > SMALL_TRACE {
                // Keep adjacent frames of the final traceback together, even
                // when a summary repeats the name of the failing test.
                keys.sort_by_key(|&at| std::cmp::Reverse(named[at].last));
            }
            order.append(&mut keys);
        }
        let mut readable = Vec::new();
        for at in order.into_iter().take(4 * MAX_FILES) {
            if readable.len() >= MAX_FILES || Instant::now() >= self.deadline {
                break;
            }
            let (key, _) = named
                .get_index(at)
                .expect("the order holds valid positions");
            if self.root.load(key).is_some() {
                readable.push(at);
            }
        }
        if readable.len() <= SMALL_TRACE {
            // Invalid paths must not change the ordering of a small readable trace.
            readable.sort_by_key(|&at| (named[at].tier, at));
        }
        let mut take = |at| {
            let (key, entry) = named
                .get_index_mut(at)
                .expect("the order holds valid positions");
            (key.clone(), std::mem::take(&mut entry.lines))
        };
        readable.into_iter().map(&mut take).collect()
    }

    fn search(&mut self, mention: &'a Mention) -> Option<String> {
        let path = mention.path.as_str();
        match mention.place {
            Place::Foreign | Place::Runtime => return None,
            Place::Inside => return self.exact(path),
            Place::Relative if !mention.known_type => return self.exact(path),
            _ if !mention.known_type => return None,
            Place::Absolute => return self.absolute(path),
            Place::Relative | Place::Url => {}
        }
        if let Some(package) = &mention.package {
            return self.jvm(path, package);
        }
        if let Some(hit) = self.exact(path).or_else(|| self.unique(path)) {
            return Some(hit);
        }
        // Diffs add a/ or b/, aliases add @/ or ~/, monorepo logs add this folder's name.
        let (first, rest) = path.split_once('/')?;
        if !matches!(first, "a" | "b" | "@" | "~") && first != self.base {
            return None;
        }
        self.exact(rest).or_else(|| self.unique(rest))
    }

    fn ending(&self, key: &str) -> &[&'a str] {
        self.endings.get(&fold(key)).map_or(&[], Vec::as_slice)
    }

    fn exact(&mut self, key: &str) -> Option<String> {
        if self.known.contains(key) {
            return Some(key.to_owned());
        }
        let depth = key.matches('/').count();
        let mut same = self
            .ending(key)
            .iter()
            .filter(|path| path.matches('/').count() == depth);
        if let Some(path) = same.next() {
            return same.next().is_none().then(|| (*path).to_owned());
        }
        // The walk has limits, so a named file can exist without being listed.
        if self.lookups == 0 || Instant::now() >= self.deadline {
            return None;
        }
        self.lookups -= 1;
        self.root.canonical(key)
    }

    fn unique(&mut self, key: &str) -> Option<String> {
        if !key.contains('/') && is_generic(key) {
            return None;
        }
        let hits = self.ending(key);
        let same_case: Vec<&str> = (hits.iter().copied())
            .filter(|path| {
                path.strip_suffix(key)
                    .is_some_and(|above| above.is_empty() || above.ends_with('/'))
            })
            .collect();
        let hits = if same_case.is_empty() {
            hits.to_vec()
        } else {
            same_case
        };
        self.pick(&hits)
    }

    /// Accept a single file. Remember the name when several files fit.
    fn pick(&mut self, hits: &[&str]) -> Option<String> {
        match hits {
            [] => None,
            [only] => Some((*only).to_owned()),
            [first, ..] => {
                let name = stem(first);
                if !is_generic(first) && !self.ambiguous.iter().any(|known| known == name) {
                    self.ambiguous.push(name.to_owned());
                }
                None
            }
        }
    }

    fn jvm(&mut self, name: &str, package: &str) -> Option<String> {
        let java = name.to_lowercase().ends_with(".java");
        let expected = format!("/{package}/{name}");
        let last = base_name(package);
        let fits = |path: &&str| {
            let folders = path.rsplit_once('/').map_or("", |(folders, _)| folders);
            if package.is_empty() {
                true
            } else if java {
                format!("/{path}").ends_with(&expected)
            } else {
                // Kotlin and Scala may leave out the shared start of the package.
                let folder = base_name(folders);
                folder == last || matches!(folder, "kotlin" | "scala" | "groovy")
            }
        };
        let hits: Vec<&str> = self.ending(name).iter().copied().filter(fits).collect();
        self.pick(&hits)
    }

    /// Drop leading folders until the rest names a file in this repository.
    fn absolute(&mut self, path: &'a str) -> Option<String> {
        let folded = fold(path);
        // Folding keeps every slash, so both spellings have the same pieces.
        let starts: Vec<(usize, usize)> = piece_starts(path).zip(piece_starts(&folded)).collect();
        for &(start, folded_start) in &starts[starts.len().saturating_sub(MAX_DEPTH)..] {
            let rest = &path[start..];
            let above = path[..start].trim_end_matches('/');
            let folded_above = folded[..folded_start].trim_end_matches('/');
            let certain = is_checkout(folded_above)
                || start > 0 && base_name(above) == self.base
                || self.checkouts.contains(above);
            if !rest.contains('/') {
                return if certain { self.exact(rest) } else { None };
            }
            let listed = self.endings.contains_key(&folded[folded_start..]);
            if !listed && !certain {
                continue;
            }
            if let Some(hit) = self.exact(rest).or_else(|| self.unique(rest)) {
                let shallow = rest.matches('/').count() == 1;
                if is_generic(path) && shallow && !certain && !is_likely_checkout(folded_above) {
                    return None;
                }
                self.checkouts.insert(above);
                return Some(hit);
            }
            if listed {
                return None; // Several files fit equally well.
            }
        }
        None
    }
}

/// The offset of every piece of a path.
fn piece_starts(path: &str) -> impl Iterator<Item = usize> {
    std::iter::once(0).chain(path.match_indices('/').map(|(at, _)| at + 1))
}

fn is_generic(path: &str) -> bool {
    GENERIC.contains(&stem(path).to_lowercase().as_str())
}

/// Where containers and CI put a checkout. Only these can sit directly above a
/// root file. The path is folded and has no slash at either end.
pub(super) fn is_checkout(above: &str) -> bool {
    let pieces: Vec<&str> = above.split('/').collect();
    match pieces[..] {
        ["app" | "code" | "src" | "srv" | "build" | "repo" | "project" | "workspace" | "work"]
        | ["srv" | "opt", "app"]
        | ["var", "task" | "www"]
        | ["var", "www", "html"]
        | ["usr", "src"]
        | ["usr", "src" | "local", "app"]
        | ["github", "workspace"]
        | ["workspaces", _]
        | ["builds", _, _] => true,
        ["__w", outer, inner] | ["home", "runner", "work", outer, inner] => outer == inner,
        _ => false,
    }
}

/// Where people usually keep a checkout. This supports a match but never makes one.
pub(super) fn is_likely_checkout(above: &str) -> bool {
    let pieces: Vec<&str> = above.split('/').collect();
    match pieces[..] {
        ["srv" | "opt" | "tmp", _] | ["private", "tmp", _] | ["home" | "users", _, _] => true,
        [host, _, _] => is_host(host),
        _ => false,
    }
}
