// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// What's in an item: its files and folders, what each one holds, which group it belongs to, and what a tick on it means.
// No interface code here.

use crate::engine::{self, custom, fmt, Cat, Kind};
use crate::trashlist::capital;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

#[derive(Clone)]
pub struct Entry {
    pub path: PathBuf,
    pub name: String,
    pub dir: bool,
    pub size: Option<u64>,           // None: not measured yet
    pub old: u64,                    // how much of it is old enough to go
    pub newest: Option<SystemTime>,  // its newest and oldest file (None: no files)
    pub oldest: Option<SystemTime>,
    pub own: SystemTime,             // a folder's own date
    pub holds: Option<String>,
    pub title: Option<String>,
    pub denied: bool,
    pub place: Option<String>,       // a chat's folder: the project that chat works in
    pub busy: bool,                  // used in the last hour, so it stays
    pub recent: bool,                // a chat's folder newer than the age: it goes only if you tick it
}

// the chat's folder this is, or is in
fn session_of(c: &Cat, p: &Path) -> Option<PathBuf> {
    if !c.sessions { return None; }
    c.roots.iter().find_map(|r| p.strip_prefix(r).ok().and_then(|x| x.components().next()).map(|f| r.join(f.as_os_str())))
}

pub type Kids = HashMap<PathBuf, Vec<Entry>>;

pub fn cutoff(c: &Cat) -> Option<SystemTime> {
    if c.age_choice() && c.age_minutes > 0 { Some(SystemTime::now() - Duration::from_secs(c.age_minutes as u64 * 60)) } else { None }
}

// What this item could clean in one folder: no links, nobody else's files, nothing the item leaves out.
pub fn list(c: &Cat, dir: &Path) -> Vec<Entry> {
    let me = unsafe { libc::geteuid() };
    let dev = fs::symlink_metadata(dir).map(|m| m.dev()).unwrap_or(0);
    let mut v = Vec::new();
    let leave = c.leave();
    // inside a chat's folder, everything is as busy and as recent as the folder itself
    let (busy, recent) = match session_of(c, dir) { Some(s) => (crate::chats::folder_busy(&s), is_recent(c, &s)), None => (false, false) };
    let rd = match fs::read_dir(dir) { Ok(r) => r, Err(_) => return v };
    for e in rd.flatten() {
        let path = e.path();
        let m = match fs::symlink_metadata(&path) { Ok(m) => m, Err(_) => continue };
        if m.uid() != me && !engine::is_root() && !c.admin { continue; }
        let name = e.file_name().to_string_lossy().to_string();
        let at = engine::age_time(&m);
        let mut n = Entry { path, name, dir: m.is_dir(), size: None, old: 0, newest: None, oldest: None, own: at, holds: None, title: None, denied: false, place: None, busy, recent };
        if n.dir {
            if c.top_level_only || engine::left(&leave, &n.path, &n.name) || m.dev() != dev { continue; }
        } else {
            if !m.is_file() { continue; }
            if let Some(x) = &c.extensions { if !x.contains(&engine::ext_of(&n.path)) { continue; } }
            n.size = Some(engine::size_of(&m)); n.newest = Some(at); n.oldest = Some(at);
        }
        v.push(n);
    }
    v
}

fn is_recent(c: &Cat, session: &Path) -> bool { cutoff(c).map(|t| engine::newest(session) >= t).unwrap_or(false) }

// A folder's size, dates and what it holds. False: stopped part-way.
pub fn measure(c: &Cat, e: &mut Entry, stop: &dyn Fn() -> bool) -> bool {
    if !e.dir { return true; }
    let cut = cutoff(c);
    let leave = c.leave();
    let dev = fs::symlink_metadata(&e.path).map(|m| m.dev()).unwrap_or(0);
    let me = unsafe { libc::geteuid() };
    let mut tally = Tally::default();
    let (mut sum, mut old, mut denied) = (0u64, 0u64, false);
    e.newest = None; e.oldest = None;
    let mut stack = vec![(e.path.clone(), 0usize)];
    while let Some((dir, depth)) = stack.pop() {
        if stop() { return false; }
        let rd = match fs::read_dir(&dir) { Ok(r) => r, Err(_) => { denied = true; continue; } };
        for x in rd.flatten() {
            let m = match x.metadata() { Ok(m) => m, Err(_) => continue };   // a link's own, never where it leads
            if m.dev() != dev { continue; }
            if m.uid() != me && !engine::is_root() && !c.admin { continue; }   // only what a clean could take
            if m.is_dir() { if !engine::left(&leave, &x.path(), &x.file_name().to_string_lossy()) { stack.push((x.path(), depth + 1)); } continue; }
            if !m.is_file() { continue; }
            let size = engine::size_of(&m);
            let t = engine::age_time(&m);
            sum += size;
            if cut.map(|c| t < c).unwrap_or(true) { old += size; }
            tally.add(&x.file_name().to_string_lossy(), size, depth <= 1);
            if e.newest.map(|n| t > n).unwrap_or(true) { e.newest = Some(t); }
            if e.oldest.map(|o| t < o).unwrap_or(true) { e.oldest = Some(t); }
        }
    }
    e.size = Some(sum); e.old = old; e.holds = tally.say();
    e.denied = denied && e.newest.is_none();
    if e.denied { e.holds = Some("Couldn't look inside".into()); }
    if session_of(c, &e.path).as_deref() == Some(e.path.as_path()) {
        e.busy = crate::chats::folder_busy(&e.path);
        e.recent = is_recent(c, &e.path);
        if let Some((t, place)) = crate::chats::title_of_work(&e.path) { e.title = Some(t); e.place = place; }
    }
    if c.id == "hf" {
        for (start, what, end) in [("models--", "AI model", ""), ("datasets--", "Data for AI", " (data)")] {
            if let Some(n) = e.name.strip_prefix(start) { e.title = Some(format!("{}{}", n.replace("--", "/"), end)); if !e.denied { e.holds = Some(what.into()); } }
        }
    }
    true
}

