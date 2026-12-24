// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// AI chat files, sorted by what you'd lose, under the names you know the chats by. Read on this PC only; nothing is sent.

use crate::engine::{self, custom, keep, moved, Cat};
use std::collections::HashMap;
use std::fs;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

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
    pub old: u64,                // bytes old enough to go
    pub used: SystemTime,
}

// a whole pile, as a pick
pub fn token(p: Pile) -> PathBuf { PathBuf::from(match p { Pile::Helpers => "group:Helpers", Pile::Extras => "group:Extras", Pile::Chats => "group:Chats" }) }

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
pub fn picked(path: &Path, picks: &[PathBuf]) -> bool {
    let t = token(of(path));
    picks.iter().any(|q| *q == t || q.is_absolute() && path.starts_with(q))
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
    if n.is_empty() { c.name.clone() } else { format!("AI chats: {}", n.join(", ")) }
}

pub fn pick_short(c: &Cat) -> String {
    if c.picks.iter().all(|p| *p == token(Pile::Helpers) || *p == token(Pile::Extras) || is_helpers(p)) { "Your chats stay".into() } else { c.short.clone() }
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

// Every row that has something old enough to go, biggest first, and how many chats were used too recently to be touched.
pub fn read(c: &Cat, stop: &dyn Fn() -> bool) -> (Vec<Row>, usize) {
    let cutoff = SystemTime::now() - Duration::from_secs(c.age_minutes as u64 * 60);
    let mut rows: HashMap<(Pile, PathBuf), Row> = HashMap::new();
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
            let name = rel[rel.len() - 1].clone();
            let (id, path) = if is_codex(p) { (ids(&name).first().cloned().unwrap_or(name), Some(p.to_path_buf())) }
                else if root.ends_with("file-history") { (rel[0].clone(), None) }
                else {
                    let id = rel.get(1).unwrap_or(&rel[0]);
                    let id = id.strip_suffix(".jsonl").unwrap_or(id).to_string();
                    let path = match pile { Pile::Chats => Some(p.to_path_buf()), Pile::Helpers if rel.len() > 2 => Some(root.join(&rel[0]).join(&rel[1]).join("subagents")), _ => None };
                    (id, path)
                };
            let used = engine::age_time(m);
            if pile == Pile::Chats { mains.insert(id.clone(), (p.to_path_buf(), used)); }
            if keep::is_kept(p, &kept) || is_name_of_live_chat(p) || pile == Pile::Extras && custom::is_skipped(p, &skip) { return; }
            let key = (pile, path.clone().unwrap_or_else(|| PathBuf::from(&id)));
            let r = rows.entry(key).or_insert_with(|| Row { pile, id, path, main: None, title: None, place: None, old: 0, used: SystemTime::UNIX_EPOCH });
            if used < cutoff { r.old += engine::size_of(m); }
            if used > r.used { r.used = used; }
        });
    }
    let live = mains.values().filter(|m| m.1 >= cutoff).count();
    let mut v: Vec<Row> = rows.into_values().filter(|r| r.old > 0).collect();
    for r in v.iter_mut() { if let Some((p, used)) = mains.get(&r.id) { r.main = Some(p.clone()); r.used = *used; } }
    v.sort_by(|a, b| b.old.cmp(&a.old).then_with(|| a.id.cmp(&b.id)));
    (v, live)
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
            r.title = Some(if r.pile == Pile::Chats { "Unnamed chat" } else { "A chat that's already gone" }.into());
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
