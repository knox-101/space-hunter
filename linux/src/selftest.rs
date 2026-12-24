// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// --test-logic: the lists, piles, disks and safety rules, checked on throwaway files in a home folder of their own.

use crate::chats::{self, Pile};
use crate::disks::{self, At};
use crate::engine::{self, custom, keep, moved, Cat, Counter, Kind, Level, DAY};
use crate::inside::{self, Did, Kids};
use crate::trashlist;
use std::cell::Cell;
use std::collections::HashMap;
use std::ffi::CString;
use std::fs;
use std::path::{Path, PathBuf};

fn put(p: &Path, text: &str, days_old: i64) {
    if let Some(d) = p.parent() { let _ = fs::create_dir_all(d); }
    let _ = fs::write(p, format!("{}{}", text, " ".repeat(5000)));
    let now = std::time::SystemTime::now().duration_since(std::time::SystemTime::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0);
    let t = libc::timeval { tv_sec: (now - days_old * 86400) as libc::time_t, tv_usec: 0 };
    if let Ok(c) = CString::new(p.to_string_lossy().as_bytes()) { unsafe { libc::utimes(c.as_ptr(), [t, t].as_ptr()); } }
}

fn cat(root: &Path, checked: bool) -> Cat { Cat { id: "test".into(), name: "Test".into(), level: Level::Review, roots: vec![root.to_path_buf()], checked, ..Default::default() } }
fn measure(c: &Cat) -> Counter {
    let mut n = Counter::default();
    if c.partial() { engine::process_picks(c, false, false, &mut n); } else { engine::process(c, false, false, &mut n); }
    n
}
fn clean(c: &Cat) { engine::process(c, true, false, &mut Counter::default()); }
fn on_sum(n: &Counter) -> u64 { n.on.values().map(|x| x.1).sum() }

pub fn run() -> bool {
    let top = std::env::temp_dir().join(format!("space-hunter-test-{}", std::process::id()));
    let made = fs::create_dir_all(&top);
    let top = match made.and_then(|_| fs::canonicalize(&top)) { Ok(t) => t, Err(e) => { println!("FAIL no throwaway folder: {}", e); return false; } };
    let home = top.join("home");
    // before anything else asks where home is: your own settings are never read or written here
    std::env::set_var("HOME", &home);
    for (k, d) in [("XDG_CONFIG_HOME", ".config"), ("XDG_DATA_HOME", ".local/share"), ("XDG_CACHE_HOME", ".cache")] { std::env::set_var(k, home.join(d)); }
    let claude = home.join("tools/ai/claude");
    std::env::set_var("CLAUDE_CONFIG_DIR", &claude);
    std::env::remove_var("CODEX_HOME"); std::env::remove_var("HF_HOME");
    let _ = fs::create_dir_all(claude.join("projects/-home-ann-site"));
    engine::BY_CHANGED_ONLY.store(true, std::sync::atomic::Ordering::Relaxed);
    let ok = checks(&home, &claude);
    let _ = fs::remove_dir_all(&top);
    println!("{}", if ok { "LOGIC OK" } else { "LOGIC BAD" });
    ok
}

