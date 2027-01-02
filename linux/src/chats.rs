// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// AI chat files, sorted by what you'd lose, under the names you know the chats by. Read on this PC only; nothing is sent.

use crate::engine::{self, custom, keep, moved, Cat};
use std::collections::{HashMap, HashSet};
use std::ffi::OsString;
use std::fs;
use std::io::{Read, Seek, SeekFrom};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime};

pub const BUSY_MINUTES: u64 = 60;   // used this recently, a chat and its files are left alone whatever is ticked

// A helper agent's log, an extra (undo points, saved results), or the chat itself.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum Pile { Helpers, Extras, Chats }

#[derive(Clone)]
pub struct Row {
    pub pile: Pile,
    pub id: String,
    pub path: Option<PathBuf>,   // what a tick or an always-keep is set on (None: shown only)
    pub main: Option<PathBuf>,   // the chat's own file, where its name is
    pub title: Option<String>,
    pub place: Option<String>,
    pub old: u64,                // what a tick on this row frees
    pub new: bool,               // newer than the age, so only a tick of its own takes it
    pub busy: bool,              // used in the last hour, so it stays
    pub used: SystemTime,
}

// a whole pile, as a pick
pub fn token(p: Pile) -> PathBuf { PathBuf::from(match p { Pile::Helpers => "group:Helpers", Pile::Extras => "group:Extras", Pile::Chats => "group:Chats" }) }
// A pick starting with "new:" takes what is newer than the age; any other takes only what is older.
pub fn as_new(p: &Path) -> PathBuf { let mut s = OsString::from("new:"); s.push(p); PathBuf::from(s) }
pub fn token_of(p: Pile, fresh: bool) -> PathBuf { if fresh { as_new(&token(p)) } else { token(p) } }
pub fn is_new(q: &Path) -> bool { q.as_os_str().as_bytes().starts_with(b"new:") }
fn bare(q: &Path) -> PathBuf { if is_new(q) { PathBuf::from(OsString::from_vec(q.as_os_str().as_bytes()[4..].to_vec())) } else { q.to_path_buf() } }

pub fn hour_ago() -> SystemTime { SystemTime::now() - Duration::from_secs(BUSY_MINUTES * 60) }
fn written_since(m: &fs::Metadata, since: SystemTime) -> bool { m.modified().map(|t| t > since).unwrap_or(true) }

fn is_codex(p: &Path) -> bool { p.to_string_lossy().contains("/.codex/") || moved::holds("CODEX", p) }

pub fn of(path: &Path) -> Pile {
    if is_codex(path) { return Pile::Chats; }
    let s = path.to_string_lossy();
    let rel = match s.split_once("/.claude/projects/") {
        Some((_, r)) => r.to_string(),
        None => match moved::of("CLAUDE").and_then(|d| path.strip_prefix(d.join("projects")).ok().map(|r| r.to_string_lossy().to_string())) {
            Some(r) => r,
            None => return Pile::Extras,   // file-history: undo points
        },
    };
    if rel.contains("/subagents/") { return Pile::Helpers; }
    if rel.split('/').count() == 2 && rel.ends_with(".jsonl") { Pile::Chats } else { Pile::Extras }
}

// A chat's name file stays for as long as its chat does.
pub fn is_name_of_live_chat(p: &Path) -> bool {
    if p.file_name().map(|n| n != "custom-title.json").unwrap_or(true) { return false; }
    match p.parent() { Some(d) => PathBuf::from(format!("{}.jsonl", d.display())).exists(), None => false }
}

// Is this file covered by what was picked: its whole pile, or the row it belongs to?
pub fn picked(path: &Path, picks: &[PathBuf], fresh: bool) -> bool {
    let t = token(of(path));
    picks.iter().filter(|q| is_new(q) == fresh).map(|q| bare(q)).any(|q| q == t || q.is_absolute() && path.starts_with(&q))
}

