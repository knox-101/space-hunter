// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// Space Hunter (Linux) - the engine: the cleanup list, measuring, cleaning, ages, protected folders, the Trash,
// and the password helper for system folders. No interface code here.

use gtk::gio;
use gtk::gio::prelude::FileExt;
use gtk::glib;
use serde::Deserialize;
use std::collections::{HashMap, HashSet};
use std::ffi::CString;
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path, PathBuf};
use std::process::Command;
use std::time::{Duration, SystemTime};

const CLEANERS: &str = include_str!("../cleaners.json");

pub const HOUR: u32 = 60;
pub const DAY: u32 = 1440;

// System folders the password helper may clean. Running as root, it cleans nothing outside this list, whatever
// cleaners.json says.
pub const ADMIN_ROOTS: &[&str] = &[
    "/var/cache/apt/archives",
    "/var/cache/dnf",
    "/var/cache/libdnf5",
    "/var/cache/zypp/packages",
    "/var/cache/pacman/pkg",
    "/var/lib/systemd/coredump",
    "/var/crash",
    "/var/log/journal",
];

#[derive(Clone, Copy, PartialEq, Eq, Debug, PartialOrd, Ord, Hash, Default)]
pub enum Level { #[default] Safe, Review, Caution }

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum Kind { #[default] Contents, Subfolders, Trash, Journal, Frames }

#[derive(Deserialize)]
struct CleanersFile { items: Vec<ItemDef> }

#[derive(Deserialize, Clone, Default)]
#[serde(rename_all = "camelCase")]
struct ItemDef {
    id: String,
    name: String,
    level: String,
    #[serde(default)] kind: Option<String>,
    #[serde(default)] age: Option<String>,
    #[serde(default)] admin: bool,
    #[serde(default)] paths: Vec<String>,
    #[serde(default)] exclude: Vec<String>,
    #[serde(default)] extensions: Option<Vec<String>>,
    #[serde(default)] top_level_only: bool,
    #[serde(default)] short: String,
    #[serde(default)] what: String,
    #[serde(default)] deletes: String,
    #[serde(default)] safe: String,
    #[serde(default)] after: String,
    #[serde(default)] plain: Option<String>,             // what it is, in one everyday sentence
    #[serde(default)] keep: Option<String>,              // does it come back, and when to keep it
    #[serde(default)] titles: Vec<String>,               // "pattern|title": plain names for files whose own names say nothing
    #[serde(default)] names: HashMap<String, String>,    // "file name": "title|what it is"
    #[serde(default)] view: Option<String>,              // "chats": AI chats, shown by name; "sessions": one folder for each chat
    #[serde(default)] elsewhere: Option<String>,         // an item whose folders inside this one are left to it
    #[serde(default)] keep_like: Option<String>,         // files that stay, by a named rule: "checkpoints", "git-checkouts"
    #[serde(default)] linked: bool,                      // its files are often shared with your projects (hard links)
    #[serde(default)] used: Option<String>,              // "file|words": the file's date says when the app last ran
    #[serde(default)] comes_back: bool,                  // a tool's own files: they come back by themselves
    #[serde(default)] keep_inside: Vec<String>,          // names inside its folders that hold work and stay
    #[serde(default)] leftovers: Vec<String>,           // Temp: the only things cleaned there: "*.tmp" a loose file, "npm-#-*/" a folder
}

// Bytes disk by disk: the device they're on, with a path there (to tell which disk it is when the device number alone
// doesn't, as with btrfs subvolumes).
pub type On = HashMap<u64, (PathBuf, u64)>;

#[derive(Clone, Debug, Default)]
pub struct Cat {
    pub id: String,
    pub name: String,
    pub level: Level,
    pub kind: Kind,
    pub admin: bool,                         // a system folder: cleaned by the password helper
    pub roots: Vec<PathBuf>,
    pub exclude: HashSet<String>,
    pub extensions: Option<HashSet<String>>, // only files with these extensions (Downloads, apt)
    pub top_level_only: bool,                // only files directly in the folder
    pub is_custom: bool,                     // a folder added from the Space map
    pub default_age: u32,
    pub age_minutes: u32,                    // only files untouched for this long (0 = everything)
    pub last_age: u32,                       // the age to go back to when switching from "Everything"
    pub checked: bool,
    pub files: u64,
    pub bytes: u64,
    pub scanned: bool,
    pub blocked: bool,                       // couldn't be measured without the password
    pub short: String,
    pub what: String,
    pub deletes: String,
    pub safe_text: String,
    pub after: String,
    // Files and folders picked by hand inside an unticked item: cleaned exactly as picked (whatever their age), in the
    // next clean only. Never saved, so nothing new is ever cleaned by surprise later.
    pub picks: HashSet<PathBuf>,
    pub pick_files: u64,
    pub pick_bytes: Option<u64>,             // None: not measured yet
    pub on: On,                              // bytes and pick_bytes, disk by disk
    pub pick_on: On,
    pub plain: Option<String>,
    pub keep_if: Option<String>,
    pub titles: Vec<(String, String)>,
    pub names: HashMap<String, String>,
    pub by_chat: bool,                       // AI chats: shown by name, sorted by what you'd lose; picks follow the age too
    pub used: Option<String>,
    pub yours: u64,                          // what stays in its folders: maybe your work, or kept by you
    pub kept: u64,
    pub own_files_stay: bool,                // Temp: only its leftovers are cleaned
    pub leftovers: Vec<String>,
    // Tools' files come back by themselves and may be deleted for good. Everything else could be someone's only copy: never
    // ticked for you or remembered, and it goes to the Trash unless you say otherwise. Work until cleaners.json says so.
    pub comes_back: bool,
    pub keep_inside: Vec<String>,            // names inside a tool's folders that hold work: "LocalHistory", "mcp-*"
    pub kept_then: Vec<String>,              // what was kept when you confirmed: it stays kept for that whole clean
    pub held: u64,                           // newer than the age, or not surely finished with: goes only if you tick it inside
    pub sessions: bool,                      // one folder for each chat: recent ones are listed apart, one in use always stays
    pub runs: Vec<crate::frames::Run>,       // video render leftovers, as last found
    pub elsewhere: Vec<String>,              // folders in here that are another item's
    pub added_files: HashSet<PathBuf>,       // in a folder you added: single files you added too, each with its own tick
    pub within: Vec<PathBuf>,                // in a folder you added: the parts that already have a row of their own
    pub linked: bool,
    pub keep_like: Option<String>,
}

// Your own kinds of files: lying loose in a temp folder, they are never cleaned with it.
const OWN: &[&str] = &["pdf", "txt", "doc", "docx", "docm", "xls", "xlsx", "xlsm", "xlsb", "ppt", "pptx", "pptm", "ppsx", "msg", "eml", "odt", "ods", "odp",
    "rtf", "csv", "md", "html", "htm", "epub", "pages", "numbers", "key", "xps", "jpg", "jpeg", "png", "gif", "webp", "tif", "tiff", "bmp", "svg", "heic",
    "raw", "cr2", "cr3", "nef", "arw", "dng", "psd", "ai", "indd", "jfif", "avif", "xcf", "kra", "mp4", "mov", "mkv", "avi", "m4v", "webm", "wmv", "mpg", "mpeg",
    "3gp", "flv", "mts", "mp3", "wav", "flac", "m4a", "aac", "ogg", "opus", "wma", "stl", "3mf", "step", "stp", "blend", "fcstd", "sldprt", "sldasm", "slddrw",
    "dwg", "dxf", "f3d"];

pub fn ext_of(p: &Path) -> String { p.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default() }

// "*" is anything, "#" a number, "?" one letter or digit; capitals don't matter
pub fn like(pattern: &str, name: &str) -> bool {
    fn go(p: &[char], n: &[char]) -> bool {
        match p.first() {
            None => n.is_empty(),
            Some('*') => (0..=n.len()).any(|i| go(&p[1..], &n[i..])),
            Some('#') => {
                let digits = n.iter().take_while(|c| c.is_ascii_digit()).count();
                (1..=digits).any(|i| go(&p[1..], &n[i..]))
            }
            Some('?') => n.first().map(|c| c.is_ascii_alphanumeric() || *c == '_').unwrap_or(false) && go(&p[1..], &n[1..]),
            Some(c) => n.first() == Some(c) && go(&p[1..], &n[1..]),
        }
    }
    let p: Vec<char> = pattern.to_lowercase().chars().collect();
    let n: Vec<char> = name.to_lowercase().chars().collect();
    go(&p, &n)
}

// Work that looks like a download: models you may have trained, and code downloads you may have edited.
fn kept_like(rule: &str, p: &Path) -> bool {
    let s = p.to_string_lossy();
    match rule {
        "git-checkouts" => s.contains("/git/checkouts/"),
        "checkpoints" => {
            if !s.contains("/checkpoints/") { return false; }
            // a download's name ends with its fingerprint: resnet50-0676ba61.pth
            let downloaded = ["pth", "pt", "th", "zip"].contains(&ext_of(p).as_str())
                && p.file_stem().map(|n| n.to_string_lossy().to_lowercase()).and_then(|n| n.rsplit_once('-').map(|x| x.1.to_string())).map(|h| h.len() >= 8 && h.bytes().all(|b| b.is_ascii_hexdigit())).unwrap_or(false);
            !downloaded
        }
        _ => true,
    }
}

// left out of a clean: by its name, or this very folder
pub fn left(exclude: &HashSet<String>, path: &Path, name: &str) -> bool { exclude.contains(name) || exclude.contains(&*path.to_string_lossy()) }

// the first sentence of a note, for the short summary
pub fn first(t: &str) -> String {
    match t.find(". ") { Some(i) if i > 0 && i < 160 => t[..=i].to_string(), _ => t.to_string() }
}

impl Cat {
    pub fn is_safe(&self) -> bool { self.level == Level::Safe }
    pub fn partial(&self) -> bool { !self.checked && !self.picks.is_empty() }
    pub fn included(&self) -> bool { self.checked || self.partial() }
    // Ticked, and so are some of your own files that would stay: those go as an entry of their own, to the Trash.
    pub fn plus(&self) -> bool { self.checked && !self.picks.is_empty() }
    pub fn picks_go(&self) -> bool { !self.picks.is_empty() && self.pick_bytes.unwrap_or(0) > 0 }
    fn picked_now(&self) -> u64 { if self.picks_go() { self.pick_bytes.unwrap_or(0) } else { 0 } }
    pub fn clean_bytes(&self) -> u64 { (if self.checked { self.bytes } else { 0 }) + self.picked_now() }
    // each disk's share of that; None when nothing in it is ticked
    pub fn clean_on(&self) -> Option<Vec<&On>> {
        let mut v = Vec::new();
        if self.checked { v.push(&self.on); }
        if self.picks_go() || self.partial() && self.pick_bytes.is_some() { v.push(&self.pick_on); }
        if v.is_empty() { None } else { Some(v) }
    }
    pub fn stay(&self) -> u64 { self.yours.saturating_sub(if self.plus() { self.picked_now() } else { 0 }) + self.kept }
    pub fn stay_line(&self) -> String {
        if self.stay() < 1 << 20 { String::new() } else if self.yours == 0 { format!("{} unticked by you", fmt(self.kept)) } else { format!("{} stays", fmt(self.stay())) }
    }
    pub fn work(&self) -> bool { !self.comes_back || !self.picks.is_empty() && (self.own_files_stay || self.picks.iter().any(|p| self.stays(p, true))) }
    pub fn remembered(&self) -> bool { self.comes_back && self.level != Level::Caution && self.kind != Kind::Trash }
    // the Clean window's choice, for this item: with work in the clean the choice is about the work only
    pub fn goes_to_trash(&self, choice: bool, any_work: bool) -> bool { choice && self.kind != Kind::Trash && (!any_work || self.work()) }
    // Something in this tool's folder that could be work (your documents, an AI tool's working folder): it is left where it is.
    pub fn stays(&self, p: &Path, dir: bool) -> bool {
        if self.is_custom && self.added_files.contains(p) { return true; }
        if self.keep_like.as_deref().map(|k| kept_like(k, p)).unwrap_or(false) { return true; }
        if !self.own_files_stay && self.keep_inside.is_empty() { return false; }
        let rel = match self.roots.iter().filter_map(|r| p.strip_prefix(r).ok()).next() { Some(r) => r, None => return false };
        let parts: Vec<String> = rel.components().map(|c| c.as_os_str().to_string_lossy().to_string()).collect();
        let top = match parts.first() { Some(t) => t, None => return false };
        for k in &self.keep_inside {
            match k.strip_suffix('*') {
                Some(head) => if parts.iter().any(|x| x.starts_with(head)) { return true; },
                None => if parts.iter().any(|x| x == k) { return true; },
            }
        }
        if !self.own_files_stay { return false; }
        // Temp: what the app knows as a leftover goes. Anything else may be yours, so it stays whole until you pick it by hand.
        let folder = dir || parts.len() > 1;
        !self.leftovers.iter().any(|k| match k.strip_suffix('/') { Some(f) => folder && like(f, top), None => !folder && like(k, top) })
    }
    // Picked by hand: what must stay in a tool's folder goes only when you picked that very thing, not the folder around it.
    pub fn may_pick(&self, p: &Path) -> bool {
        self.own_files_stay || !self.stays(p, true) || self.picks.iter().any(|q| p.starts_with(q) && self.stays(q, true))
    }
    // its folders that may be cleaned, listed and picked from: real ones (never a link), never personal ones
    pub fn usable_roots(&self) -> Vec<PathBuf> {
        if self.refused().is_some() { return vec![]; }
        let downloads = self.extensions.is_some() && self.top_level_only;
        self.roots.iter().filter(|r| is_dir(r) && is_safe_root(r, self.admin, downloads) && (self.admin || really_fine(r, downloads, &[]))).cloned().collect()
    }
    // what it leaves alone: names, and whole folders that are another item's
    pub fn leave(&self) -> HashSet<String> {
        let mut s = self.exclude.clone();
        for p in &self.elsewhere { for r in expand(p) { for d in dirs(&r) { s.insert(d.to_string_lossy().to_string()); } } }
        for w in &self.within { s.insert(w.to_string_lossy().to_string()); }
        // render leftovers too: each run is listed, or held back, there
        if self.is_custom { for d in crate::frames::dirs() { if self.roots.iter().any(|r| d != *r && d.starts_with(r)) { s.insert(d.to_string_lossy().to_string()); } } }
        s
    }
    // Held back: recent work, or render frames with no finished video. Said on the row, and ticked only by you.
    pub fn held_back(&self) -> u64 {
        if self.level == Level::Caution && self.held >= 1 << 20 && (self.kind == Kind::Frames || self.age_choice() && self.age_minutes >= DAY) { self.held } else { 0 }
    }
    pub fn only_held(&self) -> bool { self.bytes == 0 && self.files == 0 && self.held_back() > 0 }
    // what's held and not ticked inside yet
    pub fn held_now(&self) -> u64 { self.held_back().saturating_sub(self.picked_now()) }
    pub fn held_line(&self) -> String {
        let (x, age) = (fmt(self.held_back()), fmt_age(self.age_minutes));
        let mut s = match (self.kind == Kind::Frames, self.only_held()) {
            (true, true) => "Held back. Open to see why, and to choose".to_string(),
            (true, false) => format!("{} more is held back, open to choose", x),
            (false, true) => format!("Used in the last {}, so it's held back. Open to choose", age),
            (false, false) => format!("{} newer is held back, open to choose", x),
        };
        if self.kept >= 1 << 20 { s.push_str(&format!("  \u{00B7}  {} unticked by you", fmt(self.kept))); }
        s
    }
    // the ticked part that waits in the Trash, disk by disk: work goes there unless you say otherwise
    pub fn bin_on(&self) -> Vec<&On> {
        let mut v = Vec::new();
        if self.admin || self.kind == Kind::Trash { return v; }
        if self.checked && !self.comes_back { v.push(&self.on); }
        if (self.picks_go() || self.partial()) && self.work() { v.push(&self.pick_on); }
        v
    }
    // for a clean: frozen with everything that's kept at this moment
    pub fn freeze(&mut self) { self.kept_then.extend(keep::all()); self.kept_then.extend(custom::skip()); }
    pub fn title_for(&self, name: &str) -> Option<String> {
        if OWN.contains(&ext_of(Path::new(name)).as_str()) { return None; }
        self.titles.iter().find(|(p, _)| like(p, name)).map(|(_, t)| t.clone())
    }
    fn last_ran(&self) -> Option<String> {
        let (file, words) = self.used.as_deref()?.split_once('|')?;
        let at = self.roots.iter().filter_map(|r| fs::metadata(r.join(file)).ok()?.modified().ok()).max()?;
        Some(format!("{} {}.", words, ago(at)))
    }
    // the two lines its open row shows: what it is, and what you'd lose
    pub fn plain_line(&self) -> String {
        if self.is_custom { return if self.default_age == 0 { "A file you added." } else if !self.within.is_empty() { "A folder you added. Part of it has a row of its own, so it isn't counted here." } else { "A folder you added." }.to_string(); }
        let what = self.plain.clone().unwrap_or_else(|| first(&self.what));
        let mut said = vec![what];
        said.extend(self.last_ran());
        let mine = self.stay() - self.kept;
        if mine >= 1 << 20 { said.push(format!("{} in here may be yours, so it stays until you tick it.", fmt(mine))); }
        if self.kept >= 1 << 20 { said.push(format!("{} you unticked stays.", fmt(self.kept))); }
        said.join(" ")
    }
    pub fn keep_line(&self) -> String {
        if self.refused().is_some() { return String::new(); }
        if self.is_custom { return "Only you know. Check before ticking.".into(); }
        self.keep_if.clone().unwrap_or_else(|| first(&self.after))
    }
    // Only items that fill up over time offer "older than"; caches and the like are cleaned all at once.
    pub fn age_choice(&self) -> bool { matches!(self.kind, Kind::Contents | Kind::Subfolders) && (self.default_age > 0 || self.is_custom) }
}

#[derive(Default)]
pub struct Counter {
    pub files: u64,
    pub bytes: u64,
    pub on: On,         // while measuring: how much of bytes is on each disk
    pub yours: u64,     // while measuring: what stays, maybe your work or kept by you
    pub kept: u64,
    pub held: u64,      // while measuring: too recent to go by itself
    pub runs: Vec<crate::frames::Run>,
    pub links: HashMap<(u64, u64), (u64, u64, u64, PathBuf)>,   // files with several names: how many, how many seen here, size, path
    pub skipped: u64,
    pub trashed: u64,   // bytes moved to the Trash (they come back only when the Trash is emptied)
    pub cancel: Option<std::sync::Arc<std::sync::atomic::AtomicBool>>,              // Stop
    pub on_item: Option<Box<dyn FnMut(&Path, u64, bool, bool) + Send>>,            // path, size, ok, to the Trash
}

impl Counter {
    pub fn put(&mut self, path: &Path, dev: u64, size: u64) {
        self.bytes += size;
        if let Some(e) = self.on.get_mut(&dev) { e.1 += size; return; }
        self.on.insert(dev, (fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf()), size));   // where it really is, past any link
    }
    // A file with other names elsewhere frees nothing until the last one goes: it counts only when all of them are in here.
    fn settle(&mut self) {
        for ((dev, _), (names, seen, size, path)) in std::mem::take(&mut self.links) { if seen >= names { self.put(&path, dev, size); } }
    }
    pub fn cancelled(&self) -> bool { self.cancel.as_ref().map(|c| c.load(std::sync::atomic::Ordering::Relaxed)).unwrap_or(false) }
}

pub fn is_root() -> bool { unsafe { libc::geteuid() == 0 } }
fn uid() -> u32 { unsafe { libc::geteuid() } }

pub fn home() -> PathBuf {
    std::env::var_os("HOME").map(PathBuf::from).filter(|p| p.is_absolute()).unwrap_or_else(|| PathBuf::from("/nonexistent"))
}

pub fn config_dir() -> PathBuf { glib::user_config_dir().join("space-hunter") }

// None: the list is there but can't be read
fn read_list(name: &str) -> Option<Vec<String>> {
    for i in 0..2 {
        match fs::read_to_string(config_dir().join(name)) {
            Ok(t) => return Some(t.lines().map(|l| l.trim().to_string()).filter(|l| l.starts_with('/')).collect()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Some(Vec::new()),
            Err(_) => if i == 0 { std::thread::sleep(Duration::from_millis(20)); },
        }
    }
    None
}

// Changes made while a list couldn't be read: they join it once it can be, and it's never written over meanwhile.
static HELD: std::sync::Mutex<Vec<(String, Vec<String>)>> = std::sync::Mutex::new(Vec::new());

fn lines(name: &str) -> Vec<String> {
    let mut held = HELD.lock().unwrap_or_else(|e| e.into_inner());
    let more: Vec<String> = held.iter().find(|h| h.0 == name).map(|h| h.1.clone()).unwrap_or_default();
    let mut got = match read_list(name) { Some(g) => g, None => return more };
    if more.is_empty() { return got; }
    for m in more { if !got.contains(&m) { got.push(m); } }
    put_list(name, &got, &mut held);
    got
}

fn write_lines(name: &str, list: &[String]) {
    let mut held = HELD.lock().unwrap_or_else(|e| e.into_inner());
    if read_list(name).is_some() { put_list(name, list, &mut held); return; }
    held.retain(|h| h.0 != name);
    held.push((name.to_string(), list.to_vec()));
}

fn put_list(name: &str, list: &[String], held: &mut Vec<(String, Vec<String>)>) {
    let _ = fs::create_dir_all(config_dir());
    let ok = fs::write(config_dir().join(name), list.join("\n")).is_ok();
    held.retain(|h| h.0 != name);
    if !ok { held.push((name.to_string(), list.to_vec())); }
}

// Protected folders: never measured or cleaned, whatever is ticked.
pub mod keep {
    use super::*;
    pub fn all() -> Vec<String> { lines("keep.txt") }
    // One of your lists of what must stay is there but can't be read: then nothing is cleaned.
    pub fn unread() -> bool { read_list("keep.txt").is_none() || read_list("your-folders-skip.txt").is_none() }
    pub const UNREAD: &str = "Your protected folders list can't be read right now, so nothing will be cleaned. Close other apps and open Space Hunter again.";
    pub fn add(p: &str) { let mut a = all(); if !a.iter().any(|x| x == p) { a.push(p.to_string()); } write_lines("keep.txt", &a); }
    pub fn remove(p: &str) { let a: Vec<String> = all().into_iter().filter(|x| x != p).collect(); write_lines("keep.txt", &a); }
    pub fn is_kept(path: &Path, list: &[String]) -> bool { list.iter().any(|k| path.starts_with(k)) || is_builtin(path) }
    // Space Hunter itself: its settings, its history, and the program (or AppImage). Always protected, can't be removed.
    pub fn builtin() -> Vec<String> {
        static B: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();
        B.get_or_init(builtin_now).clone()
    }
    fn builtin_now() -> Vec<String> {
        let mut v = vec![config_dir().to_string_lossy().to_string(), glib::user_data_dir().join("space-hunter").to_string_lossy().to_string(),
                         glib::user_cache_dir().join("space-hunter").to_string_lossy().to_string()];
        if let Some(a) = crate::updater::appimage() { v.push(a.to_string_lossy().to_string()); }
        if let Ok(e) = std::env::current_exe() { v.push(e.to_string_lossy().to_string()); }
        v
    }
    pub fn is_builtin(path: &Path) -> bool {
        static B: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();
        B.get_or_init(builtin_now).iter().any(|k| path.starts_with(k))
    }
}

// Folders added to the cleanup list from the Space map.
pub mod custom {
    use super::*;
    pub fn all() -> Vec<String> { lines("your-folders.txt") }
    pub fn add(p: &str) { let mut a = all(); if !a.iter().any(|x| x == p) { a.push(p.to_string()); } write_lines("your-folders.txt", &a); }
    pub fn remove(p: &str) { let a: Vec<String> = all().into_iter().filter(|x| x != p).collect(); write_lines("your-folders.txt", &a); }
    // inside a folder you added: the files and sub-folders you unticked, which that item never cleans
    pub fn skip() -> Vec<String> { lines("your-folders-skip.txt") }
    pub fn is_skipped(p: &Path, list: &[String]) -> bool { list.iter().any(|k| p.starts_with(k)) }
    // ticked again: these, and any folder around them you had unticked
    pub fn release(paths: &[PathBuf]) {
        let a: Vec<String> = skip().into_iter().filter(|k| !paths.iter().any(|p| p.starts_with(k))).collect();
        write_lines("your-folders-skip.txt", &a);
    }
    pub fn set_skipped(p: &str, on: bool) {
        let mut a: Vec<String> = skip().into_iter().filter(|x| x != p).collect();
        if on { a.push(p.to_string()); }
        write_lines("your-folders-skip.txt", &a);
    }
}

// AI tools' folders people have moved, by the setting each tool reads. A folder counts only when what's inside is plainly
// that tool's, so a wrong setting can never point a clean at your own projects.
pub mod moved {
    use super::*;
    // which tool, the setting it reads, its usual place, the folder that proves it's the tool's
    static TOOLS: [(&str, &str, &str, &str); 3] = [("CLAUDE", "CLAUDE_CONFIG_DIR", ".claude", "projects"), ("CODEX", "CODEX_HOME", ".codex", "sessions"),
                                                  ("HF", "HF_HOME", ".cache/huggingface", "hub")];
    // the only parts of a moved folder an item may clean
    static PARTS: [(&str, &str); 4] = [("CLAUDE", "projects"), ("CLAUDE", "file-history"), ("CODEX", "sessions"), ("HF", "hub")];

    fn fits(what: &str, name: &str) -> bool {
        match what {
            "CLAUDE" => name.starts_with('-') && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '-'),   // a project's path, spelled with dashes
            "CODEX" => name.len() == 4 && name.chars().all(|c| c.is_ascii_digit()),                             // a year
            "HF" => name == ".locks" || ["models--", "datasets--", "spaces--"].iter().any(|p| name.starts_with(p)),
            _ => false,
        }
    }

    pub fn check(what: &str, value: &str) -> Option<PathBuf> {
        let (_, _, usual, proof) = TOOLS.iter().find(|t| t.0 == what)?;
        let p = PathBuf::from(value.trim_end_matches('/'));
        if !p.is_absolute() || p.parent().is_none() || has_dots(&p) || p.starts_with(home().join(usual)) || crate::disks::on_network(&p) || !is_dir(&p) { return None; }
        let subs = dirs(&p.join(proof));
        if subs.is_empty() || !subs.iter().all(|d| d.file_name().map(|n| fits(what, &n.to_string_lossy())).unwrap_or(false)) { return None; }
        Some(p)
    }

    pub fn of(what: &str) -> Option<PathBuf> {
        static FOUND: std::sync::OnceLock<HashMap<&'static str, PathBuf>> = std::sync::OnceLock::new();
        FOUND.get_or_init(|| TOOLS.iter().filter_map(|t| Some((t.0, check(t.0, &std::env::var(t.1).ok()?)?))).collect()).get(what).cloned()
    }

    pub fn holds(what: &str, p: &Path) -> bool { of(what).map(|d| p.starts_with(d)).unwrap_or(false) }
    // inside one of them, or around one
    pub fn touches(p: &Path) -> bool { TOOLS.iter().any(|t| of(t.0).map(|d| touch(&d, p)).unwrap_or(false)) }
    pub fn touch(moved: &Path, p: &Path) -> bool { p.starts_with(moved) || moved.starts_with(p) }
    pub fn may_clean(p: &Path) -> bool { PARTS.iter().any(|(w, part)| of(w).map(|d| p.starts_with(d.join(part))).unwrap_or(false)) }
}

// "0" = everything; "30m", "1h", "14d"
pub fn parse_age(s: &str) -> u32 {
    if s == "0" || s.len() < 2 { return 0; }
    let (n, unit) = s.split_at(s.len() - 1);
    let n: u32 = n.parse().unwrap_or(0);
    match unit { "m" => n, "h" => n * HOUR, "d" => n * DAY, _ => 0 }
}

// The folders named in ~/.config/user-dirs.dirs (Documents, Downloads... in the system's language).
pub fn user_dirs() -> HashMap<String, PathBuf> {
    let mut m = HashMap::new();
    let h = home();
    let text = fs::read_to_string(glib::user_config_dir().join("user-dirs.dirs")).unwrap_or_default();
    for line in text.lines() {
        let line = line.trim();
        if line.starts_with('#') { continue; }
        if let Some((k, v)) = line.split_once('=') {
            let v = v.trim().trim_matches('"');
            let p = if let Some(rest) = v.strip_prefix("$HOME") { h.join(rest.trim_start_matches('/')) } else { PathBuf::from(v) };
            if p.is_absolute() && p != h { m.insert(k.trim().to_string(), p); }
        }
    }
    for (k, d) in [("XDG_DOCUMENTS_DIR", "Documents"), ("XDG_DOWNLOAD_DIR", "Downloads"), ("XDG_DESKTOP_DIR", "Desktop"),
                   ("XDG_PICTURES_DIR", "Pictures"), ("XDG_VIDEOS_DIR", "Videos"), ("XDG_MUSIC_DIR", "Music"),
                   ("XDG_PUBLICSHARE_DIR", "Public"), ("XDG_TEMPLATES_DIR", "Templates")] {
        m.entry(k.to_string()).or_insert_with(|| h.join(d));
    }
    m
}

// Your personal folders: nothing inside them is ever cleaned (except old installers in Downloads, by filter).
pub fn personal() -> Vec<PathBuf> {
    let h = home();
    let mut v: Vec<PathBuf> = user_dirs().into_values().collect();
    for n in ["Projects", "projects", "src", "code", "Code", "dev", "Dropbox", "Nextcloud", "ownCloud", "OneDrive",
              ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".password-store", ".local/share/keyrings"] {
        v.push(h.join(n));
    }
    v.sort(); v.dedup();
    v
}

pub fn personal_folder_of(p: &Path) -> Option<PathBuf> { personal().into_iter().find(|k| p.starts_with(k)) }

fn has_dots(p: &Path) -> bool { p.components().any(|c| matches!(c, Component::ParentDir | Component::CurDir)) }

// Never operate on these, whatever an item says.
pub fn is_safe_root(p: &Path, admin: bool, allow_downloads: bool) -> bool {
    if !p.is_absolute() || has_dots(p) { return false; }
    if admin { return ADMIN_ROOTS.iter().any(|a| p.starts_with(a)); }
    let h = home();
    let banned = [PathBuf::from("/"), PathBuf::from("/home"), h.clone(), h.join(".config"), h.join(".local"),
                  h.join(".local/share"), h.join(".cache")];
    if banned.iter().any(|b| b == p) { return false; }
    if let Some(k) = personal_folder_of(p) {
        let downloads = user_dirs().get("XDG_DOWNLOAD_DIR").cloned();
        if !(allow_downloads && Some(&k) == downloads.as_ref()) { return false; }
    }
    p.starts_with(&h) || p.starts_with("/tmp") || p.starts_with("/var/tmp") || moved::may_clean(p)
}

// Where a folder really is, past any link on the way to it: never one of your personal or protected folders.
fn really_fine(p: &Path, allow_downloads: bool, kept: &[String]) -> bool {
    let real = match fs::canonicalize(p) { Ok(r) => r, Err(_) => return false };
    if real == p { return true; }
    let h = home();
    let at = match fs::canonicalize(&h).ok().and_then(|rh| real.strip_prefix(rh).ok().map(|r| h.join(r))) { Some(a) => a, None => real.clone() };
    if at == p { return true; }   // only your home itself is behind a link
    if at == h || h.starts_with(&at) || keep::is_kept(&real, kept) || keep::is_kept(&at, kept) { return false; }
    match personal_folder_of(&at) { Some(k) => allow_downloads && user_dirs().get("XDG_DOWNLOAD_DIR") == Some(&k), None => true }
}

fn fnmatch(pattern: &str, name: &str) -> bool {
    match (CString::new(pattern), CString::new(name)) {
        (Ok(p), Ok(n)) => unsafe { libc::fnmatch(p.as_ptr(), n.as_ptr(), 0) == 0 },
        _ => false,
    }
}

// Real sub-folders (links are never followed).
pub fn dirs(parent: &Path) -> Vec<PathBuf> {
    let mut v = Vec::new();
    if let Ok(rd) = fs::read_dir(parent) {
        for e in rd.flatten() {
            if let Ok(m) = fs::symlink_metadata(e.path()) { if m.is_dir() { v.push(e.path()); } }
        }
    }
    v
}

// ~/.config/Claude*/Cache  ->  every matching folder that exists. A path without wildcards is returned as it is.
pub fn expand(pattern: &str) -> Vec<PathBuf> {
    let mut p = pattern.to_string();
    if let Some(rest) = p.strip_prefix("~/") { p = format!("{}/{}", home().display(), rest); }
    if p.starts_with("$XDG_") {
        let (var, rest) = p.split_at(p.find('/').unwrap_or(p.len()));
        match user_dirs().get(var) { Some(d) => p = format!("{}{}", d.display(), rest), None => return vec![] }
    }
    if let Some(rest) = p.strip_prefix("$MOVED_") {
        let (what, tail) = rest.split_at(rest.find('/').unwrap_or(rest.len()));
        match moved::of(what) { Some(d) => p = format!("{}{}", d.display(), tail), None => return vec![] }
    }
    if !p.starts_with('/') { return vec![]; }   // an unknown variable: never guess
    if !p.contains('*') && !p.contains('?') { return vec![PathBuf::from(p)]; }
    let mut current = vec![PathBuf::from("/")];
    for part in p.split('/').filter(|s| !s.is_empty()) {
        if part.contains('*') || part.contains('?') {
            current = current.iter().flat_map(|d| dirs(d).into_iter()
                .filter(|s| s.file_name().map(|n| fnmatch(part, &n.to_string_lossy())).unwrap_or(false))).collect();
        } else {
            current = current.iter().map(|d| d.join(part)).collect();
        }
        if current.is_empty() { break; }
    }
    current
}

fn is_dir(p: &Path) -> bool { fs::symlink_metadata(p).map(|m| m.is_dir()).unwrap_or(false) }

fn journal_installed() -> bool { is_dir(Path::new("/var/log/journal")) || is_dir(Path::new("/run/log/journal")) }

// "Archived and active journals take up 1.2G in the file system."
fn journal_usage() -> Option<u64> {
    let out = Command::new("journalctl").arg("--disk-usage").output().ok()?;
    if !out.status.success() { return None; }
    let text = String::from_utf8_lossy(&out.stdout);
    let word = text.split_whitespace().find(|w| w.chars().next().map(|c| c.is_ascii_digit()).unwrap_or(false))?;
    let num: String = word.chars().take_while(|c| c.is_ascii_digit() || *c == '.').collect();
    let unit = word[num.len()..].chars().next().unwrap_or('B');
    let n: f64 = num.parse().ok()?;
    let mul = match unit { 'K' => 1024.0, 'M' => 1048576.0, 'G' => 1073741824.0, 'T' => 1099511627776.0, _ => 1.0 };
    Some((n * mul) as u64)
}

// The items live in cleaners.json (built into the program); only what's on this PC gets a row.
pub fn build() -> Vec<Cat> {
    let file: CleanersFile = serde_json::from_str(CLEANERS).expect("cleaners.json is valid (checked when it's built)");
    let mut list: Vec<Cat> = Vec::new();
    let places: HashMap<String, Vec<String>> = file.items.iter().map(|d| (d.id.clone(), d.paths.clone())).collect();
    for d in file.items {
        let age = parse_age(d.age.as_deref().unwrap_or("0"));
        let kind = match d.kind.as_deref() { Some("subfolders") => Kind::Subfolders, Some("trash") => Kind::Trash, Some("journal") => Kind::Journal, Some("frames") => Kind::Frames, _ => Kind::Contents };
        let level = match d.level.as_str() { "review" => Level::Review, "caution" => Level::Caution, _ => Level::Safe };
        let mut roots: Vec<PathBuf> = Vec::new();
        for p in &d.paths { for u in expand(p) { if !roots.contains(&u) { roots.push(u); } } }
        let c = Cat {
            id: d.id, name: d.name, level, kind, admin: d.admin, roots,
            exclude: d.exclude.into_iter().collect(),
            extensions: d.extensions.map(|v| v.into_iter().map(|e| e.to_lowercase()).collect()),
            top_level_only: d.top_level_only, is_custom: false,
            default_age: age, age_minutes: age, last_age: if age > 0 { age } else { 14 * DAY }, checked: level == Level::Safe,
            files: 0, bytes: 0, scanned: false, blocked: false,
            short: d.short, what: d.what, deletes: d.deletes, safe_text: d.safe, after: d.after,
            plain: d.plain, keep_if: d.keep, names: d.names, by_chat: d.view.as_deref() == Some("chats"), sessions: d.view.as_deref() == Some("sessions"),
            elsewhere: d.elsewhere.and_then(|e| places.get(&e).cloned()).unwrap_or_default(), linked: d.linked, keep_like: d.keep_like, used: d.used, own_files_stay: !d.leftovers.is_empty(), leftovers: d.leftovers, comes_back: d.comes_back, keep_inside: d.keep_inside,
            titles: d.titles.iter().filter_map(|t| t.split_once('|')).map(|(p, t)| (p.to_string(), t.to_string())).collect(),
            ..Default::default()
        };
        let installed = match c.kind {
            Kind::Trash | Kind::Frames => true,
            Kind::Journal => journal_installed(),
            _ => c.roots.iter().any(|r| is_dir(r)),
        };
        if installed { list.push(c); }
    }
    for p in custom::all() {
        let path = PathBuf::from(&p);
        let name = path.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or(p.clone());
        // a single file you picked goes whatever its age
        if !crate::disks::on_network(&path) && fs::symlink_metadata(&path).map(|m| m.is_file()).unwrap_or(false) {
            list.push(Cat {
                id: format!("custom:{}", p), name: format!("{}  (your file)", name), level: Level::Caution, kind: Kind::Contents,
                admin: false, roots: vec![path], exclude: HashSet::new(), extensions: None, top_level_only: false, is_custom: true,
                default_age: 0, age_minutes: 0, last_age: 30 * DAY, checked: false, files: 0, bytes: 0, scanned: false, blocked: false,
                short: "This one file goes".into(),
                what: format!("A file you added from the Storage map: {}", p),
                deletes: "Just this file, whatever its age.".into(),
                safe_text: "Only you know. Open it and check before ticking.".into(),
                after: "The file goes to the Trash, unless you choose to delete it for good.".into(),
                ..Default::default()
            });
            continue;
        }
        // what has a row of its own already is counted there, not here too
        let within: Vec<PathBuf> = list.iter().filter(|c| !c.is_custom && !c.own_files_stay && c.extensions.is_none() && !c.top_level_only)
            .flat_map(|c| c.roots.iter()).filter(|r| **r != path && r.starts_with(&path) && is_dir(r)).cloned()
            .chain(custom::all().iter().map(PathBuf::from).filter(|r| *r != path && r.starts_with(&path) && is_dir(r))).collect();
        list.push(Cat {
            within,
            added_files: custom::all().iter().map(PathBuf::from).filter(|r| *r != path && r.starts_with(&path) && !is_dir(r)).collect(),
            id: format!("custom:{}", p), name: format!("{}  (your folder)", name), level: Level::Caution, kind: Kind::Contents,
            admin: false, roots: vec![path], exclude: HashSet::new(), extensions: None, top_level_only: false, is_custom: true,
            default_age: 30 * DAY, age_minutes: 30 * DAY, last_age: 30 * DAY, checked: false, files: 0, bytes: 0, scanned: false, blocked: false,
            short: "Ticked contents go; the folder itself stays".into(),
            what: format!("A folder you added from the Storage map: {}", p),
            deletes: "Every file inside it (older than the age you set) and the sub-folders that end up empty. The folder itself stays.".into(),
            safe_text: "Only you know. Open it and check before ticking. Protected folders inside it are skipped.".into(),
            after: "The files go to the Trash, unless you choose to delete them for good.".into(),
            ..Default::default()
        });
    }
    list
}

pub fn size_of(m: &fs::Metadata) -> u64 { m.blocks() * 512 }   // space actually taken on disk

// Every regular file under root, on the same disk, skipping excluded and protected folders. Links are never followed.
pub fn walk(root: &Path, exclude: &HashSet<String>, kept: &[String], f: &mut dyn FnMut(&Path, &fs::Metadata)) {
    walk_as(root, exclude, kept, uid(), f)
}

// owner: only folders owned by this user are entered. Someone else's folder inside /tmp or /var/crash could be swapped
// for a link to somewhere else while we work; we never go into it, so that can't redirect a delete.
fn walk_as(root: &Path, exclude: &HashSet<String>, kept: &[String], owner: u32, f: &mut dyn FnMut(&Path, &fs::Metadata)) {
    let dev = match fs::symlink_metadata(root) { Ok(m) => m.dev(), Err(_) => return };
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let rd = match fs::read_dir(&dir) { Ok(r) => r, Err(_) => continue };
        for e in rd.flatten() {
            let path = e.path();
            let m = match fs::symlink_metadata(&path) { Ok(m) => m, Err(_) => continue };
            let ft = m.file_type();
            if ft.is_symlink() { continue; }
            if ft.is_dir() {
                let name = e.file_name().to_string_lossy().to_string();
                if left(exclude, &path, &name) || keep::is_kept(&path, kept) || m.dev() != dev || m.uid() != owner { continue; }
                stack.push(path);
            } else if ft.is_file() {
                f(&path, &m);
            }
        }
    }
}

