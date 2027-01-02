// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// Video render leftovers: the thousands of numbered pictures a video was put together from, found in any project folder.
// A run of pictures counts only when all of this is true: 100 or more in one unbroken count, all the same size, no camera
// data, and a video made after the last of them beside it or up to two folders above. Other runs are held back: listed, but
// only a tick of your own takes them.

use crate::engine::{self, custom, keep};
use rayon::prelude::*;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

pub const LEAST: usize = 100;
const SMALL: u64 = 20 << 20;
const PICS: &[&str] = &["png", "jpg", "jpeg", "bmp"];
const MOVIES: &[&str] = &["mp4", "mov", "webm", "mkv", "avi", "m4v", "gif"];
// never looked into: programs' own folders and downloaded code
const NEVER: &[&str] = &["node_modules", "site-packages", "dist-packages", "venv", "__pycache__", "steamapps", "snap", "lost+found"];
const MARKS: &[&str] = &["package.json", "CLAUDE.md", "AGENTS.md", "README.md", "pyproject.toml", "requirements.txt", "Cargo.toml", "remotion.config.ts"];
// pictures a project itself is made of sit in folders with these names: websites, apps and AI training read from them
const USED: &[&str] = &["public", "static", "assets", "asset", "src", "source", "sources", "www", "resources", "res", "data", "dataset", "datasets", "train", "training",
    "input", "inputs", "raw", "footage", "plates", "originals", "scans"];
const TRIAL: &[&str] = &["preview", "test", "draft", "wip", "sample", "playblast"];

#[derive(Clone, Debug)]
pub struct Run {
    pub dir: PathBuf,
    pub stem: String,
    pub ext: String,
    pub video: Option<PathBuf>,
    pub project_dir: PathBuf,
    pub why: Option<String>,   // None when it may go, or the reason it stays
    pub firm: bool,            // protected, or still being made: it can't be ticked at all. Any other reason can, one by one
    pub count: u64,
    pub bytes: u64,
    pub newest: SystemTime,
    pub dev: u64,
}

impl Run {
    // what a tick is set on
    pub fn key(&self) -> PathBuf { self.dir.join(format!("{}#{}", self.stem, self.ext)) }
    pub fn project(&self) -> String { self.project_dir.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_else(|| self.project_dir.display().to_string()) }
    pub fn inside(&self) -> String {
        match self.dir.strip_prefix(&self.project_dir) {
            Ok(r) if !r.as_os_str().is_empty() => r.display().to_string(),
            _ => self.dir.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default(),
        }
    }
    pub fn owns(&self, p: &Path) -> bool {
        if p.parent() != Some(self.dir.as_path()) { return false; }
        let name = match p.file_name() { Some(n) => n.to_string_lossy().to_string(), None => return false };
        pic(&name).map(|(stem, _, ext)| stem.eq_ignore_ascii_case(&self.stem) && ext.eq_ignore_ascii_case(&self.ext)).unwrap_or(false)
    }
}

// "frame_0042.png" -> ("frame_", 42, "png")
fn pic(name: &str) -> Option<(&str, i64, &str)> {
    let (base, ext) = name.rsplit_once('.')?;
    if !PICS.contains(&ext.to_lowercase().as_str()) { return None; }
    let digits = base.bytes().rev().take_while(|b| b.is_ascii_digit()).count().min(9);
    if digits == 0 { return None; }
    let (stem, n) = base.split_at(base.len() - digits);
    Some((stem, n.parse().ok()?, ext))
}

// names cameras and phones give, and screenshots: photos, never a video's frames
fn camera(stem: &str) -> bool {
    let s = stem.to_lowercase();
    ["img", "dsc", "_dsc", "pxl", "gopr", "g0", "gh", "mvi", "dji", "wp_", "screenshot", "scan", "photo"].iter().any(|k| s.starts_with(k))
        || s.starts_with('p') && s[1..].starts_with(|c: char| c.is_ascii_digit())
}

struct Shot { path: PathBuf, name: String, len: u64, size: u64, write: SystemTime, age: SystemTime, dev: u64 }

// One folder: its files, and the sub-folders a search goes into. Links are left alone.
fn list(dir: &Path) -> Option<(Vec<Shot>, Vec<PathBuf>)> {
    let (mut files, mut subs) = (Vec::new(), Vec::new());
    for e in fs::read_dir(dir).ok()?.flatten() {
        let path = e.path();
        let m = match fs::symlink_metadata(&path) { Ok(m) => m, Err(_) => continue };
        let name = e.file_name().to_string_lossy().to_string();
        if m.is_dir() { if !name.starts_with('.') && !NEVER.contains(&name.as_str()) { subs.push(path); } }
        else if m.is_file() {
            files.push(Shot { path, name, len: m.len(), size: engine::size_of(&m), write: m.modified().unwrap_or(SystemTime::UNIX_EPOCH), age: engine::age_time(&m), dev: m.dev() });
        }
    }
    Some((files, subs))
}