pub fn is_empty(e: &Entry) -> bool { e.dir && !e.denied && e.size.is_some() && e.newest.is_none() }

// Counts a folder's files by kind, for one short line: "Mostly images and code".
#[derive(Default)]
struct Tally { by: HashMap<&'static str, u64>, total: u64, project: bool }

impl Tally {
    fn add(&mut self, name: &str, size: u64, near: bool) {   // near: at most one folder down, so a downloaded package doesn't make it a project
        if near && (matches!(name, "package.json" | "Cargo.toml" | "pyproject.toml") || name.ends_with(".sln")) { self.project = true; }
        let x = engine::ext_of(Path::new(name));
        let kind = engine::KINDS.iter().find(|(_, xs)| xs.contains(&x.as_str())).map(|(k, _)| *k).unwrap_or("");
        let kind = match kind { "photos and images" => "images", "music and audio" => "audio", "archives and installers" => "installers or zips", k => k };
        *self.by.entry(kind).or_default() += size;
        self.total += size;
    }
    fn say(&self) -> Option<String> {
        if self.total == 0 { return None; }
        let mut top: Vec<(&str, u64)> = self.by.iter().map(|(k, v)| (*k, *v * 100 / self.total)).filter(|t| t.1 >= 15).collect();
        top.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(b.0)));
        top.truncate(2);
        if top.len() == 2 && top[0].0.is_empty() { top.reverse(); }   // "images and other files", never "other files and images"
        let name = |i: usize| if top[i].0.is_empty() { "other files" } else { top[i].0 };
        let share = |i: usize| top.get(i).map(|t| t.1).unwrap_or(0);
        let what = if share(0) >= 85 { name(0).to_string() } else if share(1) >= 85 { name(1).to_string() }
            else if share(0) + share(1) >= 85 { format!("{} and {}", name(0), name(1)) }
            else if share(0) > 50 { format!("mostly {}", name(0)) } else if share(1) > 50 { format!("mostly {}", name(1)) }
            else if !top.is_empty() && !top[0].0.is_empty() { format!("{} and other files", name(0)) } else { "mixed files".to_string() };
        Some(if self.project { format!("Code project, {}", what) } else { capital(&what) })
    }
}

pub fn whole(c: &Cat) -> bool { c.checked || c.admin }
// goes only if you tick it: in an unticked item, or your own file in a ticked one
pub fn by_hand(c: &Cat, e: &Entry) -> bool { !whole(c) || !c.admin && (e.recent || c.stays(&e.path, e.dir)) }
// it stays with a ticked item: it could be yours, or it lies loose where only whole folders go
fn mine(c: &Cat, e: &Entry) -> bool {
    c.stays(&e.path, e.dir) || whole(c) && c.kind == Kind::Subfolders && !e.dir && c.roots.iter().any(|r| e.path.parent() == Some(r.as_path()))
}

// What the age choice does to a row: 2 it goes, 1 some of it goes (newer files stay), 0 it stays.
// tops: the newest date in each folder right under the item's own (a whole subfolder goes only when nothing in it is newer).
pub fn age_of(c: &Cat, e: &Entry, tops: &HashMap<PathBuf, SystemTime>) -> u8 {
    if whole(c) && mine(c, e) { return 0; }
    let cut = match cutoff(c) { Some(t) => t, None => return 2 };
    if c.kind == Kind::Subfolders {
        for r in &c.roots {
            if let Some(first) = e.path.strip_prefix(r).ok().and_then(|x| x.components().next()) {
                let top = r.join(first.as_os_str());
                if top == e.path && !e.dir { break; }
                return match tops.get(&top) { Some(t) if *t >= cut => 0, _ => 2 };
            }
        }
    }
    if e.dir && e.size.is_none() { return 2; }   // not measured yet
    match (e.newest, e.oldest) {
        (Some(n), Some(o)) => if n < cut { 2 } else if o >= cut { 0 } else { 1 },
        _ => if e.own < cut { 2 } else { 0 },    // no files in it: its own date decides
    }
}

