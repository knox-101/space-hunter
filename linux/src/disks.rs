// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// The disks in this PC: which ones there are, which one a file is on, and the lines the display shows for them.

use crate::engine::{self, fmt, Cat, Kind};
use std::fs;
use std::path::{Path, PathBuf};

const REAL: &[&str] = &["ext2", "ext3", "ext4", "btrfs", "xfs", "vfat", "exfat", "ntfs", "ntfs3", "fuseblk", "f2fs", "zfs", "bcachefs", "jfs", "reiserfs"];
const NETWORK: &[&str] = &["nfs", "nfs4", "cifs", "smb3", "smbfs", "9p", "afs", "ceph", "glusterfs", "davfs", "autofs"];

struct Mount { dev: u64, path: PathBuf, fs: String, source: String }

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum At { Disk(usize), Memory, Elsewhere }

#[derive(Clone)]
pub struct Disk { pub name: String, pub total: u64, pub free: u64, pub removable: bool, source: String }

#[derive(Clone, Default)]
pub struct Disks {
    pub list: Vec<Disk>,                // the system disk first
    devs: Vec<(u64, usize)>,
    mounts: Vec<(PathBuf, At)>,
    pub made_up: bool,                  // test hook: --disks
}

// major and minor numbers as one, the way the kernel writes them in st_dev
fn dev_of(major: u64, minor: u64) -> u64 { ((major & 0xfff) << 8) | ((major & !0xfff) << 32) | (minor & 0xff) | ((minor & !0xff) << 12) }

// mountinfo writes a space as \040
fn unescape(s: &str) -> String { s.replace("\\040", " ").replace("\\011", "\t").replace("\\012", "\n").replace("\\134", "\\") }

// 36 35 98:0 /sub /mnt/data rw,noatime master:1 - ext4 /dev/sda1 rw
fn parse(text: &str) -> Vec<Mount> {
    text.lines().filter_map(|l| {
        let (a, b) = l.split_once(" - ")?;
        let a: Vec<&str> = a.split(' ').collect();
        let b: Vec<&str> = b.split(' ').collect();
        let (major, minor) = a.get(2)?.split_once(':')?;
        Some(Mount { dev: dev_of(major.parse().ok()?, minor.parse().ok()?), path: PathBuf::from(unescape(a.get(4)?)),
                     fs: b.first()?.to_string(), source: unescape(b.get(1)?) })
    }).collect()
}

fn mountinfo() -> Vec<Mount> { parse(&fs::read_to_string("/proc/self/mountinfo").unwrap_or_default()) }

// Asked by name only, never by touching the folder: a network that's away would freeze the app.
pub fn on_network(p: &Path) -> bool { is_network(&mountinfo(), p) }
pub fn network_in(text: &str, p: &Path) -> bool { is_network(&parse(text), p) }   // for --test-logic
fn is_network(mounts: &[Mount], p: &Path) -> bool {
    mounts.iter().filter(|m| p.starts_with(&m.path)).max_by_key(|m| m.path.components().count())
        .map(|m| NETWORK.contains(&m.fs.as_str()) || m.fs.starts_with("fuse.")).unwrap_or(false)
}

fn real(m: &Mount) -> bool {
    REAL.contains(&m.fs.as_str())
        && (m.fs == "zfs" || m.source.starts_with("/dev/") && !["/dev/loop", "/dev/ram", "/dev/zram", "/dev/nbd"].iter().any(|x| m.source.starts_with(x)))
        && !["/boot", "/efi", "/snap", "/var/snap", "/var/lib/snapd", "/var/lib/docker"].iter().any(|x| m.path.starts_with(x))
}

// one disk however often it's mounted (btrfs subvolumes, bind mounts); a ZFS pool counts once
fn source_of(m: &Mount) -> String { if m.fs == "zfs" { m.source.split('/').next().unwrap_or("").to_string() } else { m.source.clone() } }

fn is_removable(source: &str, path: &Path) -> bool {
    let sys = fs::canonicalize(source).ok().and_then(|p| p.file_name().map(|n| Path::new("/sys/class/block").join(n))).and_then(|p| fs::canonicalize(p).ok());
    match sys {
        Some(s) => s.to_string_lossy().contains("/usb")
            || [Some(s.as_path()), s.parent()].iter().flatten().any(|d| fs::read_to_string(d.join("removable")).map(|t| t.trim() == "1").unwrap_or(false)),
        None => path.starts_with("/media") || path.starts_with("/run/media"),
    }
}

