// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// --test-logic: the lists, piles, disks and safety rules, checked on throwaway files in a home folder of their own.

use crate::chats::{self, Pile};
use crate::disks::{self, At};
use crate::engine::{self, custom, keep, moved, Cat, Counter, Kind, Level, DAY};
use crate::frames;
use crate::grew;
use crate::inside::{self, Did, Kids};
use crate::lastclean;
use crate::storage::Node;
use crate::trashlist;
use std::cell::Cell;
use std::collections::HashMap;
use std::ffi::CString;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

fn put(p: &Path, text: &str, days_old: i64) {
    if let Some(d) = p.parent() { let _ = fs::create_dir_all(d); }
    let _ = fs::write(p, format!("{}{}", text, " ".repeat(5000)));
    date(p, days_old);
}

// 200 KB that starts like a picture
fn picture(p: &Path, days_old: i64) {
    if let Some(d) = p.parent() { let _ = fs::create_dir_all(d); }
    let mut b = vec![0x89, b'P', b'N', b'G', 13, 10, 26, 10, 0, 0, 0, 13, b'I', b'H', b'D', b'R', 0, 0, 1, 64, 0, 0, 0, 240];
    b.resize(200_000, 7);
    let _ = fs::write(p, b);
    date(p, days_old);
}

fn date(p: &Path, days_old: i64) {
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
        check(&format!("{} gives no chats", what), chats::read(&c, &|| false).is_empty());
        c.by_chat = false;
        c.picks.insert(root.join("x"));
        check(&format!("{} can't be picked from", what), measure(&c).files == 0);
        clean(&c);
        check(&format!("{} is left alone", what), root.join("x").exists());
    }

    // your own files lying loose in Temp
    let r = home.join("w/temp");
    let own = ["note.txt", "clip.webm", "clip.WMV", "clip.mpg", "photo.jpg"];
    for f in own.iter().chain(["left.tmp", "pip-install-9/mod.py", "part.f3z", "Makefile", "npm-demo-app/src/app.js", "sub/note.txt", "claude-1000/p/s/a.json", "codex-x/ready", "site/.git/objects/ab", "site/src/Makefile", "site/x.tmp"].iter()) { put(&r.join(f), "x", 5); }
    let mut c = cat(&r, true);
    c.own_files_stay = true; c.leftovers = vec!["*.tmp".into(), "pip-install-*/".into(), "npm-#-*/".into()];
    let refs = r.join("site/.git/refs");
    let _ = std::fs::create_dir_all(&refs);
    check("own files in Temp aren't counted", measure(&c).files == 2);
    clean(&c);
    check("own files in Temp stay", own.iter().all(|f| r.join(f).exists()));
    check("documents in Temp's folders stay, and so do AI tools' working folders", ["sub/note.txt", "claude-1000/p/s/a.json", "codex-x/ready", "site/.git/objects/ab", "site/src/Makefile", "site/x.tmp", "part.f3z", "Makefile", "npm-demo-app/src/app.js"].iter().all(|f| r.join(f).exists()));
    check("a git project in Temp keeps its empty folders", refs.exists());
    check("leftovers in Temp go", !r.join("left.tmp").exists() && !r.join("pip-install-9").exists());
    // your own files, ticked while the item stays ticked
    put(&r.join("again.tmp"), "x", 5);
    c.checked = true; c.comes_back = true;
    let rows = inside::list(&c, &r);
    if let (Some(site), Some(junk)) = (rows.iter().find(|e| e.name == "site").cloned(), rows.iter().find(|e| e.name == "again.tmp").cloned()) {
        let empty = Kids::new();
        let tops = HashMap::new();
        check("in a ticked item leftovers are ticked and your folder isn't", inside::is_on(&c, &junk, &[]) && !inside::is_on(&c, &site, &[]));
        check("your folder can be ticked, and isn't put on the kept list", inside::click(&mut c, &site, &empty, &tops) == Did::Picked && c.checked && c.picks.contains(&site.path) && !custom::is_skipped(&site.path, &custom::skip()));
    } else { check("Temp's list shows its files", false); }
    let all = measure(&c);
    let mut picked = Counter::default();
    engine::process_picks(&c, false, false, &mut picked);
    c.bytes = all.bytes; c.pick_bytes = Some(picked.bytes);
    check("both are counted, once, and what may be yours is measured", all.files == 1 && picked.files > 0 && all.yours > picked.bytes && c.clean_bytes() == all.bytes + picked.bytes && c.work());
    clean(&c);
    check("the item's own clean leaves your files", !r.join("again.tmp").exists() && r.join("site/src/Makefile").exists());
    c.checked = false;
    clean(&c);
    check("your ticked folder goes, the rest stays", !r.join("site").exists() && r.join("note.txt").exists());
    // what you kept is measured, and a list that can't be read stops the cleaning
    c.checked = true; c.picks.clear();
    put(&r.join("mine/a.bin"), "x", 5); put(&r.join("more.tmp"), "x", 5);
    let mine = r.join("mine").to_string_lossy().to_string();
    keep::add(&mine);
    check("a protected folder's size is shown", measure(&c).kept > 0);
    let list = engine::config_dir().join("keep.txt");
    let saved = fs::read(&list).unwrap_or_default();
    let _ = fs::write(&list, [0xff, 0xfe, 0xfd]);   // unreadable for anyone, root too
    check("a list that can't be read is noticed", keep::unread());
    clean(&c);
    check("then nothing is cleaned", r.join("more.tmp").exists() && r.join("mine/a.bin").exists());
    let later = r.join("later").to_string_lossy().to_string();
    keep::add(&later);
    let _ = fs::write(&list, saved);
    check("nothing on the list is lost, and the change made meanwhile joins it", !keep::unread() && keep::all().contains(&mine) && keep::all().contains(&later));
    keep::remove(&mine); keep::remove(&later);
    let j = home.join("w/jetbrains");
    for f in ["LocalHistory/changes", "idx"] { put(&j.join(f), "x", 5); }
    let mut t = cat(&j, true);
    t.comes_back = true; t.keep_inside = vec!["LocalHistory".into()];
    clean(&t);
    check("an editor's local history stays, its cache goes", j.join("LocalHistory/changes").exists() && !j.join("idx").exists());
    for f in ["A/LocalHistory/x", "B/LocalHistory/x", "B/idx"] { put(&j.join(f), "x", 5); }
    t.checked = false; t.picks = [j.join("A/LocalHistory"), j.join("B")].into_iter().collect();
    clean(&t);
    check("only the history you picked goes, not the one beside it", !j.join("A/LocalHistory").exists() && j.join("B/LocalHistory/x").exists() && !j.join("B/idx").exists());
    let (lone, bin) = (home.join("w/lone"), home.join("w/bin"));
    put(&lone.join("in/one file.txt"), "hello", 5);
    check("a folder is copied to the Trash whole", engine::home_trash(&lone, &bin).is_ok() && !lone.exists() && std::fs::read_to_string(bin.join("files/lone/in/one file.txt")).unwrap_or_default().trim_end() == "hello"
        && std::fs::read_to_string(bin.join("info/lone.trashinfo")).unwrap_or_default().contains("Path=/"));
    let w = cat(&j, true);
    t.checked = true; t.picks.clear();
    check("in one clean, work goes to the Trash and tools' files are deleted", w.goes_to_trash(true, true) && !t.goes_to_trash(true, true) && !w.remembered());
    check("everything ticked for you comes back by itself", engine::build().iter().all(|c| c.level != engine::Level::Safe || c.comes_back));
    for n in [".claude.json", ".openclaw/workspace", ".gemini/tmp", ".kiro/sessions", ".local/share/muse/sessions"] { check(&format!("{} can't be added", n), engine::can_add(&home.join(n), false).is_err()); }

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
    chats::forget();
    let mut found = chats::read(&c, &|| false);
    let n = |x: Pile| found.iter().filter(|r| r.pile == x && !r.new).count();
    check("each pile has its row", n(Pile::Helpers) == 1 && n(Pile::Extras) == 1 && n(Pile::Chats) == 1);
    check("the chat in use is listed apart, as in use", found.iter().filter(|r| r.new).count() == 1 && found.iter().any(|r| r.new && r.busy && r.pile == Pile::Chats));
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
    // recent chats: only by a tick of their own, and never one in use
    let recent = p.join("-w/77777777-2222-3333-4444-555555555555.jsonl");
    put(&recent, "{}", 3);
    let mut picked = |v: Vec<PathBuf>| { c.picks = v.into_iter().collect(); measure(&c).files };
    check("ticking the old chats leaves the recent one", picked(vec![chats::token(Pile::Chats)]) == 1);
    check("ticking the recent chats leaves the old one and the one in use", picked(vec![chats::token_of(Pile::Chats, true)]) == 1);
    check("one recent chat can be ticked, the one in use can't", picked(vec![chats::as_new(&recent)]) == 1 && picked(vec![chats::as_new(&p.join("-w").join(format!("{}.jsonl", live)))]) == 0);
    c.picks = [chats::as_new(&recent)].into_iter().collect();
    clean(&c);
    check("it goes, and the others stay", !recent.exists() && p.join("-w").join(format!("{}.jsonl", id)).exists() && p.join("-w").join(format!("{}.jsonl", live)).exists());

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
    held(home, &check);
    grown(home, &check);
    cleaning(home, &check);
    put_back(home, &check);
    leftovers(home, &check);
    good.get()
}