// 0 old enough, 1 newer or partly newer, 3 your own documents, 2 kept by you
pub fn group_of(c: &Cat, e: &Entry, skip: &[String], tops: &HashMap<PathBuf, SystemTime>) -> u8 {
    if custom::is_skipped(&e.path, skip) { return 2; }
    if e.busy || e.recent { return 1; }
    if mine(c, e) { return 3; }
    let a = age_of(c, e, tops);
    if a == 0 || a == 1 && !whole(c) { 1 } else { 0 }
}

pub fn heading(c: &Cat, group: u8) -> String {
    let age = engine::fmt_age(c.age_minutes);
    match (group, whole(c)) {
        (2, _) => "Unticked by you: these stay".into(),
        (1, _) if c.sessions => format!("Used in the last {}. Tick only what you\u{2019}re done with", age),
        (3, true) => String::from(if c.own_files_stay || !c.keep_inside.is_empty() { "May be yours: these stay unless you tick them" } else { "May be yours, so these stay" }),
        (3, false) => "May be yours. Check first".into(),
        (1, true) => format!("Newer than {}, so these stay", age),
        (1, false) => format!("New, or has files newer than {}. Check first", age),
        _ => if cutoff(c).is_some() { format!("Older than {}, biggest first", age) } else { "Biggest first".into() },
    }
}

// ---- ticks ----

fn around(c: &Cat, p: &Path) -> bool { c.picks.iter().any(|q| q != p && p.starts_with(q)) }   // a folder around it is picked
fn exactly(skip: &[String], p: &Path) -> bool { skip.iter().any(|k| Path::new(k) == p) }

pub fn is_on(c: &Cat, e: &Entry, skip: &[String]) -> bool {
    let p = e.path.as_path();
    !e.busy && !custom::is_skipped(p, skip) && (!by_hand(c, e) || c.picks.contains(p) || around(c, p) && c.may_pick(p))
}

// only part of this folder: some ticked in it, or some kept in a ticked one
pub fn partly(c: &Cat, e: &Entry, skip: &[String]) -> bool {
    if !e.dir { return false; }
    if is_on(c, e, skip) { skip.iter().any(|k| Path::new(k) != e.path && Path::new(k).starts_with(&e.path)) }
    else { by_hand(c, e) && c.picks.iter().any(|q| *q != e.path && q.starts_with(&e.path)) }
}

// Its folder is ticked and this one shouldn't go: the folder's tick becomes ticks on everything else listed in it. Files
// that turn up in there later are not ticked. None: it can't be done (nothing around it is picked, or too much to list).
fn without(c: &Cat, p: &Path, kids: &Kids) -> Option<HashSet<PathBuf>> {
    let mut picks = c.picks.clone();
    let (mut at, mut n) = (p.to_path_buf(), 0);
    loop {
        let up = at.parent()?.to_path_buf();
        let all = kids.get(&up)?;
        n += all.len();
        if n > 2000 { return None; }
        for k in all { if k.path != at { picks.insert(k.path.clone()); } }
        if picks.remove(&up) { return Some(picks); }
        at = up;
    }
}

pub fn locked(c: &Cat, e: &Entry, skip: &[String], kids: &Kids, tops: &HashMap<PathBuf, SystemTime>) -> bool {
    if c.admin || e.busy { return true; }
    if exactly(skip, &e.path) { return by_hand(c, e) && around(c, &e.path) && without(c, &e.path, kids).is_none(); }
    if custom::is_skipped(&e.path, skip) { return true; }   // the folder around it decides
    if !by_hand(c, e) { return age_of(c, e, tops) == 0; }         // so does the age
    around(c, &e.path) && without(c, &e.path, kids).is_none()
}

#[derive(PartialEq, Debug)]
pub enum Did { Nothing, Kept, Picked }