// Can take seconds when a disk is asleep: never called on the window's own thread.
pub fn read() -> Disks { from(mountinfo(), &|p| crate::disk(&p.to_string_lossy()), &is_removable) }

pub fn from_text(text: &str) -> Disks { from(parse(text), &|_| (400, 1000), &|_, p| p.starts_with("/run/media")) }

fn from(mounts: Vec<Mount>, size: &dyn Fn(&Path) -> (u64, u64), removable: &dyn Fn(&str, &Path) -> bool) -> Disks {
    let mut d = Disks::default();
    let mut found: Vec<(String, PathBuf)> = Vec::new();   // its source, and the shortest place it's mounted at
    for m in mounts.iter().filter(|m| real(m)) {
        let s = source_of(m);
        match found.iter_mut().find(|(x, _)| *x == s) {
            Some((_, p)) => if m.path.components().count() < p.components().count() { *p = m.path.clone(); },
            None => found.push((s, m.path.clone())),
        }
    }
    found.sort_by(|a, b| a.1.cmp(&b.1));   // "/" first
    let home = engine::home();
    // where Linux itself is; when that can't be told (a live system, say), what "/" reports
    let system = found.iter().find(|(_, p)| p == Path::new("/")).or_else(|| found.iter().filter(|(_, p)| home.starts_with(p)).max_by_key(|(_, p)| p.components().count())).cloned();
    match system {
        Some(s) => { found.retain(|x| x.0 != s.0); found.insert(0, s); }
        None => found.insert(0, (String::new(), PathBuf::from("/"))),
    }
    for (i, (source, path)) in found.into_iter().enumerate() {
        let (free, total) = size(&path);
        if i > 0 && total == 0 { continue; }
        let name = if i == 0 { "System disk".to_string() } else { path.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default() };
        let removable = i > 0 && removable(&source, &path);
        d.list.push(Disk { name, total, free, removable, source });
    }
    let no_root = d.list.first().map(|x| x.source.is_empty()).unwrap_or(false);
    for m in &mounts {
        let at = if real(m) { let s = source_of(m); d.list.iter().position(|x| x.source == s).map(At::Disk).unwrap_or(At::Elsewhere) }
                 else if m.fs == "tmpfs" || m.fs == "ramfs" { if no_root && m.path == Path::new("/") { At::Disk(0) } else { At::Memory } }
                 else if m.path == Path::new("/") { At::Disk(0) }
                 else { At::Elsewhere };
        if let At::Disk(i) = at { if !d.devs.iter().any(|x| x.0 == m.dev) { d.devs.push((m.dev, i)); } }
        d.mounts.push((m.path.clone(), at));
    }
    d
}

impl Disks {
    // By device number; btrfs gives each subvolume its own, so then by the longest place that holds the path.
    pub fn at(&self, dev: u64, path: &Path) -> At {
        if let Some((_, i)) = self.devs.iter().find(|x| x.0 == dev) { return At::Disk(*i); }
        self.mounts.iter().filter(|m| path.starts_with(&m.0)).max_by_key(|m| m.0.components().count()).map(|m| m.1).unwrap_or(At::Disk(0))
    }

    // test hook: made-up disks beside the real one, the Trash's files on the second
    pub fn make_up(&mut self, n: usize) {
        self.made_up = true;
        self.list.truncate(1);
        let names = ["Data", "Games", "Photos", "Backup", "Films", "Archive", "Work", "Music"];
        for i in 1..n {
            let k = i as u64;
            self.list.push(Disk { name: names[(i - 1) % names.len()].to_string(), total: 1_000_204_886_016 / k, free: 657_129_996_288 / k / k, removable: false, source: String::new() });
        }
    }
}

// One line in the display.
#[derive(Clone, Default, PartialEq, Debug)]
pub struct Line { pub name: String, pub total: u64, pub free: u64, pub ticked: u64, pub unticked: u64, pub trash: u64, pub more: usize }   // trash: the ticked part that's free only once you empty the Trash

