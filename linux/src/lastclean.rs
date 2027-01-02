// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// What the last clean put in the Trash, item by item, so one click puts it back, or frees the space of just that.
// The record names each item's own entry in the Trash. An entry is used only while it's still exactly the one recorded:
// what you restored, emptied or deleted yourself is never touched.

use crate::engine::{self, fmt, thousands};
use crate::trashlist;
use gtk::glib;
use std::collections::HashSet;
use std::ffi::{CString, OsString};
use std::fs;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

// info: its note in the Trash; to: where it was; real: the folder that was in, past any link; when: the note's own date
#[derive(Clone, Debug)]
pub struct Entry { pub info: PathBuf, pub to: PathBuf, real: PathBuf, when: String, pub size: u64 }

impl Entry {
    // the thing itself: Trash/info/name.trashinfo -> Trash/files/name
    fn data(&self) -> Option<PathBuf> {
        let name = self.info.file_name()?.as_bytes().strip_suffix(b".trashinfo")?.to_vec();
        if name.is_empty() || name == b"." || name == b".." { return None; }
        Some(self.info.parent()?.parent()?.join("files").join(OsString::from_vec(name)))
    }
}

#[derive(Default)]
struct Now { before: HashSet<PathBuf>, sent: HashSet<PathBuf>, got: Vec<Entry> }
static NOW: Mutex<Option<Now>> = Mutex::new(None);
static NOTED: AtomicBool = AtomicBool::new(false);
pub static BUSY: AtomicBool = AtomicBool::new(false);   // putting back or emptying right now

pub fn noted() -> bool { NOTED.load(Ordering::Relaxed) }   // the running clean's record is written
fn file() -> PathBuf { glib::user_data_dir().join("space-hunter").join("put-back.txt") }
fn real_dir(p: &Path) -> bool { fs::symlink_metadata(p).map(|m| m.is_dir()).unwrap_or(false) }

// Your own Trash, and the one on each other disk, with the folder its places are counted from.
fn trashes() -> Vec<(PathBuf, Option<PathBuf>)> {
    let mut v = vec![(glib::user_data_dir().join("Trash"), None)];
    let uid = unsafe { libc::geteuid() };
    for l in fs::read_to_string("/proc/self/mounts").unwrap_or_default().lines() {
        let p: Vec<&str> = l.split_whitespace().collect();
        if p.len() < 3 || !["ext2", "ext3", "ext4", "btrfs", "xfs", "vfat", "exfat", "ntfs", "ntfs3", "fuseblk", "f2fs", "zfs", "bcachefs", "tmpfs"].contains(&p[2]) { continue; }
        let top = PathBuf::from(p[1].replace("\\040", " ").replace("\\011", "\t").replace("\\134", "\\"));
        let shared = top.join(".Trash");
        let mut dirs = vec![top.join(format!(".Trash-{}", uid))];
        if real_dir(&shared) { dirs.push(shared.join(uid.to_string())); }
        for d in dirs {
            if fs::symlink_metadata(&d).map(|m| m.is_dir() && m.uid() == uid).unwrap_or(false) && !v.iter().any(|x| x.0 == d) { v.push((d, Some(top.clone()))); }
        }
    }
    v
}

fn infos() -> Vec<(PathBuf, Option<PathBuf>)> {
    let mut v = Vec::new();
    for (d, top) in trashes() {
        if let Ok(rd) = fs::read_dir(d.join("info")) {
            for e in rd.flatten() { if e.path().extension().map(|x| x == "trashinfo").unwrap_or(false) { v.push((e.path(), top.clone())); } }
        }
    }
    v
}

// A clean starts: what's in the Trash already isn't ours.
pub fn begin() {
    let before = infos().into_iter().map(|i| i.0).collect();
    NOTED.store(false, Ordering::Relaxed);
    if let Ok(mut n) = NOW.lock() { *n = Some(Now { before, ..Default::default() }); }
}

pub fn sent(path: &Path) {
    if let Ok(mut n) = NOW.lock() {
        if let Some(n) = n.as_mut() {
            n.sent.insert(path.to_path_buf());
            if let (Some(up), Some(name)) = (path.parent(), path.file_name()) { n.sent.insert(real_of(up).join(name)); }   // other disks' notes say where it really was
        }
    }
}

// Where a folder really is, past any link, even when its last parts aren't there any more.
fn real_of(p: &Path) -> PathBuf {
    for at in p.ancestors() {
        if let Ok(r) = fs::canonicalize(at) { return match p.strip_prefix(at) { Ok(rest) if !rest.as_os_str().is_empty() => r.join(rest), _ => r }; }
    }
    p.to_path_buf()
}