pub fn newest(dir: &Path) -> SystemTime {
    let mut n = fs::symlink_metadata(dir).map(|m| age_time(&m)).unwrap_or(SystemTime::UNIX_EPOCH);
    walk(dir, &HashSet::new(), &[], &mut |_, m| { let t = age_time(m); if t > n { n = t; } });
    n
}

// Test hook only (--test-engine --by-changed): judge age by "last changed" alone, because a test can backdate that
// (touch -d) but never when a file arrived.
pub static BY_CHANGED_ONLY: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

// A file's age: the newer of "last changed" and "arrived here" (copying or unzipping sets a new status-change time),
// so photos copied in today count as new, whatever their own date.
pub fn age_time(m: &fs::Metadata) -> SystemTime {
    let changed = m.modified().unwrap_or(SystemTime::UNIX_EPOCH);
    if BY_CHANGED_ONLY.load(std::sync::atomic::Ordering::Relaxed) { return changed; }
    let arrived = SystemTime::UNIX_EPOCH + Duration::from_secs(m.ctime().max(0) as u64);
    if arrived > changed { arrived } else { changed }
}

// Deletes a file only if it's still old enough at that moment: you may have saved it since it was listed. Some(true): it
// has another name elsewhere, so its space isn't free yet.
fn remove_old(p: &Path, cut: SystemTime) -> Option<bool> {
    let m = fs::symlink_metadata(p).ok()?;
    if age_time(&m) < cut && fs::remove_file(p).is_ok() { Some(m.nlink() > 1) } else { None }
}