// What's held back, what belongs to another item, and sizes that say what would really be freed.
fn held(home: &Path, check: &dyn Fn(&str, bool)) {
    // one folder for each chat: recent ones only by a tick of their own, never one in use
    let r = home.join("w/tmpai");
    for (f, days) in [("old/a", 40), ("recent/a", 3), ("recent/b", 3), ("now/a", 0)] { put(&r.join(f), "x", days); }
    for (d, days) in [("old", 40), ("recent", 3), ("now", 3)] { date(&r.join(d), days); }
    let mut c = cat(&r, true);
    c.kind = Kind::Subfolders; c.sessions = true; c.level = Level::Caution; c.default_age = 14 * DAY; c.age_minutes = 14 * DAY;
    let m = measure(&c);
    check("recent work is held back, and what's in use isn't even offered", m.files == 1 && m.held > 0 && m.held == 2 * m.bytes);
    let mut rows = inside::list(&c, &r);
    let all = rows.iter_mut().all(|e| inside::measure(&c, e, &|| false));
    let is = |n: &str| rows.iter().find(|e| e.name == n).map(|e| (e.recent, e.busy)).unwrap_or((false, false));
    check("the list knows which are recent and which are in use", all && is("old") == (false, false) && is("recent") == (true, false) && is("now").1);
    c.checked = false;
    c.picks = [r.join("recent"), r.join("now")].into_iter().collect();
    check("a recent one can be ticked, one in use stays", measure(&c).files == 2);
    c.picks.clear(); c.checked = true;
    clean(&c);
    check("a clean takes only the old one", !r.join("old").exists() && r.join("recent/a").exists() && r.join("now/a").exists());

    // a part that has a row of its own isn't counted twice
    let r = home.join("w/added");
    for f in ["a", "inner/b", "ai/s1/c"] { put(&r.join(f), "x", 40); }
    let mut c = cat(&r, true);
    c.within = vec![r.join("inner")];
    c.elsewhere = vec![r.join("ai").to_string_lossy().to_string()];
    check("what has a row of its own is counted there only", measure(&c).files == 1);
    clean(&c);
    check("and is left alone", !r.join("a").exists() && r.join("inner/b").exists() && r.join("ai/s1/c").exists());

    // one file with two names frees its space once, and only when both go; a sparse file counts for what it takes up
    let r = home.join("w/links");
    for f in ["in/a", "in/b"] { picture(&r.join(f), 5); }
    let _ = fs::hard_link(r.join("in/a"), r.join("outside"));
    let _ = fs::hard_link(r.join("in/b"), r.join("in/c"));
    let mut c = cat(&r.join("in"), true);
    c.linked = true;
    let one = fs::metadata(r.join("in/b")).map(|m| engine::size_of(&m)).unwrap_or(0);
    let m = measure(&c);
    check("a file with two names is counted once, and not at all while one stays", one > 0 && m.bytes == one && on_sum(&m) == one);
    let s = home.join("w/sparse/f");
    put(&s, "x", 5);
    let _ = fs::OpenOptions::new().write(true).open(&s).and_then(|f| f.set_len(50 << 20));
    date(&s, 5);
    check("a sparse file counts for what it takes up", measure(&cat(&home.join("w/sparse"), true)).bytes < 1 << 20);

    // downloaded models go, your own stay
    let r = home.join("w/torch/checkpoints");
    for f in ["mine.pth", "resnet50-0676ba61.pth"] { put(&r.join(f), "x", 5); }
    let mut c = cat(&home.join("w/torch"), true);
    c.keep_like = Some("checkpoints".into()); c.comes_back = true;
    clean(&c);
    check("a model you may have trained stays, a downloaded one goes", r.join("mine.pth").exists() && !r.join("resnet50-0676ba61.pth").exists());

    // what's free right away, and what waits in the Trash
    let (work, tools) = (cat(&r, true), Cat { comes_back: true, ..cat(&r, true) });
    check("only work waits in the Trash", work.bin_on().len() == 1 && tools.bin_on().is_empty());
    let said = disks::says(&disks::Line { name: "System disk".into(), total: 100 << 30, free: 10 << 30, ticked: 5 << 30, trash: 2 << 30, ..Default::default() }, false);
    check("a disk's line never adds the two together", said.contains("+ 2.0 GB when you empty the Trash") && !said.contains("after cleaning"));
}