fn is_helpers(p: &Path) -> bool { p.file_name().map(|n| n == "subagents").unwrap_or(false) }

pub fn pick_name(c: &Cat) -> String {
    let mut n: Vec<String> = Vec::new();
    let logs = c.picks.iter().filter(|p| p.is_absolute() && is_helpers(p)).count();
    if c.picks.contains(&token(Pile::Helpers)) { n.push("AI helpers' logs".into()); }
    else if logs > 0 { n.push(format!("AI helpers' logs from {} chat{}", logs, if logs == 1 { "" } else { "s" })); }
    if c.picks.contains(&token(Pile::Extras)) { n.push("undo history and saved results".into()); }
    if c.picks.contains(&token(Pile::Chats)) { n.push("old chats".into()); }
    let single = c.picks.iter().filter(|p| p.is_absolute() && !is_helpers(p)).count();
    if single > 0 { n.push(format!("{} picked chat{}", single, if single == 1 { "" } else { "s" })); }
    let fresh: Vec<PathBuf> = c.picks.iter().filter(|q| is_new(q)).map(|q| bare(q)).collect();
    if fresh.contains(&token(Pile::Chats)) { n.push("recent chats".into()); }
    if fresh.contains(&token(Pile::Helpers)) { n.push("AI helpers' logs from recent chats".into()); }
    if fresh.contains(&token(Pile::Extras)) { n.push("recent undo history and saved results".into()); }
    let logs = fresh.iter().filter(|p| p.is_absolute() && is_helpers(p)).count();
    if logs > 0 { n.push(format!("AI helpers' logs from {} recent chat{}", logs, if logs == 1 { "" } else { "s" })); }
    let single = fresh.iter().filter(|p| p.is_absolute() && !is_helpers(p)).count();
    if single > 0 { n.push(format!("{} picked recent chat{}", single, if single == 1 { "" } else { "s" })); }
    if n.is_empty() { c.name.clone() } else { format!("AI chats: {}", n.join(", ")) }
}

pub fn pick_short(c: &Cat) -> String {
    if c.picks.iter().map(|p| bare(p)).all(|p| p == token(Pile::Helpers) || p == token(Pile::Extras) || is_helpers(&p)) { "Your chats stay".into() } else { c.short.clone() }
}

// the chat ids in a Codex file's name, last first
fn ids(name: &str) -> Vec<String> {
    let b = name.as_bytes();
    let mut v = Vec::new();
    let mut i = 0;
    while i + 36 <= b.len() {
        let hit = b[i..i + 36].iter().enumerate().all(|(k, c)| if matches!(k, 8 | 13 | 18 | 23) { *c == b'-' } else { c.is_ascii_hexdigit() });
        if hit { v.push(String::from_utf8_lossy(&b[i..i + 36]).to_lowercase()); i += 36; } else { i += 1; }
    }
    v.reverse();
    v
}

// Which chat a file belongs to.
pub fn id_of(root: &Path, path: &Path) -> String {
    let rel: Vec<String> = path.strip_prefix(root).map(|r| r.iter().map(|x| x.to_string_lossy().to_string()).collect()).unwrap_or_default();
    let last = match rel.last() { Some(l) => l.clone(), None => return String::new() };
    if is_codex(path) { return ids(&last).first().cloned().unwrap_or(last); }
    if root.ends_with("file-history") { return rel[0].clone(); }
    let id = rel.get(1).unwrap_or(&rel[0]);
    id.strip_suffix(".jsonl").unwrap_or(id).to_string()
}

// The chats with anything changed in the last hour: one that's working writes all the time.
pub fn busy_ids(c: &Cat) -> HashSet<String> {
    let mut busy = HashSet::new();
    let since = hour_ago();
    for root in c.usable_roots() { engine::walk(&root, &c.exclude, &[], &mut |p, m| if written_since(m, since) { busy.insert(id_of(&root, p)); }); }
    busy
}