// A click on a row's box.
pub fn click(c: &mut Cat, e: &Entry, kids: &Kids, tops: &HashMap<PathBuf, SystemTime>) -> Did {
    let skip = custom::skip();
    if locked(c, e, &skip, kids, tops) { return Did::Nothing; }
    let p = &e.path;
    let name = p.to_string_lossy().to_string();
    if exactly(&skip, p) {   // you kept it: this only stops keeping it, and never picks it in the same go
        if by_hand(c, e) && around(c, p) { match without(c, p, kids) { Some(x) => c.picks = x, None => return Did::Nothing } }
        custom::set_skipped(&name, false);
        return Did::Kept;
    }
    if !by_hand(c, e) { custom::set_skipped(&name, true); return Did::Kept; }   // unticked in a ticked item: always keep it
    if around(c, p) { match without(c, p, kids) { Some(x) => c.picks = x, None => return Did::Nothing } }
    else if !c.picks.remove(p) {
        c.picks.retain(|q| !q.starts_with(p));   // now covered by the folder
        c.picks.insert(p.clone());
    }
    Did::Picked
}

// ---- what a row says ----

pub struct Face { pub title: String, pub sub: String, pub size: String, pub dim: bool, pub warn: bool }

const DOT: &str = "  \u{00B7}  ";

fn size_words(b: Option<u64>) -> String {
    match b { None => "...".into(), Some(0) => "empty".into(), Some(b) if b < 1024 => "under 1 KB".into(), Some(b) => fmt(b) }
}

// fits: is this text short enough for its line?
pub fn face(c: &Cat, e: &Entry, group: u8, nested: bool, skip: &[String], tops: &HashMap<PathBuf, SystemTime>, fits: &dyn Fn(&str) -> bool) -> Face {
    let kept = custom::is_skipped(&e.path, skip);
    let aged = age_of(c, e, tops);
    let is_whole = whole(c);
    let yours = is_whole && by_hand(c, e);   // your own, in a ticked item
    let too_new = is_whole && !yours && !kept && aged == 0;
    let newer = !is_whole && !kept && aged == 0;
    let age = engine::fmt_age(c.age_minutes);
    let some = e.dir && !yours && cutoff(c).is_some() && c.kind == Kind::Contents && e.old > 0 && e.size.map(|s| e.old < s).unwrap_or(false) && !kept;   // part of it is new
    let size = if e.denied { "unknown".to_string() } else { size_words(if some && is_whole { Some(e.old) } else { e.size }) };
    let mut title = e.title.clone();
    let mut about = if e.dir { e.holds.clone() } else { None };
    let mut as_is = false;   // a file name keeps its own letters
    if let Some(k) = c.names.get(&e.name) {
        let (t, a) = match k.split_once('|') { Some((t, a)) => (t, Some(a.to_string())), None => (k.as_str(), None) };
        title = Some(t.to_string());
        if e.dir { about = a.or(about); } else { about = Some(match a { Some(a) => format!("{}{}{}", e.name, DOT, a), None => e.name.clone() }); as_is = true; }
    } else if title.is_none() && !nested {
        if let Some(t) = c.title_for(&e.name) {   // the real name stays, just below
            title = Some(t);
            let docs = e.holds.as_ref().map(|h| h.to_lowercase().contains("documents")).unwrap_or(false);
            about = Some(format!("{}{}", e.name, if docs { format!("{}has documents", DOT) } else { String::new() }));
            as_is = true;
        }
    }
    let flag = if e.busy { Some("In use, stays".to_string()) } else if kept { if group != 2 { Some("Unticked by you".to_string()) } else { None } }
        else if newer && (group == 0 || nested) { Some(format!("Newer than {}", age)) }
        else if too_new && (group == 0 || nested) { Some(if mine(c, e) { "may be yours, stays" } else { "too new, stays" }.to_string()) }
        else if yours && !e.recent && group == 0 && !is_on(c, e, skip) { Some("may be yours, stays".to_string()) } else { None };
    let part = if !some { None } else if is_whole { Some(format!("of {}, newer files stay", size_words(e.size))) } else { Some("includes newer files".to_string()) };
    let when = e.newest.map(|t| format!("changed {}", engine::ago(t)));
    let mut sub = [flag, e.place.clone(), about, part, when].into_iter().flatten().filter(|x| !x.is_empty()).collect::<Vec<_>>().join(DOT);
    if !as_is && (e.busy || kept || e.place.as_deref().map(|p| p.starts_with("folder ")).unwrap_or(true)) { sub = capital(&sub); }   // a project keeps its own letters
    // too long: the technical name gives way, never the date
    let n: Vec<char> = e.name.chars().collect();
    if n.len() > 24 && sub.contains(&e.name) && !fits(&sub) {
        let short = format!("{}\u{2026}{}", n[..12].iter().collect::<String>(), n[n.len() - 7..].iter().collect::<String>());
        sub = sub.replace(&e.name, &short);
    }
    Face { title: title.unwrap_or_else(|| e.name.clone()), sub, size, dim: kept || too_new || e.busy, warn: newer && group != 1 }
}