static EARLY: AtomicBool = AtomicBool::new(false);
static STALE: AtomicBool = AtomicBool::new(false);
static DIRS: Mutex<Vec<PathBuf>> = Mutex::new(Vec::new());   // apart from FOUND, which is held during a whole search
static FOUND: Mutex<Option<(Instant, Vec<Run>)>> = Mutex::new(None);

pub fn early() -> bool { EARLY.load(Ordering::Relaxed) }   // the search ran out of time, so there may be more
pub fn dirs() -> Vec<PathBuf> { DIRS.lock().unwrap_or_else(|e| e.into_inner()).clone() }   // the folders they were last found in
pub fn forget() { STALE.store(true, Ordering::Relaxed); }   // after a clean, or when you measure again

// The whole search takes a while, so ticks reuse it; each run is looked at again before anything is deleted.
pub fn find(cancel: Option<Arc<AtomicBool>>) -> Vec<Run> {
    let mut held = FOUND.lock().unwrap_or_else(|e| e.into_inner());
    let stale = STALE.swap(false, Ordering::Relaxed);
    if let Some((at, runs)) = held.as_ref() { if !stale && at.elapsed() < Duration::from_secs(30 * 60) { return runs.clone(); } }
    *held = None;
    EARLY.store(false, Ordering::Relaxed);
    let stop = || cancel.as_ref().map(|c| c.load(Ordering::Relaxed)).unwrap_or(false);
    let clock = Instant::now();
    let mine = own_places();
    let all: Mutex<Vec<Run>> = Mutex::new(Vec::new());
    places().par_iter().for_each(|top| {
        let dev = match fs::symlink_metadata(top) { Ok(m) => m.dev(), Err(_) => return };
        let mut stack = vec![top.clone()];
        while let Some(dir) = stack.pop() {
            if stop() { return; }
            if clock.elapsed() > Duration::from_secs(180) { EARLY.store(true, Ordering::Relaxed); return; }   // a very slow disk never holds up the rest
            let (files, subs) = match list(&dir) { Some(l) => l, None => continue };
            for s in subs { if fs::symlink_metadata(&s).map(|m| m.dev() == dev).unwrap_or(false) { stack.push(s); } }
            if files.len() >= LEAST {
                let got = runs(&dir, &files, &mine);
                if let Ok(mut a) = all.lock() { a.extend(got); }
            }
        }
    });
    let mut all = all.into_inner().unwrap_or_else(|e| e.into_inner());
    all.sort_by(|a, b| b.bytes.cmp(&a.bytes).then_with(|| a.key().cmp(&b.key())));
    if stop() { forget(); } else {
        *held = Some((Instant::now(), all.clone()));
        let mut d: Vec<PathBuf> = all.iter().map(|r| r.dir.clone()).collect();
        d.sort(); d.dedup();
        *DIRS.lock().unwrap_or_else(|e| e.into_inner()) = d;
    }
    all
}

// your home and the folders in it that hold many things: never a project themselves
fn own_places() -> Vec<PathBuf> { let mut v = engine::personal(); v.push(engine::home()); v }

// Your own folders in your home and on other built-in disks; hidden and programs' folders are left out.
fn places() -> Vec<PathBuf> {
    let mut l: Vec<PathBuf> = Vec::new();
    let mut kids = |p: &Path| {
        for d in engine::dirs(p) {
            let n = d.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
            if !n.starts_with('.') && !NEVER.contains(&n.as_str()) { l.push(d); }
        }
    };
    kids(&engine::home());
    for p in crate::storage::places() { if p.path.starts_with("/mnt") { kids(&p.path); } }
    for p in engine::personal() {
        if fs::symlink_metadata(&p).map(|m| m.is_dir()).unwrap_or(false) && !p.strip_prefix(engine::home()).map(|r| r.to_string_lossy().starts_with('.')).unwrap_or(false) { l.push(p); }
    }
    l.sort(); l.dedup();
    let all = l.clone();
    l.retain(|p| !all.iter().any(|q| q != p && p.starts_with(q)) && !crate::disks::on_network(p));   // none twice
    l
}