// What grew since the last look at the same place.
fn grown(home: &Path, check: &dyn Fn(&str, bool)) {
    let node = |p: PathBuf, size: u64, kids: Vec<Node>| Node { name: p.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default(), path: p, size, files: 1, own_size: 0, own_files: 0, denied: false, kids };
    let gb = 1u64 << 30;
    let look = |videos: u64, games: u64| node(home.to_path_buf(), videos + games, vec![node(home.join("Videos"), videos, vec![]), node(home.join("Games"), games, vec![])]);
    let now = std::time::SystemTime::now();
    let before = now - std::time::Duration::from_secs(3 * 86400);
    check("the first look has nothing to compare with", grew::at(&look(4 * gb, 5 * gb), before).is_none());
    let more = grew::at(&look(12 * gb, 5 * gb + gb / 2), now).map(|g| g.1).unwrap_or_default();
    check("only what grew by 1 GB or more is said", more.len() == 1 && more[0].name == "Videos" && more[0].more == 8 * gb);
    grew::forget();
    check("forgotten, it's gone", grew::at(&look(40 * gb, 5 * gb), now).is_none());
}

// Put back the last clean, or empty only that.
fn put_back(home: &Path, check: &dyn Fn(&str, bool)) {
    let bin = home.join(".local/share/Trash/files");
    let run = |r: &Path| { lastclean::begin(); let _ = watched(&cat(r, true), true, false); lastclean::collect(); lastclean::still().1 };
    let r = home.join("w/back");
    for f in ["a", "sub/x", "sub/y"] { put(&r.join(f), f, 5); }
    let ours = run(&r);
    check("a clean remembers what it put in the Trash", lastclean::noted() && ours.len() == 2 && !r.join("a").exists() && !r.join("sub").exists());
    put(&r.join("a"), "newer", 0);
    let o = lastclean::put_back(&ours);
    check("put back: each thing is where it was", o.back == 1 && r.join("sub/x").exists() && r.join("sub/y").exists());
    check("put back never writes over anything", o.left == 1 && fs::read_to_string(r.join("a")).unwrap_or_default().starts_with("newer") && lastclean::still().1.len() == 1);
    let others = fs::read_dir(&bin).map(|d| d.count()).unwrap_or(0);
    let freed = lastclean::empty_these(&[]);
    check("only what you were shown is emptied", freed == 0 && lastclean::still().1.len() == 1);
    let freed = lastclean::empty_these(&ours);
    check("emptying only this leaves the rest of the Trash", freed > 0 && lastclean::still().1.is_empty() && others > 1 && fs::read_dir(&bin).map(|d| d.count()).unwrap_or(0) == others - 1);
    // the folder it was in leads somewhere else now
    let r = home.join("w/gone");
    put(&r.join("in/only"), "x", 5);
    let ours = run(&r);
    let _ = fs::create_dir_all(home.join("w/elsewhere"));
    let _ = fs::remove_dir(r.join("in"));
    let _ = std::os::unix::fs::symlink(home.join("w/elsewhere"), r.join("in"));
    let o = lastclean::put_back(&ours);
    check("put back never goes through a link", ours.len() == 1 && o.back == 0 && o.left == 1 && !home.join("w/elsewhere/only").exists());
}