// Removes the empty folders this clean emptied, and empty folders older than the age rule; a folder a program made a
// moment ago stays, and so does everything in a folder that stays (stays): an empty folder can matter too (git won't open
// a project without its empty "refs").
fn remove_empty_dirs(root: &Path, keep_root: bool, exclude: &HashSet<String>, kept: &[String], owner: u32, cutoff: SystemTime, touched: &HashSet<PathBuf>, stays: &dyn Fn(&Path) -> bool) {
    let dev = match fs::symlink_metadata(root) { Ok(m) => m.dev(), Err(_) => return };
    let mut all = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        for d in dirs(&dir) {
            let name = d.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
            if left(exclude, &d, &name) || keep::is_kept(&d, kept) || stays(&d) { continue; }
            // never another disk mounted inside, never someone else's folder
            match fs::symlink_metadata(&d) { Ok(m) if m.dev() == dev && m.uid() == owner => {}, _ => continue }
            stack.push(d.clone());
            all.push(d);
        }
    }
    if !keep_root { all.push(root.to_path_buf()); }
    all.sort_by_key(|p| std::cmp::Reverse(p.components().count()));
    let mut emptied = touched.clone();
    for d in all {
        let old = fs::symlink_metadata(&d).map(|m| age_time(&m) < cutoff).unwrap_or(false);
        if (emptied.contains(&d) || old) && fs::remove_dir(&d).is_ok() {   // only removes folders that are empty
            if let Some(p) = d.parent() { emptied.insert(p.to_path_buf()); }   // its parent may be empty now too
        }
    }
}