fn encode(p: &Path) -> String {
    let mut s = String::new();
    for b in p.as_os_str().as_bytes() { if b.is_ascii_alphanumeric() || b"/-_.~".contains(b) { s.push(*b as char); } else { s.push_str(&format!("%{:02X}", b)); } }
    s
}
fn decode(s: &str) -> PathBuf { PathBuf::from(OsString::from_vec(trashlist::bytes(s))) }

// what a note says now: where the thing was, and when it was deleted
fn look(info: &Path, top: &Option<PathBuf>) -> Option<(PathBuf, String)> {
    if !fs::symlink_metadata(info).ok()?.is_file() { return None; }
    let t = fs::read_to_string(info).ok()?;
    let p = decode(t.lines().find_map(|l| l.strip_prefix("Path="))?.trim());
    let when = t.lines().find_map(|l| l.strip_prefix("DeletionDate="))?.trim().to_string();
    let p = match top { Some(top) if !p.is_absolute() => top.join(p), _ => p };
    if !p.is_absolute() || p.components().any(|c| matches!(c, std::path::Component::ParentDir)) { return None; }
    Some((p, when))
}

fn size(p: &Path) -> u64 {
    let m = match fs::symlink_metadata(p) { Ok(m) => m, Err(_) => return 0 };
    if !m.is_dir() { return engine::size_of(&m); }
    let mut n = 0;
    engine::walk(p, &Default::default(), &[], &mut |_, m| n += engine::size_of(m));
    n
}

// After each item: the entries that are new and hold something this clean sent there. Written down at once, so a clean
// that's cut short can be put back too. A clean that puts nothing in the Trash leaves the last record as it is.
pub fn collect() {
    let mut held = match NOW.lock() { Ok(h) => h, Err(_) => return };
    let n = match held.as_mut() { Some(n) if !n.sent.is_empty() => n, _ => return };
    for (info, top) in infos() {
        if !n.before.insert(info.clone()) { continue; }
        if let Some((to, when)) = look(&info, &top) {
            if !n.sent.contains(&to) { continue; }
            let real = real_of(to.parent().unwrap_or(Path::new("/")));
            let mut e = Entry { info, to, real, when, size: 0 };
            e.size = e.data().map(|d| size(&d)).unwrap_or(0);
            n.got.push(e);
        }
    }
    if n.got.is_empty() { return; }
    let now = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let mut text = format!("v1\t{}\n", now);
    for e in &n.got { text.push_str(&format!("{}\t{}\t{}\t{}\t{}\n", encode(&e.info), e.size, e.when, encode(&e.to), encode(&e.real))); }
    let f = file();
    if let Some(d) = f.parent() { let _ = fs::create_dir_all(d); }
    NOTED.store(fs::write(f, text).is_ok(), Ordering::Relaxed);
}

// When the recorded clean ran, and only what is still in the Trash and still the very item recorded.
pub fn still() -> (SystemTime, Vec<Entry>) {
    let mut v = Vec::new();
    let text = fs::read_to_string(file()).unwrap_or_default();
    let mut lines = text.lines();
    let at = match lines.next().and_then(|l| l.strip_prefix("v1\t")).and_then(|t| t.parse::<u64>().ok()) { Some(t) => SystemTime::UNIX_EPOCH + Duration::from_secs(t), None => return (SystemTime::UNIX_EPOCH, v) };
    let own = trashes();
    for l in lines {
        let p: Vec<&str> = l.split('\t').collect();
        if p.len() != 5 { continue; }
        let size = match p[1].parse() { Ok(s) => s, Err(_) => continue };
        let e = Entry { info: decode(p[0]), size, when: p[2].to_string(), to: decode(p[3]), real: decode(p[4]) };
        let dir = match e.info.parent() { Some(d) => d.to_path_buf(), None => continue };
        let top = match own.iter().find(|t| t.0.join("info") == dir) { Some(t) => t.1.clone(), None => continue };   // only ever your own Trash
        if look(&e.info, &top) != Some((e.to.clone(), e.when.clone())) { continue; }
        if e.data().map(|d| fs::symlink_metadata(d).is_ok()).unwrap_or(false) { v.push(e); }
    }
    (at, v)
}

#[derive(Default)]
pub struct Outcome { pub back: u64, pub left: u64, pub taken: bool, pub bytes: u64 }

impl Outcome {
    pub fn say(&self) -> String {
        let a = if self.back == 0 { "Nothing could be put back".to_string() } else { format!("Put back {} item{}, {}", thousands(self.back), if self.back == 1 { "" } else { "s" }, fmt(self.bytes)) };
        if self.left == 0 { a } else { format!("{}. {} stay{} in the Trash: {}", a, thousands(self.left), if self.left == 1 { "s" } else { "" }, if self.taken { "something else is in its place now" } else { "it couldn't be moved" }) }
    }
}