// A line for each disk, the system disk first, and how much of what's ticked is held in memory (/tmp on many systems).
// Every byte lands on one line, so the lines add up to the big number. Past six, those that matter most and the rest together.
pub fn lines(d: &Disks, cats: &[Cat], busy: bool) -> (Vec<Line>, u64) {
    let mut all: Vec<Line> = d.list.iter().map(|x| Line { name: x.name.clone(), total: x.total, free: x.free, ..Default::default() }).collect();
    if all.is_empty() { let (free, total) = crate::disk("/"); all.push(Line { name: "System disk".into(), total, free, ..Default::default() }); }
    let mut memory = Line { name: "In memory".into(), ..Default::default() };
    let mut other = Line { name: "Elsewhere".into(), ..Default::default() };
    for c in cats {
        let ticked = c.clean_on();
        let is_ticked = ticked.is_some();
        let on = match ticked { Some(m) => m, None if !c.included() && !c.is_safe() && c.kind != Kind::Trash => vec![&c.on], None => continue };
        for (dev, (path, bytes)) in on.into_iter().flatten() {
            let at = if d.made_up { At::Disk(if c.kind == Kind::Trash { 1 } else { 0 }) } else if d.list.is_empty() { At::Disk(0) } else { d.at(*dev, path) };
            let l = match at { At::Disk(i) => { let i = if i < all.len() { i } else { 0 }; &mut all[i] }, At::Memory => &mut memory, At::Elsewhere => &mut other };
            if is_ticked { l.ticked += bytes; } else { l.unticked += bytes; }
        }
        for (dev, (path, bytes)) in c.bin_on().into_iter().flatten() {
            let at = if d.made_up || d.list.is_empty() { At::Disk(0) } else { d.at(*dev, path) };
            let l = match at { At::Disk(i) => { let i = if i < all.len() { i } else { 0 }; &mut all[i] }, At::Memory => &mut memory, At::Elsewhere => &mut other };
            l.trash += bytes;
        }
    }
    let mut i = 0;
    all.retain(|l| { i += 1; i == 1 || !d.list.get(i - 1).map(|x| x.removable).unwrap_or(false) || l.ticked + l.unticked > 0 });   // a USB stick only when something on it is listed
    if other.ticked + other.unticked > 0 { all.push(other); }
    let held = memory.ticked;
    if all.len() > 1 && memory.ticked + memory.unticked > 0 { all.push(memory); }
    const MOST: usize = 6;
    if all.len() > MOST {
        let mut rest: Vec<usize> = (1..all.len()).collect();
        if !busy { rest.sort_by(|a, b| (all[*b].ticked, all[*b].unticked).cmp(&(all[*a].ticked, all[*a].unticked))); }
        let rest: Vec<usize> = rest.split_off(MOST - 2);
        let more = Line { more: rest.len(), ticked: rest.iter().map(|i| all[*i].ticked).sum(), unticked: rest.iter().map(|i| all[*i].unticked).sum(), ..Default::default() };
        all = all.into_iter().enumerate().filter(|(i, _)| !rest.contains(i)).map(|(_, l)| l).collect();
        all.push(more);
    }
    (all, held)
}

// From 100 GB up, no decimals: "620 GB"
pub fn round(b: u64) -> String {
    const GB: f64 = 1073741824.0;
    let g = b as f64 / GB;
    if g >= 99.95 && g < 999.95 { format!("{:.0} GB", g) } else { fmt(b) }
}

// "about": files in use are skipped, and what goes to the Trash frees nothing yet
pub fn says(l: &Line, scanning: bool) -> String {
    if l.more > 0 || l.total == 0 {
        return if l.ticked > 0 { format!("{} ticked", fmt(l.ticked)) } else if l.unticked > 0 { format!("{} not ticked", fmt(l.unticked)) } else if scanning { String::new() } else { "nothing found".into() };
    }
    let free = format!("{} free", round(l.free));
    if scanning { return free; }
    if l.ticked == 0 { return if l.unticked > 0 { free } else { format!("{}, nothing found", free) }; }
    let bin = l.trash.min(l.ticked);
    let later = if bin < 1 << 20 { String::new() } else { format!("+ {} when you empty the Trash", fmt(bin)) };
    let after = round(l.free + l.ticked - bin);
    if !later.is_empty() && l.ticked - bin < 1 << 20 { return format!("{}  \u{00B7}  {}", free, later); }
    if !later.is_empty() && after != round(l.free) { return format!("{}  \u{2192}  about {}, {}", free, after, later); }
    if after == round(l.free) { format!("{}, {} ticked", free, fmt(l.ticked)) } else { format!("{}  \u{2192}  about {} after cleaning", free, after) }
}