fn trash(path: &Path) -> bool {
    let ok = trash_now(path);
    if ok { crate::lastclean::sent(path); }   // so one click can put it back
    ok
}

fn trash_now(path: &Path) -> bool {
    if gio::File::for_path(path).trash(gio::Cancellable::NONE).is_ok() { return true; }
    // Linux has no Trash for /tmp when it's a disk of its own (often in memory): copied to yours, then removed here
    (path.starts_with("/tmp") || path.starts_with("/var/tmp")) && home_trash(path, &glib::user_data_dir().join("Trash")).is_ok()
}

// Into the Trash by copying. An original is removed only once all of it is copied, and only if it didn't change meanwhile.
pub fn home_trash(path: &Path, bin: &Path) -> std::io::Result<()> {
    use std::io::{Error, ErrorKind, Write};
    use std::os::unix::ffi::OsStrExt;
    let (files, info) = (bin.join("files"), bin.join("info"));
    fs::create_dir_all(&files)?;
    fs::create_dir_all(&info)?;
    let name = path.file_name().ok_or_else(|| Error::from(ErrorKind::InvalidInput))?.to_string_lossy().to_string();
    let (mut n, mut at) = (0, name.clone());
    let (note, mut out) = loop {
        let note = info.join(format!("{}.trashinfo", at));
        if fs::symlink_metadata(files.join(&at)).is_err() {
            match fs::OpenOptions::new().write(true).create_new(true).open(&note) {
                Ok(f) => break (note, f),
                Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
                Err(e) => return Err(e),
            }
        }
        n += 1;
        if n > 9999 { return Err(Error::from(ErrorKind::AlreadyExists)); }
        at = format!("{}.{}", n, name);
    };
    let to = files.join(&at);
    let mut from = String::new();
    for b in path.as_os_str().as_bytes() {
        if b.is_ascii_alphanumeric() || b"/-_.~".contains(b) { from.push(*b as char); } else { from.push_str(&format!("%{:02X}", b)); }
    }
    let when = glib::DateTime::now_local().ok().and_then(|d| d.format("%Y-%m-%dT%H:%M:%S").ok()).map(|s| s.to_string()).unwrap_or_default();
    let mut done: Vec<(PathBuf, fs::Metadata)> = Vec::new();
    let copied = write!(out, "[Trash Info]\nPath={}\nDeletionDate={}\n", from, when).and_then(|_| copy_all(path, &to, &mut done));
    if let Err(e) = copied {   // the originals are all still there: only the half copy goes
        uncopy(path, &to, &done);
        let _ = fs::remove_file(&note);
        return Err(e);
    }
    let mut left = false;
    for (p, was) in done.iter().rev() {   // a folder comes after everything in it
        let same = fs::symlink_metadata(p).map(|m| m.ino() == was.ino() && (m.is_dir() || m.len() == was.len() && m.modified().ok() == was.modified().ok())).unwrap_or(false);
        let gone = same && if was.is_dir() { fs::remove_dir(p).is_ok() } else { fs::remove_file(p).is_ok() };
        if !gone { left = true; }
    }
    if left { Err(Error::from(ErrorKind::Other)) } else { Ok(()) }
}