// Every row, biggest first: what is older than the age, and what is newer as rows of its own.
pub fn read(c: &Cat, stop: &dyn Fn() -> bool) -> Vec<Row> {
    let since = hour_ago();
    let mut busy: HashSet<String> = HashSet::new();
    let cutoff = SystemTime::now() - Duration::from_secs(c.age_minutes as u64 * 60);
    let mut rows: HashMap<(Pile, bool, PathBuf), Row> = HashMap::new();
    let mut mains: HashMap<String, (PathBuf, SystemTime)> = HashMap::new();
    let mut kept = keep::all();
    kept.extend(keep::builtin());
    let skip = custom::skip();
    for root in c.usable_roots() {
        if keep::is_kept(&root, &kept) { continue; }
        engine::walk(&root, &c.exclude, &kept, &mut |p: &Path, m: &fs::Metadata| {
            if stop() { return; }
            let rel: Vec<String> = match p.strip_prefix(&root) { Ok(r) => r.iter().map(|x| x.to_string_lossy().to_string()).collect(), Err(_) => return };
            if rel.is_empty() { return; }
            let pile = of(p);
            let id = id_of(&root, p);
            let path = match pile { Pile::Chats => Some(p.to_path_buf()), Pile::Helpers if rel.len() > 2 => Some(root.join(&rel[0]).join(&rel[1]).join("subagents")), _ => None };
            let used = engine::age_time(m);
            if written_since(m, since) { busy.insert(id.clone()); }
            if pile == Pile::Chats { mains.insert(id.clone(), (p.to_path_buf(), used)); }
            if keep::is_kept(p, &kept) || is_name_of_live_chat(p) || pile == Pile::Extras && custom::is_skipped(p, &skip) { return; }
            let new = used >= cutoff;
            let key = (pile, new, path.clone().unwrap_or_else(|| PathBuf::from(&id)));
            let r = rows.entry(key).or_insert_with(|| Row { pile, id, path, main: None, title: None, place: None, old: 0, new, busy: false, used: SystemTime::UNIX_EPOCH });
            r.old += engine::size_of(m);
            if used > r.used { r.used = used; }
        });
    }
    let mut v: Vec<Row> = rows.into_values().filter(|r| r.old > 0).collect();
    for r in v.iter_mut() { r.busy = busy.contains(&r.id); if let Some((p, used)) = mains.get(&r.id) { r.main = Some(p.clone()); r.used = *used; } }
    v.sort_by(|a, b| b.old.cmp(&a.old).then_with(|| a.id.cmp(&b.id)));
    v
}

// ---- a chat's working folder (in /tmp, say), by the chat's own code in its name ----

// A chat is read again only once it has changed. users: the one chat a numbered folder is named for; workers: every chat
// that worked in it.
#[derive(Default)]
struct Work { at: Option<Instant>, mains: HashMap<String, PathBuf>, users: HashMap<String, PathBuf>, workers: HashMap<String, Vec<PathBuf>>, counted: bool, read: HashMap<PathBuf, (SystemTime, HashMap<String, u32>)> }
static WORK: Mutex<Option<Work>> = Mutex::new(None);

pub fn forget() { if let Ok(mut w) = WORK.lock() { *w = None; } }

fn chat_homes() -> Vec<PathBuf> { let mut v = vec![engine::home().join(".claude")]; v.extend(moved::of("CLAUDE")); v }

fn with_work<T>(numbers: bool, f: impl FnOnce(&Work) -> T) -> T {
    let mut held = WORK.lock().unwrap_or_else(|e| e.into_inner());
    let w = held.get_or_insert_with(Work::default);
    if w.at.map(|t| t.elapsed() > Duration::from_secs(60)).unwrap_or(true) {
        w.mains.clear();
        for h in chat_homes() {
            for d in engine::dirs(&h.join("projects")) {
                for e in fs::read_dir(&d).into_iter().flatten().flatten() {
                    let p = e.path();
                    if p.extension().map(|x| x == "jsonl").unwrap_or(false) { if let Some(s) = p.file_stem() { w.mains.insert(s.to_string_lossy().to_lowercase(), p.clone()); } }
                }
            }
        }
        w.at = Some(Instant::now());
        w.counted = false;
    }
    if numbers && !w.counted { count(w); w.counted = true; }
    f(w)
}

