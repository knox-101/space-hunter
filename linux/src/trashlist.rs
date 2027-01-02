// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// What's in the Trash, to look at only: each thing's name, where it was, when it was deleted and its size.

use crate::engine;
use gtk::glib;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

#[derive(Clone)]
pub struct Item { pub name: String, pub from: Option<PathBuf>, pub size: u64, pub deleted: Option<SystemTime>, pub dir: bool }

// Path=/home/ann/My%20file.txt
// "2 Jan", on this computer's clock
pub fn day(t: std::time::SystemTime) -> String {
    let s = t.duration_since(std::time::SystemTime::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0);
    gtk::glib::DateTime::from_unix_local(s).ok().and_then(|d| d.format("%-d %b").ok()).map(|s| s.to_string()).unwrap_or_default()
}

pub fn bytes(s: &str) -> Vec<u8> {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        let hex = if b[i] == b'%' { b.get(i + 1..i + 3).and_then(|h| std::str::from_utf8(h).ok()).and_then(|h| u8::from_str_radix(h, 16).ok()) } else { None };
        match hex { Some(h) => { out.push(h); i += 3; } None => { out.push(b[i]); i += 1; } }
    }
    out
}
fn percent(s: &str) -> String { String::from_utf8_lossy(&bytes(s)).into_owned() }

// DeletionDate=2026-07-28T14:05:09, in this PC's own time
fn date(s: &str) -> Option<SystemTime> {
    let n: Vec<i32> = s.trim().split(|c: char| !c.is_ascii_digit()).filter(|x| !x.is_empty()).filter_map(|x| x.parse().ok()).collect();
    if n.len() < 6 { return None; }
    let d = glib::DateTime::from_local(n[0], n[1], n[2], n[3], n[4], n[5] as f64).ok()?;
    Some(SystemTime::UNIX_EPOCH + Duration::from_secs(d.to_unix().max(0) as u64))
}

fn size(p: &Path, m: &fs::Metadata) -> u64 {
    if !m.is_dir() { return engine::size_of(m); }
    let mut sum = 0;
    engine::walk(p, &Default::default(), &[], &mut |_, m| sum += engine::size_of(m));
    sum
}

// The Trash's folder (with its "files" and "info" inside), biggest first. None: it couldn't be read.
pub fn read(dir: &Path) -> Option<Vec<Item>> {
    let files = dir.join("files");
    let rd = match fs::read_dir(&files) { Ok(r) => r, Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Some(vec![]), Err(_) => return None };
    let mut v = Vec::new();
    for e in rd.flatten() {
        let p = e.path();
        let m = match fs::symlink_metadata(&p) { Ok(m) => m, Err(_) => continue };
        let file = e.file_name().to_string_lossy().to_string();
        let info = fs::read_to_string(dir.join("info").join(format!("{}.trashinfo", file))).unwrap_or_default();
        let field = |k: &str| info.lines().find_map(|l| l.strip_prefix(k)).map(|x| x.to_string());
        let was = field("Path=").map(|x| PathBuf::from(percent(&x)));
        v.push(Item {
            name: was.as_ref().and_then(|w| w.file_name()).map(|n| n.to_string_lossy().to_string()).unwrap_or(file),
            from: was.as_ref().and_then(|w| w.parent()).filter(|w| w.is_absolute()).map(|w| w.to_path_buf()),
            size: size(&p, &m), deleted: field("DeletionDate=").and_then(|x| date(&x)), dir: m.is_dir(),
        });
    }
    v.sort_by(|a, b| b.size.cmp(&a.size).then_with(|| a.name.cmp(&b.name)));
    Some(v)
}

// "Folder · from ~/Projects · deleted 3 days ago"; a long place gives way (len), never the date
pub fn sub(i: &Item, len: usize) -> String {
    let mut p: Vec<String> = Vec::new();
    if i.dir { p.push("Folder".into()); }
    if let Some(f) = &i.from { p.push(format!("from {}", engine::mid_path(f, len))); }
    if let Some(d) = i.deleted { p.push(format!("deleted {}", engine::ago(d))); }
    capital(&p.join("  \u{00B7}  "))
}

pub fn capital(s: &str) -> String {
    let mut c = s.chars();
    match c.next() { Some(f) => f.to_uppercase().collect::<String>() + c.as_str(), None => String::new() }
}