pub fn copy_all(from: &Path, to: &Path, done: &mut Vec<(PathBuf, fs::Metadata)>) -> std::io::Result<()> {
    let m = fs::symlink_metadata(from)?;
    if m.is_dir() {
        fs::create_dir(to)?;
        done.push((from.to_path_buf(), m.clone()));
        for e in fs::read_dir(from)? { let e = e?; copy_all(&e.path(), &to.join(e.file_name()), done)?; }
        return Ok(());
    }
    if !m.is_file() { return Err(std::io::Error::from(std::io::ErrorKind::InvalidInput)); }   // never a link or a device
    let mut a = fs::File::open(from)?;
    let mut b = fs::OpenOptions::new().write(true).create_new(true).open(to)?;   // never over something that's there
    done.push((from.to_path_buf(), m.clone()));
    if std::io::copy(&mut a, &mut b)? != m.len() { return Err(std::io::Error::from(std::io::ErrorKind::Other)); }
    let _ = b.set_permissions(m.permissions());
    if let Ok(t) = m.modified() { let _ = b.set_modified(t); }
    Ok(())
}

// A copy that failed halfway: only what it made itself goes, never what somebody else put there.
pub fn uncopy(from: &Path, to: &Path, done: &[(PathBuf, fs::Metadata)]) {
    for (p, m) in done.iter().rev() {
        let at = match p.strip_prefix(from) { Ok(r) if r.as_os_str().is_empty() => to.to_path_buf(), Ok(r) => to.join(r), Err(_) => continue };
        let _ = if m.is_dir() { fs::remove_dir(&at) } else { fs::remove_file(&at) };
    }
}

// One clean's file work. wants: every rule for a file except its age.
struct Sweep<'a> {
    exclude: &'a HashSet<String>,
    kept: &'a [String],
    me: u32,
    wants: &'a dyn Fn(&Path, &fs::Metadata) -> bool,
    delete: bool,
    to_trash: bool,
    share: u64,                     // measuring: from this size up, a file with several names is counted once, and only if it would really go
    in_order: bool,                 // chats: one file at a time, because a chat goes before its name file
    touched: HashSet<PathBuf>,      // folders this clean took files out of
    next: Vec<(PathBuf, u64, SystemTime)>,      // decided, waiting to be deleted together
    again: Vec<(PathBuf, u64, SystemTime)>,     // busy for a moment: tried once more at the end
}

// A folder as it was just seen. whole: nothing in it has to stay.
struct Bundle { path: PathBuf, bytes: u64, files: u64, whole: bool, loose: Vec<PathBuf>, subs: Vec<Bundle> }

impl<'a> Sweep<'a> {
    fn new(exclude: &'a HashSet<String>, kept: &'a [String], wants: &'a dyn Fn(&Path, &fs::Metadata) -> bool, delete: bool, to_trash: bool, in_order: bool) -> Self {
        Sweep { exclude, kept, me: uid(), wants, delete, to_trash, share: u64::MAX, in_order, touched: HashSet::new(), next: Vec::new(), again: Vec::new() }
    }

    fn file(&mut self, path: &Path, m: &fs::Metadata, cut: SystemTime, cnt: &mut Counter) {
        if cnt.cancelled() || !(self.wants)(path, m) { return; }
        let mut size = size_of(m);
        if age_time(m) >= cut { if self.delete { cnt.skipped += 1; } else { cnt.held += size; } return; }
        if !self.delete {
            cnt.files += 1;
            if m.nlink() > 1 && size >= self.share { cnt.links.entry((m.dev(), m.ino())).or_insert_with(|| (m.nlink(), 0, size, path.to_path_buf())).1 += 1; }
            else { cnt.put(path, m.dev(), size); }
            return;
        }
        if !self.to_trash && self.in_order && m.nlink() > 1 { size = 0; }
        if self.to_trash || self.in_order {
            let ok = if self.to_trash { trash(path) } else { fs::remove_file(path).is_ok() };
            self.gone(path, size, ok, cnt);
            return;
        }
        self.next.push((path.to_path_buf(), size, cut));
        if self.next.len() >= 512 { self.send(cnt); }
    }

    fn gone(&mut self, path: &Path, size: u64, ok: bool, cnt: &mut Counter) {
        if ok {
            cnt.files += 1;
            if let Some(d) = path.parent() { self.touched.insert(d.to_path_buf()); }
            if self.to_trash { cnt.trashed += size } else { cnt.bytes += size }
        } else { cnt.skipped += 1; }
        if let Some(f) = cnt.on_item.as_mut() { f(path, size, ok, self.to_trash); }
    }

    // Delete what's waiting, several at once. Returns when the last one is done; counting and the log stay on this thread.
    fn send(&mut self, cnt: &mut Counter) {
        let now = std::mem::take(&mut self.next);
        if now.is_empty() { return; }
        let workers = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(2).clamp(2, 6).min(now.len() / 4 + 1);
        let stop = cnt.cancel.clone();
        let at = std::sync::atomic::AtomicUsize::new(0);
        let (tx, rx) = std::sync::mpsc::channel::<(usize, Option<bool>)>();
        std::thread::scope(|s| {
            for _ in 0..workers {
                let (now, at, stop, tx) = (&now, &at, &stop, tx.clone());
                s.spawn(move || loop {
                    if stop.as_ref().map(|c| c.load(std::sync::atomic::Ordering::Relaxed)).unwrap_or(false) { break; }
                    let i = at.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    let f = match now.get(i) { Some(f) => f, None => break };
                    if tx.send((i, remove_old(&f.0, f.2))).is_err() { break; }
                });
            }
            drop(tx);
            for (i, went) in rx.iter() { match went { Some(shared) => self.gone(&now[i].0, if shared { 0 } else { now[i].1 }, true, cnt), None => self.again.push(now[i].clone()) } }
        });
    }

    fn finish(&mut self, cnt: &mut Counter) {
        self.send(cnt);
        for (p, size, cut) in std::mem::take(&mut self.again) {
            if cnt.cancelled() { break; }
            let went = remove_old(&p, cut);
            self.gone(&p, if went == Some(true) { 0 } else { size }, went.is_some(), cnt);
        }
    }

    // Clean one folder. itself: the folder may go too (never an item's own root).
    fn clear(&mut self, dir: &Path, itself: bool, cut: SystemTime, cnt: &mut Counter) {
        let (exclude, kept, me) = (self.exclude, self.kept, self.me);
        if !self.to_trash {
            walk_as(dir, exclude, kept, me, &mut |p, m| self.file(p, m, cut, cnt));
            self.finish(cnt);
            return;
        }
        let dev = match fs::symlink_metadata(dir) { Ok(m) => m.dev(), Err(_) => return };
        if itself { let b = self.look(dir, dev, cut, cnt); self.bin(b, dev, cut, cnt); return; }
        let mut subs = Vec::new();
        if let Ok(rd) = fs::read_dir(dir) {
            for e in rd.flatten() {
                let path = e.path();
                let m = match fs::symlink_metadata(&path) { Ok(m) => m, Err(_) => continue };
                if m.is_file() { self.file(&path, &m, cut, cnt); }
                else if m.is_dir() && self.enters(&path, &m, dev) { subs.push(path); }
            }
        }
        for p in subs {   // each one is looked at just before it's moved
            if cnt.cancelled() { return; }
            let b = self.look(&p, dev, cut, cnt);
            self.bin(b, dev, cut, cnt);
        }
    }

    fn enters(&self, p: &Path, m: &fs::Metadata, dev: u64) -> bool {
        let name = p.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
        !left(self.exclude, p, &name) && !keep::is_kept(p, self.kept) && m.dev() == dev && m.uid() == self.me
    }

    // What's in a folder, and whether all of it goes. Anything unreadable, unknown, linked or kept: not whole.
    fn look(&self, dir: &Path, dev: u64, cut: SystemTime, cnt: &Counter) -> Bundle {
        let mut b = Bundle { path: dir.to_path_buf(), bytes: 0, files: 0, whole: true, loose: Vec::new(), subs: Vec::new() };
        if self.kept.iter().any(|k| Path::new(k).starts_with(dir)) { b.whole = false; }
        let own = match fs::symlink_metadata(dir) { Ok(m) if m.is_dir() => m, _ => { b.whole = false; return b; } };
        if own.mode() & 0o700 != 0o700 || own.uid() != self.me || own.dev() != dev { b.whole = false; }
        let rd = match fs::read_dir(dir) { Ok(r) => r, Err(_) => { b.whole = false; return b; } };
        let mut empty = true;
        for e in rd {
            empty = false;
            if cnt.cancelled() { b.whole = false; return b; }
            let path = match e { Ok(e) => e.path(), Err(_) => { b.whole = false; continue; } };
            let m = match fs::symlink_metadata(&path) { Ok(m) => m, Err(_) => { b.whole = false; continue; } };
            if m.is_dir() {
                if !self.enters(&path, &m, dev) { b.whole = false; continue; }
                let k = self.look(&path, dev, cut, cnt);
                b.bytes += k.bytes; b.files += k.files; b.whole &= k.whole;
                b.subs.push(k);
            } else if m.is_file() {
                if (self.wants)(&path, &m) && age_time(&m) < cut { b.bytes += size_of(&m); b.files += 1; } else { b.whole = false; }
                b.loose.push(path);
            } else { b.whole = false; }
        }
        if empty && age_time(&own) >= cut { b.whole = false; }   // an empty folder made a moment ago stays
        b
    }

    // To the Trash: a folder that goes whole in one move, anything else file by file.
    fn bin(&mut self, b: Bundle, dev: u64, cut: SystemTime, cnt: &mut Counter) {
        if cnt.cancelled() || !is_dir(&b.path) { return; }
        if b.whole && b.files > 1 && trash(&b.path) && fs::symlink_metadata(&b.path).is_err() {
            cnt.files += b.files; cnt.trashed += b.bytes;
            if let Some(d) = b.path.parent() { self.touched.insert(d.to_path_buf()); }
            if let Some(f) = cnt.on_item.as_mut() { f(Path::new(&format!("{}/ ({} files)", b.path.display(), thousands(b.files))), b.bytes, true, true); }
            return;
        }
        for p in &b.loose {
            if cnt.cancelled() { return; }
            if let Ok(m) = fs::symlink_metadata(p) { if m.is_file() { self.file(p, &m, cut, cnt); } }
        }
        for k in b.subs {
            let k = if self.in_order { self.look(&k.path, dev, cut, cnt) } else { k };   // its chat may have gone just now
            self.bin(k, dev, cut, cnt);
        }
    }
}

// What you kept or protected inside a folder: never cleaned, but its size is shown.
fn hold_kept(c: &Cat, root: &Path, leave: &HashSet<String>, me: u32, cnt: &mut Counter) {
    let mut list = keep::all();
    list.extend(custom::skip());
    list.extend(c.kept_then.iter().cloned());
    list.sort();
    list.dedup();
    let at: Vec<PathBuf> = if list.iter().any(|k| root.starts_with(k)) { vec![root.to_path_buf()] } else {
        list.iter().map(PathBuf::from).filter(|k| k.starts_with(root) && !list.iter().any(|q| Path::new(q) != k.as_path() && k.starts_with(q))).collect()
    };
    for d in at.iter().filter(|d| is_dir(d)) { walk_as(d, leave, &[], me, &mut |_, m| cnt.kept += size_of(m)); }   // a single file is counted with the rest
}