// Render leftovers: with a finished video they can go, without one they're held back.
fn leftovers(home: &Path, check: &dyn Fn(&str, bool)) {
    for p in ["film", "draftless"] { for i in 0..120 { picture(&home.join(p).join(format!("renders/main/frame_{:04}.png", i)), 5); } }
    picture(&home.join("film/renders/final.mp4"), 3);
    put(&home.join("film/renders/main/notes.txt"), "x", 5);
    frames::forget();
    let mut c = Cat { kind: Kind::Frames, level: Level::Caution, roots: Vec::new(), ..cat(home, true) };
    let m = measure(&c);
    let (ready, waiting) = (m.runs.iter().find(|r| r.project() == "film").cloned(), m.runs.iter().find(|r| r.project() == "draftless").cloned());
    let (ready, waiting) = match (ready, waiting) { (Some(a), Some(b)) => (a, b), _ => { check("render leftovers are found", false); return; } };
    check("frames with a finished video can go", m.files == 120 && ready.why.is_none() && ready.video.is_some());
    check("frames without one are held back", m.held == waiting.bytes && !waiting.firm && waiting.why.is_some());
    c.runs = m.runs; c.bytes = m.bytes; c.files = m.files; c.held = m.held;
    check("and said apart", c.held_back() == waiting.bytes && !c.only_held());
    // a folder you added around them, and a file in it you added by itself
    for f in ["film/renders/loose", "film/renders/mine"] { put(&home.join(f), "x", 40); }
    let mut hub = cat(&home.join("film/renders"), true);
    hub.is_custom = true;
    hub.added_files = [home.join("film/renders/mine")].into_iter().collect();
    check("in a folder you added, what has a row of its own isn't counted again", measure(&hub).files == 2);   // loose and the video
    fs::rename(home.join("film/renders/final.mp4"), home.join("final.mp4")).ok();
    clean(&hub);
    fs::rename(home.join("final.mp4"), home.join("film/renders/final.mp4")).ok();
    check("and isn't cleaned with it either", !home.join("film/renders/loose").exists() && home.join("film/renders/mine").exists() && ready.dir.join("frame_0000.png").exists());
    let (a, b) = (home.join("w/copy/from"), home.join("w/copy/to"));
    put(&a.join("x"), "new", 5); put(&b.join("x"), "theirs", 5);
    let mut made = Vec::new();
    let failed = engine::copy_all(&a, &b, &mut made).is_err();
    engine::uncopy(&a, &b, &made);
    check("a copy never touches what's already there", failed && fs::read_to_string(b.join("x")).map(|t| t.starts_with("theirs")).unwrap_or(false));
    let (n, _) = watched(&c, true, false);
    check("only the frames go, and to the Trash", n.files == 120 && n.trashed == m.bytes && home.join("film/renders/main/notes.txt").exists() && home.join("film/renders/final.mp4").exists() && !ready.dir.join("frame_0000.png").exists());
    check("held-back frames stay", waiting.dir.join("frame_0000.png").exists());
    c.checked = false; c.picks = [waiting.key()].into_iter().collect();
    check("until you tick them", measure(&c).files == 120);
    let (n, _) = watched(&c, true, false);
    check("then they go", n.files == 120 && !waiting.dir.join("frame_0000.png").exists());
}

