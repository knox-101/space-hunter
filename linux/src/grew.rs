// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// What grew in a place since the Storage map last measured it. Only said inside the map, never as an alert. The sizes of
// the big folders are kept in Space Hunter's own folder on this PC; "Forget" on the map's line erases them.

use crate::storage::Node;
use gtk::glib;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

const SMALL: u64 = 200 << 20;   // folders under 200 MB aren't noted
const WORTH: i64 = 1 << 30;     // growth under 1 GB isn't said

#[derive(Clone, Debug)]
pub struct Growth { pub path: PathBuf, pub name: String, pub more: u64 }

#[derive(Clone, Copy)]
struct Was { size: u64, denied: bool }

fn dir() -> PathBuf { glib::user_data_dir().join("space-hunter").join("map") }

// The same place measured the same way: a scan run as root sees more, so the two are never compared.
fn key(root: &Path) -> String {
    let mut s = String::new();
    for b in root.as_os_str().as_bytes() { if b.is_ascii_alphanumeric() { s.push(*b as char); } else { s.push_str(&format!("-{:02x}", b)); } }
    format!("{}-{}", s, if crate::engine::is_root() { "root" } else { "user" })
}

fn stamp(f: &Path) -> Option<u64> { f.file_stem()?.to_string_lossy().rsplit_once('_')?.1.parse().ok() }

// a folder's name on one line of the note: nothing in it may end the line
fn plain(p: &Path) -> Option<String> { let s = p.to_str()?; if s.contains('\n') || s.contains('\r') { None } else { Some(s.to_string()) } }

// Compares a finished scan with the last one from an earlier day, then notes this one. None: nothing to compare with.
pub fn done(root: &Node) -> Option<(SystemTime, Vec<Growth>)> { at(root, SystemTime::now()) }

pub fn at(root: &Node, now: SystemTime) -> Option<(SystemTime, Vec<Growth>)> {
    let now = now.duration_since(SystemTime::UNIX_EPOCH).ok()?.as_secs();
    let d = dir();
    let head = format!("{}_", key(&root.path));
    let mut saved: Vec<(u64, PathBuf)> = fs::read_dir(&d).map(|rd| rd.flatten().map(|e| e.path())
        .filter(|p| p.file_stem().and_then(|n| n.to_str()).and_then(|n| n.strip_prefix(&head)).map(|r| !r.is_empty() && r.bytes().all(|b| b.is_ascii_digit())).unwrap_or(false))
        .filter_map(|p| Some((stamp(&p)?, p))).collect()).unwrap_or_default();
    saved.sort();
    saved.reverse();
    let day = 20 * 3600;
    let mut found = None;
    if let Some((t, f)) = saved.iter().find(|s| s.0 + day <= now) {
        let mut was: HashMap<PathBuf, Was> = HashMap::new();
        for l in fs::read_to_string(f).unwrap_or_default().lines() {
            let p: Vec<&str> = l.splitn(3, '|').collect();
            if p.len() == 3 { if let Ok(size) = p[0].parse() { was.insert(PathBuf::from(p[2]), Was { size, denied: p[1] == "1" }); } }
        }
        if !was.is_empty() { found = Some((SystemTime::UNIX_EPOCH + Duration::from_secs(*t), compare(root, &was))); }
    }
    if saved.first().map(|s| s.0 + day <= now).unwrap_or(true) {
        let mut text = String::new();
        each(root, &mut |n| if let Some(p) = plain(&n.path) { text.push_str(&format!("{}|{}|{}\n", n.size, if n.denied { 1 } else { 0 }, p)); });
        let _ = fs::create_dir_all(&d);
        if !text.is_empty() && fs::write(d.join(format!("{}{}.txt", head, now)), text).is_ok() { for s in saved.iter().skip(2) { let _ = fs::remove_file(&s.1); } }
    }
    found
}

pub fn forget() { let _ = fs::remove_dir_all(dir()); }

fn each<'a>(n: &'a Node, what: &mut dyn FnMut(&'a Node)) {
    if n.size < SMALL { return; }
    what(n);
    for k in &n.kids { each(k, what); }
}

fn compare(root: &Node, was: &HashMap<PathBuf, Was>) -> Vec<Growth> {
    // folders that were there and aren't any more: a new one of the same size is that one, moved or renamed
    let mut here: HashSet<&Path> = HashSet::new();
    each(root, &mut |n| { here.insert(n.path.as_path()); });
    let mut gone: Vec<(&PathBuf, u64)> = was.iter().filter(|w| !here.contains(w.0.as_path())).map(|w| (w.0, w.1.size)).collect();
    gone.sort_by(|a, b| a.0.components().count().cmp(&b.0.components().count()).then_with(|| a.0.cmp(b.0)));
    let mut moved: Vec<(PathBuf, PathBuf, u64)> = Vec::new();   // from, to, size
    fn same(n: &Node, was: &HashMap<PathBuf, Was>, gone: &mut Vec<(&PathBuf, u64)>, moved: &mut Vec<(PathBuf, PathBuf, u64)>) {
        if !was.contains_key(&n.path) {
            if let Some(i) = gone.iter().position(|w| w.1.abs_diff(n.size) <= n.size.max(w.1) / 50) {
                let from = gone[i].0.clone();
                gone.retain(|w| !w.0.starts_with(&from));
                moved.push((from, n.path.clone(), n.size));
                return;
            }
        }
        for k in &n.kids { if k.size >= SMALL { same(k, was, gone, moved); } }
    }
    same(root, was, &mut gone, &mut moved);
    let mut grown: HashMap<&Path, i64> = HashMap::new();
    each(root, &mut |n| {
        let w = was.get(&n.path);
        let mut g = n.size as i64 - w.map(|w| w.size as i64).unwrap_or(0);
        for (from, to, size) in &moved {
            if to.starts_with(&n.path) || n.path.starts_with(to) { g -= n.size.min(*size) as i64; }
            if from.starts_with(&n.path) { g += *size as i64; }
        }
        if w.map(|w| w.denied != n.denied).unwrap_or(false) { g = 0; }   // one of the two scans couldn't look inside
        grown.insert(n.path.as_path(), g);
    });
    let mut list = Vec::new();
    pick(root, true, &grown, &mut list);
    list.sort_by(|a, b| b.more.cmp(&a.more));
    list.truncate(3);
    list
}

// The folder that says it best: down to the one that holds most of the growth, never a folder and the one inside it.
fn pick(n: &Node, top: bool, grown: &HashMap<&Path, i64>, into: &mut Vec<Growth>) {
    let of = |k: &Node| grown.get(k.path.as_path()).copied().unwrap_or(0);
    let kids: Vec<&Node> = n.kids.iter().filter(|k| of(k) >= WORTH).collect();
    let g = of(n);
    let in_kids: i64 = kids.iter().map(|k| of(k)).sum();
    if !top && g >= WORTH && (in_kids as f64) < g as f64 * 0.7 { into.push(Growth { path: n.path.clone(), name: short(n), more: g as u64 }); return; }
    for k in kids { pick(k, false, grown, into); }
}

fn short(n: &Node) -> String {
    if n.path.ends_with("Trash/files") || n.path.ends_with("share/Trash") { return "Trash".into(); }
    if n.name.chars().count() > 26 { format!("{}\u{2026}", n.name.chars().take(24).collect::<String>()) } else { n.name.clone() }
}