fn checks(home: &Path, claude: &Path) -> bool {
    let good = Cell::new(true);
    let check = |what: &str, ok: bool| { println!("{} {}", if ok { "PASS" } else { "FAIL" }, what); if !ok { good.set(false); } };
    let none = HashMap::new();

    // what's kept when you confirm stays kept for that clean, and so does what you keep during it
    let r = home.join("w/frozen");
    for f in ["a", "b", "late", "dir/c"] { put(&r.join(f), f, 5); }
    custom::set_skipped(&r.join("a").to_string_lossy(), true);
    keep::add(&r.join("dir").to_string_lossy());
    let mut c = cat(&r, true);
    c.freeze();
    custom::set_skipped(&r.join("a").to_string_lossy(), false);
    keep::remove(&r.join("dir").to_string_lossy());
    custom::set_skipped(&r.join("late").to_string_lossy(), true);
    clean(&c);
    check("a file kept at confirm stays, even when unkept meanwhile", r.join("a").exists());
    check("a folder protected at confirm stays", r.join("dir/c").exists());
    check("a file kept during the clean stays", r.join("late").exists());
    check("the rest is cleaned", !r.join("b").exists());

    // a linked root, or one in your own folders, gives nothing: not cleaned, not listed, not picked
    put(&home.join("w/real/x"), "x", 40);
    put(&home.join("Documents/old/x"), "x", 40);
    let _ = std::os::unix::fs::symlink(home.join("w/real"), home.join("w/link"));
    for (what, root) in [("a linked folder", home.join("w/link")), ("a folder in Documents", home.join("Documents/old"))] {
        let mut c = cat(&root, false);
        check(&format!("{} isn't listed", what), c.usable_roots().is_empty());
        c.by_chat = true;
        check(&format!("{} gives no chats", what), chats::read(&c, &|| false).0.is_empty());
        c.by_chat = false;
        c.picks.insert(root.join("x"));
        check(&format!("{} can't be picked from", what), measure(&c).files == 0);
        clean(&c);
        check(&format!("{} is left alone", what), root.join("x").exists());
    }

    // your own files lying loose in Temp
    let r = home.join("w/temp");
    let own = ["note.txt", "clip.webm", "clip.WMV", "clip.mpg", "photo.jpg"];
    for f in own.iter().chain(["left.tmp", "sub/note.txt"].iter()) { put(&r.join(f), "x", 5); }
    let mut c = cat(&r, true);
    c.own_files_stay = true;
    check("own files in Temp aren't counted", measure(&c).files == 2);
    clean(&c);
    check("own files in Temp stay", own.iter().all(|f| r.join(f).exists()));
    check("leftovers in Temp go", !r.join("left.tmp").exists() && !r.join("sub").exists());

    // folders you've moved
    check("a moved folder is found", moved::of("CLAUDE").as_deref() == Some(claude));
    check("a folder that isn't plainly the tool's is refused", { put(&home.join("w/mine/projects/website/index.html"), "x", 1); moved::check("CLAUDE", &home.join("w/mine").to_string_lossy()).is_none() });
    check("the folder around a moved one can't be added", engine::can_add(&home.join("tools/ai"), false).is_err());
    check("nor can a folder inside it", engine::can_add(&claude.join("projects"), false).is_err());
    check("one beside it can", engine::can_add(&home.join("tools/other"), false).is_ok());

    // kept files in a ticked folder, and leaving one file
    let r = home.join("w/list");
    for f in ["f/a", "f/b", "f/c", "g"] { put(&r.join(f), f, 5); }
    let mut c = cat(&r, false);
    let mut kids = Kids::new();
    kids.insert(r.join("f"), inside::list(&c, &r.join("f")));
    let mut rows = inside::list(&c, &r);
    let measured = rows.iter_mut().all(|e| inside::measure(&c, e, &|| false));
    check("folders are measured", measured && rows.len() == 2);
    let folder = rows.iter().find(|e| e.dir).cloned();
    let file = kids[&r.join("f")].iter().find(|e| e.name == "b").cloned();
    if let (Some(folder), Some(file)) = (folder, file) {
        check("a folder can be ticked", inside::click(&mut c, &folder, &kids, &none) == Did::Picked && measure(&c).files == 3);
        custom::set_skipped(&r.join("f/a").to_string_lossy(), true);
        check("a kept file in a ticked folder isn't counted", measure(&c).files == 2);
        check("its folder shows a dash", inside::partly(&c, &folder, &custom::skip()));
        check("one file can be left out of a ticked folder", inside::click(&mut c, &file, &kids, &none) == Did::Picked && !c.picks.contains(&folder.path));
        check("the others stay ticked", measure(&c).files == 1);
        clean(&c);
        check("only what was ticked is cleaned", r.join("f/a").exists() && r.join("f/b").exists() && !r.join("f/c").exists() && r.join("g").exists());
    } else { check("the list shows its files", false); }

    // chats
    let p = home.join(".claude/projects");
    let id = "11111111-2222-3333-4444-555555555555";
    let live = "99999999-2222-3333-4444-555555555555";
    put(&p.join("-w").join(format!("{}.jsonl", id)), "{\"type\":\"user\",\"cwd\":\"/w\",\"message\":{\"content\":\"Fix the lamp\"}}\n", 40);
    put(&p.join("-w").join(id).join("subagents/agent-1.jsonl"), "{}", 40);
    put(&p.join("-w").join(id).join("tool-results/1.txt"), "x", 40);
    put(&p.join("-w").join(id).join("custom-title.json"), "{\"customTitle\":\"Lamp\"}", 40);
    put(&p.join("-w").join(format!("{}.jsonl", live)), "{}", 0);
    let mut c = cat(&p, false);
    c.by_chat = true; c.age_minutes = 14 * DAY; c.default_age = 14 * DAY;
    let (mut found, used) = chats::read(&c, &|| false);
    let n = |x: Pile| found.iter().filter(|r| r.pile == x).count();
    check("each pile has its row, the live chat has none", n(Pile::Helpers) == 1 && n(Pile::Extras) == 1 && n(Pile::Chats) == 1 && used == 1);
    for r in found.iter_mut() { chats::name(r, &HashMap::new()); }
    check("a chat goes by the name you gave it", found.iter().any(|r| r.pile == Pile::Chats && r.title.as_deref() == Some("Lamp")));
    let logs = found.iter().find(|r| r.pile == Pile::Helpers).and_then(|r| r.path.clone()).unwrap_or_default();
    c.picks.insert(logs);
    check("one picked log row is called what it is", chats::pick_name(&c) == "AI chats: AI helpers' logs from 1 chat");
    c.picks = [chats::token(Pile::Helpers), chats::token(Pile::Extras)].into_iter().collect();
    check("two piles count two files", measure(&c).files == 2);
    clean(&c);
    check("the chats stay, and so does a chat's name", p.join("-w").join(format!("{}.jsonl", id)).exists() && p.join("-w").join(id).join("custom-title.json").exists());
    check("the picked piles go", !p.join("-w").join(id).join("subagents").exists());

    // disks
    let d = disks::from_text("22 1 8:2 / / rw - ext4 /dev/sda2 rw\n23 22 7:1 / /snap/core rw - squashfs /dev/loop1 ro\n24 22 0:40 / /tmp rw - tmpfs tmpfs rw\n\
25 22 0:50 /@a /mnt/Data rw - btrfs /dev/sdb1 rw\n26 22 0:51 /@b /mnt/Data/in rw - btrfs /dev/sdb1 rw\n27 22 8:33 / /run/media/ann/My\\040Stick rw - vfat /dev/sdc1 rw\n28 22 0:60 / /mnt/nas rw - nfs nas:/x rw\n");
    check("each disk is shown once, by name", d.list.iter().map(|x| x.name.as_str()).collect::<Vec<_>>() == ["System disk", "Data", "My Stick"]);
    check("a file is on the disk it's really on", d.at(2081, Path::new("/")) == At::Disk(2) && d.at(7777, Path::new("/mnt/Data/in/x")) == At::Disk(1) && d.at(7777, Path::new("/tmp/x")) == At::Memory);
    check("a network folder is known by its name", disks::network_in("22 1 8:2 / / rw - ext4 /dev/sda2 rw\n28 22 0:60 / /mnt/nas rw - nfs nas:/x rw\n", Path::new("/mnt/nas/a")));
    let on = |dev: u64, p: &str, b: u64| -> engine::On { [(dev, (PathBuf::from(p), b))].into_iter().collect() };
    let (mut a, mut b) = (cat(home, true), cat(home, false));
    a.bytes = 100; a.on = on(2050, "/x", 100); b.bytes = 50; b.on = on(7777, "/mnt/Data/in/x", 50);
    let (l, _) = disks::lines(&d, &[a, b], false);
    check("the lines add up, and an empty stick has none", l.len() == 2 && l[0].ticked == 100 && l[1].unticked == 50);
    let r = home.join("w/sum");
    for f in ["a", "b/c"] { put(&r.join(f), f, 5); }
    let whole = measure(&cat(&r, true));
    let mut c = cat(&r, false);
    c.picks.insert(r.join("b"));
    let some = measure(&c);
    check("the disks' parts add up to the total", whole.bytes > 0 && on_sum(&whole) == whole.bytes && some.bytes > 0 && on_sum(&some) == some.bytes);

    // the Trash
    let t = home.join("Trash");
    put(&t.join("files/a.txt"), "x", 1);
    put(&t.join("files/big/one"), "x", 1); put(&t.join("files/big/two"), "x", 1);
    let _ = fs::create_dir_all(t.join("info"));
    let _ = fs::write(t.join("info/a.txt.trashinfo"), "[Trash Info]\nPath=/home/ann/My%20notes.txt\nDeletionDate=2020-01-02T03:04:05\n");
    let items = trashlist::read(&t).unwrap_or_default();
    check("the Trash lists each thing, biggest first", items.len() == 2 && items[0].dir && items[0].name == "big");
    check("with its name, place and date", items.iter().any(|i| i.name == "My notes.txt" && i.from.as_deref() == Some(Path::new("/home/ann")) && i.deleted.is_some()));
    let mut c = cat(&t.join("files"), false);
    c.kind = Kind::Trash; c.picks.insert(t.join("files/a.txt"));
    check("nothing in the Trash can be picked", measure(&c).files == 0);
    good.get()
}