// Measure (delete = false) or clean (delete = true) one item.
pub fn process(c: &Cat, delete: bool, to_trash: bool, cnt: &mut Counter) {
    if keep::unread() { return; }
    if c.refused().is_some() { return; }   // something you added that the safety rules refuse
    if c.kind == Kind::Journal {
        let before = journal_usage();
        if delete && is_root() {
            let days = (c.age_minutes / DAY).max(1);
            let _ = Command::new("journalctl").arg(format!("--vacuum-time={}d", days)).output();
            if let (Some(b), Some(a)) = (before, journal_usage()) { cnt.bytes += b.saturating_sub(a); cnt.files += 1; }
        } else if !delete {
            if let Some(b) = before {
                let at = ["/var/log/journal", "/run/log/journal"].iter().map(Path::new).find(|p| is_dir(p)).unwrap_or(Path::new("/"));
                cnt.put(at, fs::symlink_metadata(at).map(|m| m.dev()).unwrap_or(0), b);
                cnt.files += 1;
            }
        }
        return;
    }
    if delete && c.partial() { process_picks(c, true, to_trash, cnt); return; }   // only what you picked
    if c.kind == Kind::Frames { process_frames(c, delete, to_trash, cnt, true); return; }
    let cutoff = SystemTime::now() - Duration::from_secs(c.age_minutes as u64 * 60);
    let mut kept = keep::all();
    kept.extend(keep::builtin());   // Space Hunter itself, always
    kept.extend(c.kept_then.iter().cloned());
    if !c.admin { kept.extend(custom::skip()); }   // what you unticked under "What's inside"
    if !delete && c.is_custom && c.roots.iter().any(|r| is_dir(r)) { crate::frames::find(cnt.cancel.clone()); }   // so what's listed as render leftovers isn't counted here too
    let leave = c.leave();
    let busy = if c.by_chat { crate::chats::busy_ids(c) } else { HashSet::new() };   // a chat used in the last hour stays whole
    // in a folder you added, a project's history stays whole for as long as anything in that project is newer than the age
    let projects: std::cell::RefCell<HashMap<PathBuf, bool>> = Default::default();
    let live_history = |path: &Path| -> bool {
        if !c.is_custom || c.age_minutes == 0 { return false; }
        let git = match path.ancestors().filter(|a| a.file_name().map(|n| n == ".git" || n == ".hg" || n == ".svn").unwrap_or(false)).last().and_then(|a| a.parent()) { Some(g) => g.to_path_buf(), None => return false };
        if !c.roots.iter().any(|r| git.starts_with(r)) { return false; }
        if let Some(b) = projects.borrow().get(&git) { return *b; }
        let b = newest(&git) >= cutoff;
        projects.borrow_mut().insert(git, b);
        b
    };
    let me = uid();
    let root_user = is_root();
    let trash_it = to_trash && c.kind != Kind::Trash && !c.admin;   // emptying the Trash can't go to the Trash
    let wants = |path: &Path, m: &fs::Metadata| -> bool {
        if let Some(ext) = &c.extensions { if !ext.contains(&ext_of(path)) { return false; } }
        if c.stays(path, false) || c.by_chat && crate::chats::is_name_of_live_chat(path) || live_history(path) { return false; }
        if keep::is_kept(path, &kept) { return false; }
        if !busy.is_empty() && c.roots.iter().find(|r| path.starts_with(r)).map(|r| busy.contains(&crate::chats::id_of(r, path))).unwrap_or(false) { return false; }
        // other people's and the system's files are never touched (system items are only measured here; the password
        // helper cleans them as root)
        root_user || m.uid() == me || c.admin && !delete
    };
    let holding = !delete && !c.admin && !c.by_chat && c.extensions.is_none() && !c.top_level_only;
    let hold = |p: &Path, m: &fs::Metadata, cnt: &mut Counter| {
        if !holding { return; }
        if keep::is_kept(p, &kept) { cnt.kept += size_of(m); } else if c.stays(p, false) { cnt.yours += size_of(m); }
    };
    let mut s = Sweep::new(&leave, &kept, &wants, delete, trash_it, c.by_chat);
    s.share = if c.linked { 16 << 10 } else if c.is_custom { 1 << 20 } else { u64::MAX };
    for root in &c.roots {
        if cnt.cancelled() { break; }
        let m = match fs::symlink_metadata(root) { Ok(m) => m, Err(_) => continue };
        if c.is_custom && m.is_file() {   // a single file you added
            if c.refused().is_none() { s.file(root, &m, cutoff, cnt); s.finish(cnt); }
            continue;
        }
        if !m.is_dir() { continue; }   // a linked root is never followed
        if !is_safe_root(root, c.admin, c.extensions.is_some() && c.top_level_only) { continue; }
        if holding { hold_kept(c, root, &leave, me, cnt); }
        if keep::is_kept(root, &kept) || !c.admin && !really_fine(root, c.extensions.is_some() && c.top_level_only, &kept) { continue; }
        match c.kind {
            Kind::Contents | Kind::Trash => {
                if c.top_level_only {
                    if let Ok(rd) = fs::read_dir(root) {
                        for e in rd.flatten() {
                            if let Ok(fm) = fs::symlink_metadata(e.path()) { if fm.is_file() { s.file(&e.path(), &fm, cutoff, cnt); } }
                        }
                    }
                    s.finish(cnt);
                } else if delete {
                    s.clear(root, false, cutoff, cnt);
                    remove_empty_dirs(root, true, &leave, &kept, me, cutoff, &s.touched, &|d| c.stays(d, true) || live_history(d));
                } else {
                    let owner = if c.admin { fs::symlink_metadata(root).map(|m| m.uid()).unwrap_or(me) } else { me };
                    walk_as(root, &leave, &kept, owner, &mut |p, fm| { hold(p, fm, cnt); s.file(p, fm, cutoff, cnt) });
                }
            }
            Kind::Subfolders => {
                for sub in dirs(root) {
                    if cnt.cancelled() { break; }
                    if keep::is_kept(&sub, &kept) || left(&leave, &sub, &sub.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default()) { continue; }
                    let recent = newest(&sub) >= cutoff;
                    if recent && delete || c.sessions && crate::chats::folder_busy(&sub) { continue; }   // somebody works in there: not even offered
                    if recent {
                        if fs::symlink_metadata(&sub).map(|m| m.uid() == me).unwrap_or(false) { walk(&sub, &leave, &kept, &mut |p, fm| if wants(p, fm) { cnt.held += size_of(fm) }); }
                        continue;
                    }
                    let far = SystemTime::now() + Duration::from_secs(3600);
                    if fs::symlink_metadata(&sub).map(|m| m.uid() != me).unwrap_or(true) { continue; }
                    if !delete { walk(&sub, &leave, &kept, &mut |p, fm| { hold(p, fm, cnt); s.file(p, fm, far, cnt) }); continue; }
                    s.clear(&sub, true, far, cnt);
                    remove_empty_dirs(&sub, false, &leave, &kept, me, far, &HashSet::new(), &|d| c.stays(d, true));
                }
            }
            Kind::Journal | Kind::Frames => {}
        }
    }
    if !delete { cnt.settle(); }
}

// Render leftovers. all: every run that may go by itself; otherwise only the ones you ticked. Each is looked at again just
// before it goes.
fn process_frames(c: &Cat, delete: bool, to_trash: bool, cnt: &mut Counter, all: bool) {
    let runs = if delete && !c.runs.is_empty() { c.runs.clone() } else { crate::frames::find(cnt.cancel.clone()) };
    let mut kept = keep::all();
    kept.extend(keep::builtin());
    kept.extend(custom::skip());
    kept.extend(c.kept_then.iter().cloned());
    let (me, none) = (uid(), HashSet::new());
    for r in &runs {
        if cnt.cancelled() { break; }
        if !all && !c.picks.contains(&r.key()) { continue; }
        if !delete {
            if r.firm || !all && c.checked && r.why.is_none() { continue; }
            if all && r.why.is_some() { cnt.held += r.bytes; } else { cnt.files += r.count; cnt.put(&r.dir, r.dev, r.bytes); }
            continue;
        }
        if all && r.why.is_some() { continue; }
        let now = crate::frames::again(r);
        let fine = now.as_ref().map(|n| !n.firm && (n.why.is_none() || r.why.is_some())).unwrap_or(false);
        if !fine || keep::is_kept(&r.dir, &kept) { cnt.skipped += r.count; continue; }
        let wants = |p: &Path, m: &fs::Metadata| -> bool { r.owns(p) && m.uid() == me && !keep::is_kept(p, &kept) };
        let mut s = Sweep::new(&none, &kept, &wants, true, to_trash, false);
        s.clear(&r.dir, true, crate::chats::hour_ago(), cnt);
        if s.touched.contains(&r.dir) { let _ = fs::remove_dir(&r.dir); }   // only if that emptied it
    }
    if !delete && all { cnt.runs = runs; }
}

// The files and folders picked by hand in an unticked item (measure with delete = false, clean with delete = true).
// Each pick goes whole, whatever its age. Only picks strictly inside the item's own folders count, a pick inside another
// picked folder is covered by it, and protected, kept and "always keep" files, excluded folders, links, other people's
// files and other disks still stay.
pub fn process_picks(c: &Cat, delete: bool, to_trash: bool, cnt: &mut Counter) {
    if c.kind == Kind::Frames && !keep::unread() { process_frames(c, delete, to_trash, cnt, false); return; }
    if keep::unread() || c.admin || c.blocked || c.refused().is_some() || !matches!(c.kind, Kind::Contents | Kind::Subfolders) { return; }
    if c.by_chat { process_chats(c, delete, to_trash, cnt); return; }
    let mut kept = keep::all();
    kept.extend(keep::builtin());
    kept.extend(custom::skip());
    kept.extend(c.kept_then.iter().cloned());
    let me = uid();
    let root_user = is_root();
    let leave = c.leave();
    // the item's own folders, by the same rules as a normal clean
    let roots: Vec<(PathBuf, u64)> = c.roots.iter().filter_map(|r| {
        let m = fs::symlink_metadata(r).ok()?;
        if !really_fine(r, c.extensions.is_some() && c.top_level_only, &kept) { return None; }
        if !m.is_dir() || !is_safe_root(r, false, c.extensions.is_some() && c.top_level_only) || keep::is_kept(r, &kept) { return None; }
        Some((r.clone(), m.dev()))
    }).collect();
    let all: Vec<PathBuf> = c.picks.iter().filter(|p| p.is_absolute() && !has_dots(p)).cloned().collect();
    let mut picks: Vec<(PathBuf, PathBuf, u64)> = Vec::new();   // pick, its root, the root's disk
    for p in &all {
        if all.iter().any(|q| q != p && p.starts_with(q)) { continue; }   // inside a picked folder: covered by it
        if let Some((r, dev)) = roots.iter().find(|(r, _)| p != r && p.starts_with(r)) { picks.push((p.clone(), r.clone(), *dev)); }
    }
    picks.sort();
    let wants = |path: &Path, m: &fs::Metadata| -> bool {
        if let Some(ext) = &c.extensions { if !ext.contains(&ext_of(path)) { return false; } }
        if !c.may_pick(path) { return false; }
        !keep::is_kept(path, &kept) && (root_user || m.uid() == me)   // other people's and the system's files are never touched
    };
    let far = SystemTime::now() + Duration::from_secs(3650 * 86400);   // picked by hand: whatever its age
    let mut s = Sweep::new(&leave, &kept, &wants, delete, to_trash, false);
    s.share = if c.linked { 16 << 10 } else if c.is_custom { 1 << 20 } else { u64::MAX };
    let cutoff = SystemTime::now() - Duration::from_secs(c.age_minutes as u64 * 60);
    for (p, root, dev) in &picks {
        if cnt.cancelled() { break; }
        if keep::is_kept(p, &kept) { continue; }
        // every folder on the way down from the item's folder: a real folder (never a link), on the same disk, yours,
        // and not one the item leaves out
        let rel = match p.strip_prefix(root) { Ok(r) => r.to_path_buf(), Err(_) => continue };
        let mut way = root.clone();
        let mut fine = true;
        let parts: Vec<_> = rel.components().collect();
        for (i, part) in parts.iter().enumerate() {
            way.push(part.as_os_str());
            if left(&leave, &way, &part.as_os_str().to_string_lossy()) { fine = false; break; }
            if i + 1 == parts.len() { break; }
            match fs::symlink_metadata(&way) { Ok(m) if m.is_dir() && m.dev() == *dev && (root_user || m.uid() == me) => {}, _ => { fine = false; break; } }
        }
        if !fine { continue; }
        if c.sessions {
            let own = root.join(parts[0].as_os_str());
            if crate::chats::folder_busy(&own) { continue; }   // in use: it stays, whatever is ticked
            if !delete && c.checked && newest(&own) < cutoff { continue; }   // counted with the item itself
        }
        if c.top_level_only && parts.len() != 1 { continue; }   // only files directly in the folder
        let m = match fs::symlink_metadata(p) { Ok(m) => m, Err(_) => continue };
        let ft = m.file_type();
        if ft.is_symlink() || m.dev() != *dev { continue; }
        if ft.is_file() { s.file(p, &m, far, cnt); continue; }
        if !ft.is_dir() || c.top_level_only || (!root_user && m.uid() != me) { continue; }
        if !delete { walk_as(p, &leave, &kept, me, &mut |fp, fm| s.file(fp, fm, far, cnt)); continue; }
        s.clear(p, true, far, cnt);
        // the picked folder goes too, once it's empty (only empty folders are removed)
        if !cnt.cancelled() { remove_empty_dirs(p, false, &leave, &kept, me, far, &s.touched, &|d| !c.may_pick(d)); }
    }
    s.finish(cnt);
    if !delete { cnt.settle(); }
}