// Looked at afresh, for the moment before deleting.
pub fn again(r: &Run) -> Option<Run> {
    let (files, _) = list(&r.dir)?;
    let k = r.key();
    runs(&r.dir, &files, &own_places()).into_iter().find(|q| q.key() == k)
}

fn runs(dir: &Path, files: &[Shot], mine: &[PathBuf]) -> Vec<Run> {
    let mut groups: HashMap<String, Vec<(i64, &Shot)>> = HashMap::new();
    for f in files { if let Some((stem, n, ext)) = pic(&f.name) { groups.entry(format!("{}|{}", stem, ext).to_lowercase()).or_default().push((n, f)); } }
    let mut out = Vec::new();
    for (_, mut g) in groups {
        if g.len() < LEAST { continue; }
        g.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.name.cmp(&b.1.name)));
        let (stem, ext) = match pic(&g[0].1.name) { Some((s, _, x)) => (s.to_string(), x.to_string()), None => continue };
        if camera(&stem) { continue; }
        let bytes: u64 = g.iter().map(|x| x.1.size).sum();
        if bytes < SMALL { continue; }
        let different = g.iter().map(|x| x.0).collect::<HashSet<_>>().len() as f64;
        if different < 0.95 * (g[g.len() - 1].0 - g[0].0 + 1) as f64 { continue; }   // gaps: picked stills or a photo folder, not a video's frames
        let size = shape(&g[0].1.path);
        if size.is_none() || (1..8).any(|i| shape(&g[i * (g.len() - 1) / 7].1.path) != size) { continue; }
        let newest = g.iter().map(|x| x.1.write).max().unwrap_or(SystemTime::UNIX_EPOCH);
        let last = g.iter().map(|x| x.1.age).max().unwrap_or(SystemTime::UNIX_EPOCH);
        let mut r = Run { dir: dir.to_path_buf(), stem, ext, video: None, project_dir: project_of(dir, mine), why: None, firm: false, count: g.len() as u64, bytes, newest, dev: g[0].1.dev };
        r.video = video_after(&r, mine);
        r.why = if keep::is_kept(dir, &keep::all()) || custom::is_skipped(dir, &custom::skip()) { Some("You protect this folder".into()) }
            else if last > SystemTime::now() - Duration::from_secs(3600) { Some("Changed in the last hour".into()) } else { None };
        r.firm = r.why.is_some();
        if !r.firm {
            r.why = if saved(&r, &g[0].1.name) { Some("Part of the project: saved in its git history".into()) }
                else if let Some(u) = used_in(&r) { Some(format!("May be part of the project: it's in \u{201C}{}\u{201D}", u)) }
                else if r.video.is_none() { Some("No finished video after these yet".into()) } else { None };
        }
        out.push(r);
    }
    out
}

fn used_in(r: &Run) -> Option<String> {
    r.dir.strip_prefix(&r.project_dir).ok()?.iter().map(|c| c.to_string_lossy().to_string()).find(|c| USED.contains(&c.to_lowercase().as_str()))
}

// Saved in the project's git history? Git lists every saved file in .git/index. Can't tell: then it isn't offered.
fn saved(r: &Run, first: &str) -> bool {
    let mut git = r.project_dir.join(".git");
    let m = match fs::symlink_metadata(&git) { Ok(m) => m, Err(e) => return e.kind() != std::io::ErrorKind::NotFound };
    if m.is_file() {
        let t = match fs::read_to_string(&git) { Ok(t) => t, Err(_) => return true };
        git = r.project_dir.join(t.trim().trim_start_matches("gitdir:").trim());
    }
    let b = match fs::read(git.join("index")) { Ok(b) => b, Err(e) => return e.kind() != std::io::ErrorKind::NotFound };
    if b.len() > 8 && b[7] == 4 { return true; }   // that version shortens the names
    let rel = match r.dir.strip_prefix(&r.project_dir) { Ok(d) => d.join(first), Err(_) => return true };
    let rel = rel.to_string_lossy().to_string();
    let want = rel.as_bytes();
    b.windows(want.len()).any(|w| w.eq_ignore_ascii_case(want))
}

// every word with a number after it: "shot_01 take2" -> ("shot", "1"), ("take", "2")
fn numbered(s: &str) -> Vec<(String, String)> {
    let c: Vec<char> = s.to_lowercase().chars().collect();
    let mut v = Vec::new();
    let mut i = 0;
    while i < c.len() {
        if !c[i].is_ascii_lowercase() { i += 1; continue; }
        let a = i;
        while i < c.len() && c[i].is_ascii_lowercase() { i += 1; }
        let mut k = i;
        if k < c.len() && " _.-".contains(c[k]) { k += 1; }
        let d = k;
        while k < c.len() && c[k].is_ascii_digit() { k += 1; }
        if k > d { v.push((c[a..i].iter().collect(), c[d..k].iter().collect::<String>().trim_start_matches('0').to_string())); i = k; }
    }
    v
}