// Only what you were shown, as far as it's still there: another clean may have been recorded since.
fn of(shown: &[Entry]) -> Vec<Entry> { still().1.into_iter().filter(|e| shown.iter().any(|s| s.info == e.info && s.when == e.when && s.to == e.to)).collect() }

// Each thing back to where it was. Nothing is ever written over: when something has taken its place, it stays in the
// Trash. A folder that exists again gets back what it's missing.
pub fn put_back(shown: &[Entry]) -> Outcome {
    let mut o = Outcome::default();
    let mut all = of(shown);
    all.sort_by(|a, b| b.when.cmp(&a.when).then_with(|| a.to.cmp(&b.to)));
    for e in all {
        let ok = back(&e);
        if ok { let _ = fs::remove_file(&e.info); o.back += 1; o.bytes += e.size; } else { o.left += 1; o.taken |= fs::symlink_metadata(&e.to).is_ok(); }
    }
    o
}

fn back(e: &Entry) -> bool {
    let (data, up) = match (e.data(), e.to.parent()) { (Some(d), Some(u)) => (d, u), _ => return false };
    // the folder it was in must still lead to the same place: never through a link that has come since, never into the system's folders
    if real_of(up) != e.real || system(&e.real) { return false; }
    if fs::create_dir_all(up).is_err() || real_of(up) != e.real { return false; }
    if real_dir(&data) { folder(&data, &e.to) } else { shift(&data, &e.to) }
}

fn system(p: &Path) -> bool {
    if p.starts_with("/var/tmp") || p.starts_with("/var/home") || p.starts_with("/run/media") { return false; }
    ["/usr", "/etc", "/bin", "/sbin", "/lib", "/lib32", "/lib64", "/boot", "/opt", "/var", "/run", "/proc", "/sys", "/dev", "/snap", "/root"].iter().any(|k| p.starts_with(k)) && !p.starts_with(real_of(&engine::home()))
}

fn folder(from: &Path, to: &Path) -> bool {
    match fs::symlink_metadata(to) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return shift(from, to),
        Ok(m) if m.is_dir() => {}
        _ => return false,   // a file, or a link now: never through it
    }
    let rd = match fs::read_dir(from) { Ok(r) => r, Err(_) => return false };
    let mut all = true;
    for e in rd {
        let e = match e { Ok(e) => e, Err(_) => { all = false; continue; } };
        let (p, t) = (e.path(), to.join(e.file_name()));
        let ok = if real_dir(&p) { folder(&p, &t) } else { shift(&p, &t) };
        all &= ok;
    }
    all && fs::remove_dir(from).is_ok()
}

// Moves one thing, never over something that's there.
fn shift(from: &Path, to: &Path) -> bool {
    let (a, b) = match (CString::new(from.as_os_str().as_bytes()), CString::new(to.as_os_str().as_bytes())) { (Ok(a), Ok(b)) => (a, b), _ => return false };
    let no_replace: libc::c_uint = 1;
    let r = unsafe { libc::syscall(libc::SYS_renameat2, libc::AT_FDCWD, a.as_ptr(), libc::AT_FDCWD, b.as_ptr(), no_replace) };
    if r == 0 { return true; }
    let why = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
    if fs::symlink_metadata(to).is_ok() { return false; }
    if why == libc::EXDEV { return copied(from, to); }   // another disk, as /tmp often is
    if why == libc::EINVAL || why == libc::ENOSYS { return fs::rename(from, to).is_ok(); }   // a disk that doesn't know "never replace"
    false
}

fn copied(from: &Path, to: &Path) -> bool {
    let mut done = Vec::new();
    if engine::copy_all(from, to, &mut done).is_err() {   // what's in the Trash is all still there: only the half copy goes
        engine::uncopy(from, to, &done);
        return false;
    }
    let _ = if real_dir(from) { fs::remove_dir_all(from) } else { fs::remove_file(from) };
    true
}

// Frees the space of just these. Everything else in the Trash stays.
pub fn empty_these(shown: &[Entry]) -> u64 {
    let mut freed = 0;
    for e in of(shown) {
        let d = match e.data() { Some(d) => d, None => continue };
        let ok = if real_dir(&d) { fs::remove_dir_all(&d).is_ok() } else { fs::remove_file(&d).is_ok() };
        if ok { let _ = fs::remove_file(&e.info); freed += e.size; }
    }
    freed
}