// AI chats picked by pile or by chat: what's older than the age, and recent ones only by a tick of their own. Nothing of a
// chat used in the last hour goes, whatever is picked.
fn process_chats(c: &Cat, delete: bool, to_trash: bool, cnt: &mut Counter) {
    let mut kept = keep::all();
    kept.extend(keep::builtin());
    kept.extend(custom::skip());
    kept.extend(c.kept_then.iter().cloned());
    let (me, root_user) = (uid(), is_root());
    let cutoff = SystemTime::now() - Duration::from_secs(c.age_minutes as u64 * 60);
    let picks: Vec<PathBuf> = c.picks.iter().cloned().collect();
    let any_new = picks.iter().any(|q| crate::chats::is_new(q));
    let busy = crate::chats::busy_ids(c);
    let counted = !delete && c.checked;   // the old ones are counted with the item itself
    let wants = |path: &Path, m: &fs::Metadata| -> bool {
        let fresh = age_time(m) >= cutoff;
        (if fresh { any_new } else { !counted }) && crate::chats::picked(path, &picks, fresh)
            && !c.roots.iter().find(|r| path.starts_with(r)).map(|r| busy.contains(&crate::chats::id_of(r, path))).unwrap_or(true) && !crate::chats::is_name_of_live_chat(path) && !keep::is_kept(path, &kept) && (root_user || m.uid() == me)
    };
    let cutoff = if any_new { cutoff.max(crate::chats::hour_ago()) } else { cutoff };
    let mut s = Sweep::new(&c.exclude, &kept, &wants, delete, to_trash, true);
    for root in &c.roots {
        if cnt.cancelled() { break; }
        if !is_dir(root) || !is_safe_root(root, false, false) || keep::is_kept(root, &kept) || !really_fine(root, false, &kept) { continue; }
        if !delete { walk_as(root, &c.exclude, &kept, me, &mut |p, m| s.file(p, m, cutoff, cnt)); continue; }
        s.clear(root, false, cutoff, cnt);
        remove_empty_dirs(root, true, &c.exclude, &kept, me, SystemTime::UNIX_EPOCH, &s.touched, &|_| false);   // only folders this clean emptied
    }
}

// Where to run the helper from: inside an AppImage the program sits in a private mount root can't open, so use the
// AppImage file itself.
fn helper_exe() -> Option<PathBuf> {
    if let Some(a) = crate::updater::appimage() { return Some(a); }
    std::env::current_exe().ok()
}

pub struct SystemResult { pub id: String, pub files: u64, pub bytes: u64, pub skipped: u64 }

// Clean the ticked system items: Linux shows its own password box once (pkexec), then the helper below runs as root.
// None = the password was declined or pkexec isn't there.
pub fn run_system_helper(items: &[&Cat]) -> Option<Vec<SystemResult>> {
    let exe = helper_exe()?;
    let arg: Vec<String> = items.iter().filter(|c| c.admin).map(|c| format!("{}:{}", c.id, c.age_minutes)).collect();
    if arg.is_empty() { return Some(vec![]); }
    let out = Command::new("pkexec").arg(exe).arg("--clean-system").arg(arg.join(",")).output().ok()?;
    if !out.status.success() { return None; }
    Some(String::from_utf8_lossy(&out.stdout).lines().filter_map(|l| {
        let p: Vec<&str> = l.split_whitespace().collect();
        if p.len() == 5 && p[0] == "RESULT" {
            Some(SystemResult { id: p[1].into(), files: p[2].parse().ok()?, bytes: p[3].parse().ok()?, skipped: p[4].parse().ok()? })
        } else { None }
    }).collect())
}

// The helper itself (started by pkexec as root): cleans only system items, only inside ADMIN_ROOTS.
pub fn clean_system(spec: &str) -> i32 {
    if !is_root() { eprintln!("--clean-system only runs through the password prompt"); return 2; }
    let wanted: HashMap<String, u32> = spec.split(',').filter_map(|s| {
        let (id, age) = s.split_once(':')?; Some((id.to_string(), age.parse().ok()?))
    }).collect();
    for mut c in build().into_iter().filter(|c| c.admin && wanted.contains_key(&c.id)) {
        c.age_minutes = wanted[&c.id];
        let mut cnt = Counter::default();
        process(&c, true, false, &mut cnt);
        println!("RESULT {} {} {} {}", c.id, cnt.files, cnt.bytes, cnt.skipped);
    }
    0
}

pub fn fmt(b: u64) -> String {
    let b = b as f64;
    let (k, m, g, t) = (1024.0, 1048576.0, 1073741824.0, 1099511627776.0);
    // 1000 MB and up shows as GB, 1000 GB and up as TB (never "1010 MB")
    if b >= 1000.0 * g { format!("{:.2} TB", b / t) }
    else if b >= 1000.0 * m { format!("{:.1} GB", b / g) }
    else if b >= m { format!("{:.0} MB", b / m) }
    else if b > 0.0 { format!("{:.0} KB", (b / k).max(1.0)) }   // a tiny clean is never "0 KB"
    else { "0 MB".to_string() }
}

// Your ticks and ages, kept between runs (~/.config/space-hunter/settings.tsv: id, ticked, age, last age).
pub mod settings {
    use super::*;
    fn path() -> PathBuf { config_dir().join("settings.tsv") }
    pub fn load(cats: &mut [Cat]) {
        let text = fs::read_to_string(path()).unwrap_or_default();
        for line in text.lines() {
            let p: Vec<&str> = line.split('\t').collect();
            if p.len() < 4 { continue; }
            if let Some(c) = cats.iter_mut().find(|c| c.id == p[0]) {
                if c.refused().is_none() { c.checked = p[1] == "1" && c.remembered(); }   // what could be work is ticked for one clean, never remembered
                // no age on caches and the like: they are cleaned all at once
                if let Ok(a) = p[2].parse::<u32>() { c.age_minutes = if matches!(c.kind, Kind::Contents | Kind::Subfolders) && !c.age_choice() { 0 } else if !c.comes_back && a < DAY { c.default_age } else { a }; }   // recent work is never offered by itself the next time
                if let Ok(a) = p[3].parse::<u32>() { if a > 0 { c.last_age = a; } }
            }
        }
    }
    pub fn save(cats: &[Cat]) {
        let _ = fs::create_dir_all(config_dir());
        let text: Vec<String> = cats.iter().map(|c| format!("{}\t{}\t{}\t{}", c.id, if c.checked && c.remembered() { 1 } else { 0 }, c.age_minutes, c.last_age)).collect();
        let _ = fs::write(path(), text.join("\n"));
    }
}

// What's been freed so far, one line per clean (~/.local/share/space-hunter/cleans.tsv).
pub mod history {
    use super::*;
    fn path() -> PathBuf { glib::user_data_dir().join("space-hunter").join("cleans.tsv") }
    pub fn record(bytes: u64, trashed: u64) {
        let _ = fs::create_dir_all(glib::user_data_dir().join("space-hunter"));
        let now = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
        let mut text = fs::read_to_string(path()).unwrap_or_default();
        text.push_str(&format!("{}\t{}\t{}\n", now, bytes, trashed));
        let _ = fs::write(path(), text);
    }
    // (bytes freed, number of cleans)
    pub fn total() -> (u64, u32) {
        let text = fs::read_to_string(path()).unwrap_or_default();
        let mut b = 0u64; let mut n = 0u32;
        for l in text.lines() { let p: Vec<&str> = l.split('\t').collect(); if p.len() >= 2 { b += p[1].parse::<u64>().unwrap_or(0); n += 1; } }
        (b, n)
    }
}

impl Cat {
    // something you added that the safety rules refuse: listed so it can be removed, never cleaned
    pub fn refused(&self) -> Option<String> { if self.is_custom { can_add(&self.roots[0], true).err() } else { None } }
}

pub fn fmt_age(m: u32) -> String {
    if m == 0 { return "any age".into(); }
    if m % DAY == 0 { let n = m / DAY; return format!("{} day{}", n, if n == 1 { "" } else { "s" }); }
    if m % HOUR == 0 { let n = m / HOUR; return format!("{} hour{}", n, if n == 1 { "" } else { "s" }); }
    format!("{} min", m)
}

// The names a newcomer can act on without opening anything (the same as on Windows and Mac).
pub fn tier_name(l: Level) -> &'static str { match l { Level::Safe => "Quick clean", Level::Review => "Big caches & history", Level::Caution => "Deep clean" } }
pub fn tier_desc(l: Level) -> &'static str { match l { Level::Safe => "Caches and leftovers that rebuild", Level::Review => "Big caches that download again, or old history", Level::Caution => "Old AI chats, old downloads, folders you added" } }
pub fn tier_explain(l: Level) -> &'static str {
    match l {
        Level::Safe => "Caches, temp files and leftovers that apps and Linux rebuild or no longer need. Your files, logins and passwords aren't touched.",
        Level::Review => "Things that download again when they're needed, or history you might still want.",
        Level::Caution => "AI chats and the files they made, video render leftovers, old installers in Downloads, and folders you added. Nothing here is ticked for you.",
    }
}

// The one thing to do in each section, on its own highlighted line under the explain line.
pub fn tier_cta(l: Level) -> &'static str {
    match l {
        Level::Safe => "Clean this every time you open Space Hunter: it's always safe.",
        Level::Review => "Tick what you won't need soon. Each item says what comes back, and how.",
        Level::Caution => "This may include your work. Open each item and check before cleaning.",
    }
}