fn low_name(p: &Path) -> String { p.file_name().map(|n| n.to_string_lossy().to_lowercase()).unwrap_or_default() }

// A video named after something else doesn't show these were used: shot02.mp4 beside the folder shot01, or ceremony.mp4
// when there is a folder "ceremony" next to this one. Every folder between the video and the frames counts
// (shot01/beauty), and a trial render shows nothing either.
fn for_another(r: &Run, video: &str, at: &Path) -> bool {
    let video = video.to_lowercase();
    if video.split(|c: char| !c.is_ascii_lowercase()).any(|w| TRIAL.contains(&w)) { return true; }
    let mut way = vec![r.dir.clone()];
    let mut d = r.dir.parent();
    while let Some(p) = d { if p == at || !p.starts_with(at) { break; } way.push(p.to_path_buf()); d = p.parent(); }
    let has = numbered(&video);
    for name in way.iter().map(|p| low_name(p)).chain(std::iter::once(r.stem.clone())) {
        for (word, n) in numbered(&name) {
            let same: Vec<&String> = has.iter().filter(|h| h.0 == word).map(|h| &h.1).collect();
            if !same.is_empty() && !same.contains(&&n) { return true; }
        }
    }
    if way.iter().any(|p| { let n = low_name(p); !n.is_empty() && video.contains(&n) }) { return false; }
    way.iter().any(|own| own.parent().map(|up| engine::dirs(up).iter().any(|d| { let n = low_name(d); d != own && n.chars().count() >= 4 && video.contains(&n) })).unwrap_or(false))
}

fn video_after(r: &Run, mine: &[PathBuf]) -> Option<PathBuf> {
    let mut dir = r.dir.as_path();
    for up in 0..3 {
        if up > 0 && (!dir.starts_with(&r.project_dir) || mine.iter().any(|p| p == dir)) { break; }   // not just any video on your Desktop
        if let Some((files, _)) = list(dir) {
            let best = files.into_iter().filter(|f| {
                MOVIES.contains(&engine::ext_of(&f.path).as_str()) && f.len > 100 * 1024 && f.write + Duration::from_secs(5) >= r.newest
                    && !for_another(r, &f.path.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default(), dir)
            }).max_by_key(|f| f.len);
            if let Some(v) = best { return Some(v.path); }
        }
        dir = match dir.parent() { Some(p) if p.parent().is_some() => p, _ => break };
    }
    None
}

// The project a folder belongs to: the nearest one above with git or a project file in it, or else two folders up.
fn project_of(dir: &Path, mine: &[PathBuf]) -> PathBuf {
    let many = |p: &Path| p.parent().is_none() || mine.iter().any(|m| m == p);
    let mut marked: Option<PathBuf> = None;
    for at in dir.ancestors().take(8) {
        if many(at) { break; }
        if fs::symlink_metadata(at.join(".git")).is_ok() { return at.to_path_buf(); }
        if marked.is_none() && MARKS.iter().any(|m| at.join(m).is_file()) { marked = Some(at.to_path_buf()); }
    }
    if let Some(m) = marked { return m; }
    let one = dir.parent().filter(|p| !many(p));
    let two = one.and_then(|p| p.parent()).filter(|p| !many(p));
    two.or(one).unwrap_or(dir).to_path_buf()
}

// A picture's width and height from its first bytes; None when it isn't one, or when a camera took it.
fn shape(path: &Path) -> Option<Vec<u8>> {
    let mut b = Vec::new();
    fs::File::open(path).ok()?.take(65536).read_to_end(&mut b).ok()?;
    let n = b.len();
    if n > 24 && b.starts_with(&[0x89, b'P', b'N', b'G']) { return Some(b[16..24].to_vec()); }
    if n > 26 && b.starts_with(b"BM") { return Some(b[18..26].to_vec()); }
    if n < 4 || b[0] != 0xFF || b[1] != 0xD8 { return None; }
    let mut i = 2;
    while i + 9 < n && b[i] == 0xFF {
        if b[i + 1] == 0xE1 && &b[i + 4..i + 8] == b"Exif" { return None; }
        if (0xC0..=0xC3).contains(&b[i + 1]) { return Some(b[i + 5..i + 9].to_vec()); }
        i += 2 + ((b[i + 2] as usize) << 8 | b[i + 3] as usize);
    }
    None
}