// Clean, and say what happened to each thing: its name, and whether it went to the Trash.
fn watched(c: &Cat, to_trash: bool, stop_at_first: bool) -> (Counter, Vec<String>) {
    let seen = Arc::new(Mutex::new(Vec::new()));
    let stop = Arc::new(AtomicBool::new(false));
    let (s2, stop2) = (seen.clone(), stop.clone());
    let mut n = Counter { cancel: Some(stop), ..Default::default() };
    n.on_item = Some(Box::new(move |p: &Path, _: u64, ok: bool, _: bool| {
        if ok { if let Ok(mut v) = s2.lock() { v.push(p.to_string_lossy().to_string()); } }
        if stop_at_first { stop2.store(true, Ordering::Relaxed); }
    }));
    engine::process(c, true, to_trash, &mut n);
    let v = seen.lock().map(|v| v.clone()).unwrap_or_default();
    (n, v)
}

// Both ways of cleaning. The Trash used here is the throwaway home's own, removed with it.
fn cleaning(home: &Path, check: &dyn Fn(&str, bool)) {
    let bin = home.join(".local/share/Trash/files");
    if !gtk::glib::user_data_dir().starts_with(home) { check("the test has a Trash of its own", false); return; }
    let exists = |p: PathBuf| fs::symlink_metadata(p).is_ok();
    put(&home.join("w/outside"), "x", 5);
    for (way, to_trash) in [("deleted", false), ("to the Trash", true)] {
        let r = home.join(if to_trash { "w/trashed" } else { "w/deleted" });
        for f in ["whole/a", "whole/b", "whole/sub/c", "part/old", "kept/x", "kept/y", "out/memory/m", "out/o", "linked/z", "holds/p", "holds/q"] { put(&r.join(f), f, 5); }
        put(&r.join("part/new"), "x", 0);
        let _ = fs::create_dir_all(r.join("holds/fresh"));
        let _ = std::os::unix::fs::symlink(home.join("w/outside"), r.join("linked/l"));
        custom::set_skipped(&r.join("kept/x").to_string_lossy(), true);
        let mut c = cat(&r, true);
        c.age_minutes = DAY;
        c.exclude.insert("memory".into());
        let m = measure(&c);
        let (n, seen) = watched(&c, to_trash, false);
        check(&format!("{}: what should stay stays", way), ["part/new", "kept/x", "out/memory/m", "linked/l", "holds/fresh"].iter().all(|f| exists(r.join(f))) && exists(home.join("w/outside")));
        check(&format!("{}: the rest goes", way), ["whole", "part/old", "kept/y", "out/o", "linked/z", "holds/p", "holds/q"].iter().all(|f| !exists(r.join(f))));
        check(&format!("{}: as much as was measured", way), m.files == 9 && n.files == 9 && m.bytes == if to_trash { n.trashed } else { n.bytes });
        if to_trash {
            check("a whole folder is moved as one", seen.iter().any(|s| s.ends_with("/whole/ (3 files)")) && bin.join("whole/sub/c").exists());
            check("a folder with something to keep isn't", !exists(bin.join("holds")) && !exists(bin.join("linked")) && !exists(bin.join("kept")));
        }
    }

    // hand picks and session folders are moved as one too
    let r = home.join("w/picked");
    for f in ["choice/a", "choice/b", "other/a"] { put(&r.join(f), f, 0); }
    let mut c = cat(&r, false);
    c.picks.insert(r.join("choice"));
    let (n, seen) = watched(&c, true, false);
    check("a picked folder is moved as one", n.files == 2 && seen.len() == 1 && bin.join("choice/b").exists() && r.join("other/a").exists());
    let r = home.join("w/sessions");
    for f in ["session/a", "session/b"] { put(&r.join(f), f, 5); }
    let mut c = cat(&r, true);
    c.kind = Kind::Subfolders;
    let (n, seen) = watched(&c, true, false);
    check("a session folder is moved as one", n.files == 2 && seen.len() == 1 && bin.join("session/b").exists() && r.exists());

    // a chat goes before its name; a chat that stays keeps its name
    for (way, to_trash) in [("deleted", false), ("to the Trash", true)] {
        let r = home.join(if to_trash { "w/chats-t" } else { "w/chats-d" });
        for id in ["goes", "stays"] { for f in [".jsonl", "/custom-title.json", "/tool-results/1"] { put(&r.join(format!("-p/{}{}{}", if to_trash { "t" } else { "d" }, id, f)), "x", 5); } }
        let name = |id: &str, f: &str| r.join(format!("-p/{}{}{}", if to_trash { "t" } else { "d" }, id, f));
        custom::set_skipped(&name("stays", ".jsonl").to_string_lossy(), true);
        let mut c = cat(&r, true);
        c.by_chat = true;
        let _ = watched(&c, to_trash, false);
        check(&format!("{}: a chat goes with its name", way), !exists(name("goes", ".jsonl")) && !exists(name("goes", "")));
        check(&format!("{}: a chat that stays keeps its name", way), exists(name("stays", ".jsonl")) && exists(name("stays", "/custom-title.json")) && !exists(name("stays", "/tool-results/1")));
    }

    // Stop
    let r = home.join("w/stop");
    for d in ["s1", "s2", "s3"] { for f in ["a", "b"] { put(&r.join(d).join(f), "x", 5); } }
    let (n, _) = watched(&cat(&r, true), true, true);
    check("Stop stops moving to the Trash", n.files == 2 && ["s1", "s2", "s3"].iter().filter(|d| r.join(d).exists()).count() == 2);
    let r = home.join("w/many");
    for i in 0..3000 { put(&r.join(format!("d{}/f{}", i % 30, i)), "", 5); }
    let c = cat(&r, true);
    let (n, _) = watched(&c, false, true);
    let left = measure(&c).files;
    check("Stop stops deleting, and what went is counted", left > 0 && left + n.files == 3000);
    for i in 0..3000 { put(&r.join(format!("d{}/f{}", i % 30, i)), "", 5); }
    let t = std::time::Instant::now();
    let (n, _) = watched(&c, false, false);
    println!("TIME {} small files deleted in {} ms", n.files, t.elapsed().as_millis());
    check("every file goes, and the emptied folders with them", n.files == 3000 && n.skipped == 0 && r.exists() && fs::read_dir(&r).map(|d| d.count()).unwrap_or(1) == 0);
}