// ~/.claude, and what sits beside it with the same name: ~/.claude.json, ~/.vscode-insiders. Also the real folder when one
// of these is a link (~/.claude -> ~/dotfiles/claude), and single settings files right in the home folder.
fn is_home_settings(p: &Path, h: &Path) -> bool {
    const NAMES: [&str; 55] = [".claude", ".codex", ".gemini", ".cursor", ".vscode", ".config", ".copilot", ".continue", ".aider", ".windsurf", ".codeium", ".antigravity",
        ".agents", ".openclaw", ".clawdbot", ".moltbot", ".moldbot", ".molten-glass", ".kiro", ".trae", ".roo", ".cline", ".kilo", ".kilocode", ".qwen", ".grok", ".factory", ".junie", ".devin", ".opencode", ".goose", ".amp", ".muse", ".manus", ".warp", ".ollama", ".lmstudio", ".jan",
        ".augment", ".amazonq", ".crush", ".hermes", ".openhands", ".vibe", ".zencoder", ".tabnine", ".codebuddy", ".iflow", ".plandex", ".mcp", ".n8n", ".pi", ".void", ".cagent", ".comate"];
    let rest = match p.strip_prefix(h) { Ok(r) => r, Err(_) => return false };
    let top = rest.components().next().map(|c| c.as_os_str().to_string_lossy().to_lowercase()).unwrap_or_default();
    if rest.starts_with(".ollama/models") || rest.starts_with(".lmstudio/models") { return false; }   // downloaded models, not settings
    if let Some(g) = std::env::var_os("GEMINI_CLI_HOME").filter(|g| !g.is_empty()) {
        let g = PathBuf::from(g).join(".gemini");
        if p.starts_with(&g) || g.starts_with(p) { return true; }
    }
    if NAMES.iter().any(|n| top == *n || top.starts_with(&format!("{}.", n)) || top.starts_with(&format!("{}-", n))) { return true; }
    for n in NAMES {
        let link = h.join(n);
        if !fs::symlink_metadata(&link).map(|m| m.file_type().is_symlink()).unwrap_or(false) { continue; }
        if let Ok(real) = fs::canonicalize(&link) {
            let me = fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf());
            if me.starts_with(&real) || real.starts_with(&me) { return true; }
        }
    }
    top.starts_with('.') && rest.components().count() == 1 && fs::symlink_metadata(p).map(|m| m.is_file()).unwrap_or(false)
}

// A browser's own folder, wherever it was put: your saved logins are in it. Looks a few folders down, no further.
fn holds_browser(p: &Path) -> bool {
    let mut stack = vec![(p.to_path_buf(), 0)];
    let mut n = 0;
    while let Some((d, depth)) = stack.pop() {
        n += 1;
        if n > 3000 { return false; }
        if ["Login Data", "logins.json", "key4.db"].iter().any(|f| fs::symlink_metadata(d.join(f)).is_ok()) { return true; }
        if depth < 4 { for s in dirs(&d) { stack.push((s, depth + 1)); } }
    }
    false
}

// Can a folder or file from the Storage map go on the cleanup list? Ok, or the reason it can't.
// existing: checking something already on the list (so "already on the cleanup list" doesn't count).
pub fn can_add(p: &Path, existing: bool) -> Result<(), String> {
    let h = home();
    if !p.is_absolute() || has_dots(p) { return Err("not a plain path".into()); }
    if keep::is_builtin(p) { return Err("it's Space Hunter's own folder".into()); }
    if !p.starts_with(&h) || p == h { return Err("outside your home folder".into()); }
    for b in [h.join(".config"), h.join(".local"), h.join(".local/share"), h.join(".cache")] {
        if b == p { return Err("it holds settings for all your apps".into()); }
    }
    if let Some(k) = personal_folder_of(p) { return Err(format!("it's inside your personal files ({})", k.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default())); }
    if personal().iter().any(|k| k.starts_with(p)) { return Err("it holds your personal folders".into()); }
    // installed tools and app settings: removing anything inside breaks them; their known caches are separate items
    for t in [".config", ".local", ".rustup", ".cargo", ".dotnet", ".nvm", ".pyenv", ".sdkman", ".rbenv", ".mozilla",
              ".thunderbird", ".var", "snap", ".steam", ".wine", ".pki", ".java"] {
        if p.starts_with(h.join(t)) { return Err("part of an installed tool or app's settings".into()); }
    }
    if is_home_settings(p, &h) { return Err("part of an installed tool or app's settings".into()); }
    if moved::touches(p) { return Err("part of an installed tool or app's settings".into()); }
    // a folder made right in your home (like ~/Work) usually holds your own files; hidden ones (~/.gradle) are app data
    if p.parent() == Some(h.as_path()) && !p.file_name().map(|n| n.to_string_lossy().starts_with('.')).unwrap_or(false) {
        return Err("a folder right in your home; it may hold your own files".into());
    }
    if keep::is_kept(p, &keep::all()) { return Err("it's a protected folder".into()); }
    if !existing && is_dir(p) && holds_browser(p) { return Err("it holds a browser's saved logins".into()); }
    if !existing && custom::all().iter().any(|c| p.starts_with(c)) { return Err("it's already on the cleanup list".into()); }
    Ok(())
}

// Which cleanup items already clean a path (it's inside one), or sit inside it.
pub fn coverage(p: &Path, cats: &[Cat]) -> (Option<String>, bool) {
    for c in cats { if !c.is_custom && c.roots.iter().any(|r| p.starts_with(r)) { return (Some(c.name.clone()), true); } }
    let holds: Vec<String> = cats.iter().filter(|c| !c.is_custom && c.roots.iter().any(|r| r.starts_with(p) && r != p)).map(|c| c.name.clone()).collect();
    if holds.is_empty() { return (None, false); }
    let mut t = holds.iter().take(2).cloned().collect::<Vec<_>>().join(", ");
    if holds.len() > 2 { t.push_str(&format!(" +{}", holds.len() - 2)); }
    (Some(t), false)
}

pub const KINDS: [(&str, &[&str]); 7] = [
    ("videos", &["mp4", "mov", "mkv", "avi", "wmv", "webm", "m4v", "mts"]),
    ("photos and images", &["jpg", "jpeg", "png", "gif", "heic", "webp", "bmp", "tif", "tiff", "raw", "cr2", "nef", "arw", "dng", "psd", "svg", "xcf"]),
    ("music and audio", &["mp3", "wav", "flac", "aac", "m4a", "ogg", "opus"]),
    ("documents", &["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "md", "odt", "ods", "odp", "csv", "rtf"]),
    ("3D and CAD files", &["stl", "3mf", "obj", "fbx", "blend", "step", "stp", "iges", "igs", "sldprt", "sldasm", "dwg", "dxf", "fcstd", "gcode"]),
    ("archives and installers", &["zip", "rar", "7z", "tar", "gz", "xz", "zst", "bz2", "iso", "deb", "rpm", "appimage", "exe", "msi", "dmg"]),
    ("code", &["rs", "py", "js", "ts", "tsx", "jsx", "java", "c", "cpp", "h", "go", "swift", "kt", "html", "css", "json", "ipynb", "sh"]),
];

// A folder you added, in plain words: the kinds of files, how old they are, and what the folder looks like.
pub fn describe(root: &Path) -> String {
    if let Ok(m) = fs::symlink_metadata(root) {
        if m.is_file() {
            let e = root.extension().map(|e| format!("a {} file of ", e.to_string_lossy().to_uppercase())).unwrap_or_default();
            return format!("A single file: {}{}, last changed {}.", e, fmt(size_of(&m)), ago(m.modified().unwrap_or(SystemTime::UNIX_EPOCH)));
        }
    }
    let mut bytes: HashMap<&str, u64> = HashMap::new();
    let mut count: HashMap<&str, u64> = HashMap::new();
    let (mut total, mut n, mut old30, mut old365) = (0u64, 0u64, 0u64, 0u64);
    let mut newest = SystemTime::UNIX_EPOCH;
    let mut signs: Vec<&str> = Vec::new();
    let mut kept = keep::all(); kept.extend(keep::builtin()); kept.extend(custom::skip());
    let now = SystemTime::now();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let rd = match fs::read_dir(&dir) { Ok(r) => r, Err(_) => continue };
        for e in rd.flatten() {
            let p = e.path();
            let m = match fs::symlink_metadata(&p) { Ok(m) => m, Err(_) => continue };
            if m.file_type().is_symlink() || keep::is_kept(&p, &kept) { continue; }
            if m.is_dir() {
                let sign = match e.file_name().to_string_lossy().to_lowercase().as_str() {
                    ".git" => Some("a code project (its history is in a .git folder)"),
                    "node_modules" => Some("JavaScript packages (node_modules) that reinstall with npm install"),
                    "cache" | "caches" | ".cache" => Some("cache folders that apps rebuild"),
                    "venv" | ".venv" => Some("a Python environment (venv) that can be recreated"),
                    "build" | "dist" | "target" => Some("build output that is made again on the next build"),
                    _ => None,
                };
                if let Some(sg) = sign { if !signs.contains(&sg) { signs.push(sg); } }
                stack.push(p);
                continue;
            }
            if !m.is_file() { continue; }
            let ext = p.extension().map(|x| x.to_string_lossy().to_lowercase()).unwrap_or_default();
            let kind = KINDS.iter().find(|(_, xs)| xs.contains(&ext.as_str())).map(|(k, _)| *k).unwrap_or("other files");
            let sz = size_of(&m);
            *bytes.entry(kind).or_default() += sz; *count.entry(kind).or_default() += 1;
            total += sz; n += 1;
            let t = age_time(&m);
            if t > newest { newest = t; }
            let days = now.duration_since(t).map(|d| d.as_secs() / 86400).unwrap_or(0);
            if days > 30 { old30 += sz; } if days > 365 { old365 += sz; }
            if n >= 400_000 { break; }
        }
        if n >= 400_000 { break; }
    }
    if n == 0 { return "It's empty right now.".into(); }
    let mut top: Vec<(&str, u64)> = bytes.iter().map(|(k, v)| (*k, *v)).collect();
    top.sort_by(|a, b| b.1.cmp(&a.1));
    let mut out = format!("{} in {} files{}. ", fmt(total), n, if n >= 400_000 { " (counted the first 400,000)" } else { "" });
    out.push_str(if top[0].1 * 100 / total.max(1) >= 60 { "Mostly " } else { "Mainly " });
    out.push_str(&top.iter().take(3).map(|(k, v)| format!("{} ({}, {})", k, fmt(*v), count[k])).collect::<Vec<_>>().join(", "));
    out.push_str(". ");
    if newest > SystemTime::UNIX_EPOCH { out.push_str(&format!("Last changed {}. ", ago(newest))); }
    if old30 > 0 { out.push_str(&format!("{} hasn't been touched for over a month{}. ", fmt(old30), if old365 > 0 { format!(", {} for over a year", fmt(old365)) } else { String::new() })); }
    if !signs.is_empty() { out.push_str(&format!("It has {}.", signs.join("; "))); }
    out.trim().to_string()
}

pub fn ago(t: SystemTime) -> String {
    let h = SystemTime::now().duration_since(t).map(|d| d.as_secs() / 3600).unwrap_or(0);
    if h < 1 { return "within the last hour".into(); }
    if h == 1 { return "an hour ago".into(); }
    if h < 24 { return format!("{} hours ago", h); }
    let d = h / 24;
    if d == 1 { return "a day ago".into(); }
    if d < 60 { return format!("{} days ago", d); }
    if d < 730 { return format!("{} months ago", d / 30); }
    format!("{} years ago", d / 365)
}

// "9,851"
pub fn thousands(n: u64) -> String {
    let d = n.to_string();
    let mut out = String::new();
    for (i, c) in d.chars().enumerate() { if i > 0 && (d.len() - i) % 3 == 0 { out.push(','); } out.push(c); }
    out
}

// A long place, shortened in the middle: "~/Projects/abc...the/end"
pub fn mid_path(p: &Path, max: usize) -> String {
    let h = home();
    let s = match p.strip_prefix(&h) { Ok(r) if r.as_os_str().is_empty() => "~".to_string(), Ok(r) => format!("~/{}", r.display()), Err(_) => p.display().to_string() };
    let c: Vec<char> = s.chars().collect();
    if c.len() <= max || max < 12 { return s; }
    let head = ((max - 3) / 2).min(20);
    let tail = max - 3 - head;
    format!("{}...{}", c[..head].iter().collect::<String>(), c[c.len() - tail..].iter().collect::<String>())
}