// Some working folders carry only a number. A chat is named for one only when it alone has worked in it, more than once: a
// wrong name beside a tick box is worse than none.
fn count(w: &mut Work) {
    let mut by: HashMap<String, Vec<(PathBuf, u32)>> = HashMap::new();
    let since = SystemTime::now() - Duration::from_secs(60 * 86400);
    let files: Vec<PathBuf> = w.mains.values().cloned().collect();
    for p in files {
        let m = match fs::metadata(&p) { Ok(m) => m, Err(_) => continue };
        let at = match m.modified() { Ok(t) if t > since => t, _ => continue };
        if w.read.get(&p).map(|r| r.0 != at).unwrap_or(true) {
            let mut n: HashMap<String, u32> = HashMap::new();
            if let Ok(mut f) = fs::File::open(&p) {
                let text = if m.len() < 3 << 20 { part(&mut f, 0, 3 << 20) } else { let a = part(&mut f, 0, 512 * 1024); a + "\n" + &part(&mut f, m.len() - (2 << 20), 2 << 20) };
                for l in text.lines().filter(|l| l.contains("\"type\":\"tool_use\"")) { for k in numbers_in(l) { *n.entry(k).or_default() += 1; } }
            }
            w.read.insert(p.clone(), (at, n));
        }
        if let Some((_, n)) = w.read.get(&p) { for (k, c) in n { by.entry(k.clone()).or_default().push((p.clone(), *c)); } }
    }
    w.users = by.iter().filter(|b| b.1.len() == 1 && b.1[0].1 > 1).map(|b| (b.0.clone(), b.1[0].0.clone())).collect();
    w.workers = by.into_iter().map(|(k, v)| (k, v.into_iter().map(|x| x.0).collect())).collect();
}

// every 123456 in ".../claude/s/123456/scratchpad", each once
fn numbers_in(line: &str) -> HashSet<String> {
    let mut v = HashSet::new();
    let slashes = |s: &str| -> Option<usize> { let n = s.bytes().take_while(|b| *b == b'/' || *b == b'\\').count(); if n > 0 { Some(n) } else { None } };
    for (i, _) in line.match_indices("claude") {
        let s = line[i + 6..].trim_start_matches(|c: char| c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.');   // claude, or claude-1000
        let s = match slashes(s) { Some(n) => &s[n..], None => continue };
        let s = match s.strip_prefix('s') { Some(s) => s, None => continue };
        let s = match slashes(s) { Some(n) => &s[n..], None => continue };
        let n = s.bytes().take_while(|b| b.is_ascii_digit()).count();
        if n < 6 { continue; }
        if let Some(k) = slashes(&s[n..]) { if s[n + k..].starts_with("scratchpad") { v.insert(s[..n].to_string()); } }
    }
    v
}

fn file_name(p: &Path) -> String { p.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default() }
fn is_number(s: &str) -> bool { s.len() >= 6 && s.bytes().all(|b| b.is_ascii_digit()) }
fn is_numbered(folder: &Path) -> bool { is_number(&file_name(folder)) && folder.parent().filter(|p| p.ends_with("s")).and_then(|p| p.parent()).map(|p| file_name(p).starts_with("claude")).unwrap_or(false) }

fn main_of_work(folder: &Path) -> Option<PathBuf> {
    let name = file_name(folder);
    if let Some(id) = ids(&name).last() { return with_work(false, |w| w.mains.get(id).cloned()); }
    if is_numbered(folder) { with_work(true, |w| w.users.get(&name).cloned()) } else { None }
}

// the newest chat opened in this very folder
fn newest_in(folder: &Path) -> Option<PathBuf> {
    let name: String = folder.to_string_lossy().chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
    chat_homes().iter().flat_map(|h| fs::read_dir(h.join("projects").join(&name)).into_iter().flatten().flatten()).map(|e| e.path())
        .filter(|p| p.extension().map(|x| x == "jsonl").unwrap_or(false))
        .max_by_key(|p| fs::metadata(p).and_then(|m| m.modified()).unwrap_or(SystemTime::UNIX_EPOCH))
}

// Used in the last hour by any chat that worked in it: the named one, every other, or the newest one opened in that folder.
pub fn chat_busy(folder: &Path) -> bool {
    let since = hour_ago();
    let mut l: Vec<PathBuf> = main_of_work(folder).into_iter().chain(newest_in(folder)).collect();
    if is_numbered(folder) { l.extend(with_work(true, |w| w.workers.get(&file_name(folder)).cloned().unwrap_or_default())); }
    l.iter().any(|p| match fs::metadata(p) { Ok(m) => written_since(&m, since), Err(e) => e.kind() != std::io::ErrorKind::NotFound })   // can't tell: leave it alone
}

// Is somebody working in this folder? Its chat was used, or a file in it was written, in the last hour. A folder's own
// date says nothing: deleting one thing inside changes it.
pub fn folder_busy(folder: &Path) -> bool {
    if chat_busy(folder) { return true; }
    let since = hour_ago();
    let mut on = false;
    engine::walk(folder, &HashSet::new(), &[], &mut |_, m| on |= written_since(m, since));
    on
}

// Its chat's name, and the project folder that chat works in. None: not one chat's folder, so its own name stays.
pub fn title_of_work(folder: &Path) -> Option<(String, Option<String>)> {
    let name = file_name(folder);
    let whose = !ids(&name).is_empty();
    if let Some(n) = main_of_work(folder).and_then(|f| look(&f)) {
        let at = n.folder.map(|f| if f.contains("/scratch-workspaces/") { "No folder".to_string() } else { file_name(Path::new(&f)) }).filter(|f| !f.is_empty());
        return Some((n.title.unwrap_or_else(|| "Unnamed chat".into()), at));
    }
    let s = folder.to_string_lossy();
    if s.contains("/antigravity") { return if whose { Some(("Antigravity session".into(), None)) } else { None }; }
    if !s.contains("/claude") { return None; }
    let at = Some(format!("folder {}", if whose { name.chars().take(8).collect::<String>() } else if name.chars().count() > 14 { format!("{}\u{2026}", name.chars().take(12).collect::<String>()) } else { name.clone() }));
    if whose { Some(("Files from a deleted chat".into(), at)) } else if is_number(&name) { Some(("Files from a chat with no name".into(), at)) } else { None }
}

// ---- names, from the chat's own files ----

#[derive(Clone)]
struct Named { at: SystemTime, title: Option<String>, folder: Option<String> }
static KNOWN: Mutex<Option<HashMap<PathBuf, Named>>> = Mutex::new(None);

pub fn name(r: &mut Row, codex: &HashMap<String, String>) {
    if let Some(p) = r.path.as_ref().filter(|p| is_codex(p)) {
        let n = p.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
        r.title = Some(ids(&n).iter().find_map(|i| codex.get(i).cloned()).unwrap_or_else(|| "Unnamed Codex chat".into()));
        r.place = Some("Codex".into());
        return;
    }
    match r.main.as_ref().and_then(|m| look(m)) {
        Some(n) => {
            r.title = Some(n.title.unwrap_or_else(|| "Unnamed chat".into()));
            r.place = Some(n.folder.map(|f| engine::mid_path(Path::new(&f), 34)).unwrap_or_else(|| "Claude Code".into()));
        }
        None => {
            r.title = Some(if r.pile == Pile::Chats { "Unnamed chat" } else { "Files from a deleted chat" }.into());
            r.place = Some("Claude Code".into());
        }
    }
}

fn look(file: &Path) -> Option<Named> {
    let mut f = fs::File::open(file).ok()?;
    let m = f.metadata().ok()?;
    let at = m.modified().ok()?;
    if let Ok(k) = KNOWN.lock() { if let Some(n) = k.as_ref().and_then(|k| k.get(file)) { if n.at == at { return Some(n.clone()); } } }
    let head = part(&mut f, 0, 512 * 1024);
    let side = file.with_extension("").join("custom-title.json");
    let mut title = fs::read_to_string(side).ok().and_then(|t| last(&t, "customTitle"));
    if title.is_none() {
        let tail = part(&mut f, m.len().saturating_sub(1024 * 1024), 1024 * 1024);
        title = last(&tail, "customTitle").or_else(|| last(&head, "customTitle")).or_else(|| last(&tail, "aiTitle")).or_else(|| last(&head, "aiTitle"));
    }
    let title = title.or_else(|| first_words(&head));
    let folder = head.find("\"cwd\":").and_then(|i| json_text(&head[i + 6..]));
    let n = Named { at, title, folder };
    if let Ok(mut k) = KNOWN.lock() { k.get_or_insert_with(HashMap::new).insert(file.to_path_buf(), n.clone()); }
    Some(n)
}

fn part(f: &mut fs::File, from: u64, len: u64) -> String {
    let mut b = Vec::new();
    if f.seek(SeekFrom::Start(from)).is_ok() { let _ = f.take(len).read_to_end(&mut b); }
    String::from_utf8_lossy(&b).into_owned()
}

// the JSON text that starts here
fn json_text(s: &str) -> Option<String> {
    let s = s.trim_start();
    if !s.starts_with('"') { return None; }
    let mut esc = false;
    for (i, c) in s.char_indices().skip(1) {
        if esc { esc = false; } else if c == '\\' { esc = true; } else if c == '"' { return serde_json::from_str::<String>(&s[..=i]).ok(); }
    }
    None
}

// the last value a field was given
fn last(text: &str, field: &str) -> Option<String> {
    let key = format!("\"{}\":", field);
    let mut end = text.len();
    while let Some(i) = text[..end].rfind(&key) {
        if let Some(t) = json_text(&text[i + key.len()..]).and_then(|t| tidy(&t)) { return Some(t); }
        end = i;
    }
    None
}

fn tidy(s: &str) -> Option<String> {
    let t = s.split_whitespace().collect::<Vec<_>>().join(" ");
    if t.is_empty() { None } else if t.chars().count() > 90 { Some(format!("{}\u{2026}", t.chars().take(90).collect::<String>())) } else { Some(t) }
}

// A chat nobody named: the first thing you asked in it.
fn first_words(head: &str) -> Option<String> {
    for line in head.lines().take(200).filter(|l| l.contains("\"type\":\"user\"")) {
        let v: serde_json::Value = match serde_json::from_str(line) { Ok(v) => v, Err(_) => continue };
        let c = &v["message"]["content"];
        let t = match c.as_str() { Some(t) => Some(t), None => c.as_array().and_then(|a| a.iter().find_map(|p| p["text"].as_str())) };
        if let Some(t) = t.filter(|t| !t.trim_start().starts_with('<')).and_then(tidy) { return Some(t); }
    }
    None
}

pub fn codex_names() -> HashMap<String, String> {
    let f = moved::of("CODEX").unwrap_or_else(|| engine::home().join(".codex")).join("session_index.jsonl");
    let mut m = HashMap::new();
    for l in fs::read_to_string(f).unwrap_or_default().lines() {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(l) {
            if let (Some(id), Some(t)) = (v["id"].as_str(), v["thread_name"].as_str().and_then(tidy)) { m.insert(id.to_lowercase(), t); }
        }
    }
    m
}
