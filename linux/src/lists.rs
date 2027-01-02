// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// The item panel's lists: an item's files and folders, AI chats by name, video render leftovers, and what's in the Trash.
// Everything is read on another thread; the lists are drawn from what's been read so far.

use super::*;
use crate::chats::{self, Pile};
use crate::frames::Run;
use crate::inside::{self, Did, Entry, Kids};
use crate::lastclean;
use crate::trashlist;
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::atomic::AtomicU64;
use std::time::SystemTime;

const FIRST: usize = 8;      // each group's small ones wait behind its own "Show the other 149"
const MAX: usize = 300;

// What the open item's list has read, and what's unfolded in it.
#[derive(Default)]
pub struct Look {
    id: String,
    loading: bool,
    loaded: bool,
    stale: bool,                       // a clean or a new scan: read it again
    age: u32,                          // the age it was read for
    rows: Vec<Entry>,
    kids: Kids,                        // what's in each folder opened in place
    open: HashSet<PathBuf>,
    full: HashSet<PathBuf>,            // opened folders shown in full
    groups: HashMap<PathBuf, u8>,      // set when the list is put in order, so a tick never moves a row under the pointer
    ordered: Option<(bool, u32)>,      // the tick and the age it was put in order for
    shown: HashSet<u8>,                // groups shown in full
    tops: HashMap<PathBuf, SystemTime>,
    chats: Vec<chats::Row>,
    order: Vec<Key>,
    pile_open: HashSet<Key>,
    pile_full: HashSet<Key>,
    shut: HashSet<PathBuf>,            // render leftovers: projects folded away
    kept_first: HashSet<PathBuf>,      // kept when the list opened: after the rest
    trash: Option<Vec<trashlist::Item>>,
    trash_full: bool,
    last: Option<(SystemTime, Vec<lastclean::Entry>)>,   // what the last clean put in the Trash and is still there
    said: Option<String>,              // how putting it back, or emptying just that, went
    into_done: bool,
}

#[derive(Default)]
pub struct Lists { look: RefCell<Look>, gen: Arc<AtomicU64>, folds: Cell<u64> }

enum Got { Rows(Vec<Entry>), Files(Vec<Entry>, Kids), Chats(Vec<chats::Row>), Trash(Option<Vec<trashlist::Item>>, SystemTime, Vec<lastclean::Entry>) }

// The panel was opened afresh: listed and sorted again.
pub fn fresh(u: &Ui) { u.lists.gen.fetch_add(1, Ordering::Relaxed); *u.lists.look.borrow_mut() = Look::default(); }

// Files may have changed: read again the next time it's shown, keeping what's in view until then.
pub fn stale(u: &Ui) { u.lists.look.borrow_mut().stale = true; }

// Start reading what this item's list needs, unless it's there or on its way.
fn load(u: &Rc<Ui>, c: &Cat) {
    let open: Vec<PathBuf> = {
        let mut l = u.lists.look.borrow_mut();
        if l.id != c.id { *l = Look { id: c.id.clone(), ..Default::default() }; l.pile_open.insert((Pile::Chats, false)); }
        let same_age = l.age == c.age_minutes;
        if (l.loading || l.loaded) && same_age && !l.stale { return; }
        l.loading = true; l.stale = false; l.age = c.age_minutes;
        l.open.iter().cloned().collect()
    };
    let gen = u.lists.gen.fetch_add(1, Ordering::Relaxed) + 1;
    let (now, item) = (u.lists.gen.clone(), c.clone());
    let (tx, rx) = mpsc::channel::<Got>();
    std::thread::spawn(move || {
        let stop = || now.load(Ordering::Relaxed) != gen;
        if item.kind == Kind::Trash {
            let dir = item.roots.iter().find(|r| r.ends_with("files")).and_then(|r| r.parent());
            let (at, ours) = lastclean::still();
            let _ = tx.send(Got::Trash(match dir { Some(d) => trashlist::read(d), None => Some(vec![]) }, at, ours));
            return;
        }
        if item.by_chat {
            let mut rows = chats::read(&item, &stop);
            let codex = chats::codex_names();
            // the chats themselves first, since theirs are the names you check
            for first in [true, false] {
                let mut done: HashMap<Key, usize> = HashMap::new();
                for r in rows.iter_mut().filter(|r| (r.pile == Pile::Chats) == first) {
                    if stop() { return; }
                    let n = done.entry(key_of(r)).or_insert(0);
                    *n += 1;
                    if *n <= MAX { chats::name(r, &codex); }
                }
                if tx.send(Got::Chats(rows.clone())).is_err() { return; }
            }
            return;
        }
        let mut rows: Vec<Entry> = item.usable_roots().iter().flat_map(|r| inside::list(&item, r)).collect();
        rows.sort_by(|a, b| b.dir.cmp(&a.dir).then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase())));
        if tx.send(Got::Rows(rows.clone())).is_err() { return; }
        for e in rows.iter_mut() { if !inside::measure(&item, e, &stop) { return; } }
        let mut kids = Kids::new();
        for d in open { match unfold(&item, &d, &stop) { Some(k) => { kids.insert(d, k); } None => return } }
        let _ = tx.send(Got::Files(rows, kids));
    });
    let (uu, id) = (u.clone(), c.id.clone());
    glib::timeout_add_local(Duration::from_millis(60), move || {
        if uu.lists.gen.load(Ordering::Relaxed) != gen { return glib::ControlFlow::Break; }
        let (mut any, mut over) = (false, false);
        loop {
            match rx.try_recv() {
                Ok(g) => { any = true; take(&uu, g); }
                Err(mpsc::TryRecvError::Empty) => break,
                Err(_) => { over = true; break; }
            }
        }
        if over { uu.lists.look.borrow_mut().loading = false; }
        if (any || over) && uu.st.borrow().open.as_deref() == Some(id.as_str()) {
            if over { into(&uu); drop_busy(&uu, &id); }
            fill_panel(&uu);
        }
        if over { glib::ControlFlow::Break } else { glib::ControlFlow::Continue }
    });
}

fn take(u: &Ui, g: Got) {
    let mut l = u.lists.look.borrow_mut();
    match g {
        Got::Rows(r) => if l.rows.is_empty() { l.rows = r; },   // names first; a list already in view waits for its figures
        Got::Files(r, k) => {
            l.tops = r.iter().filter(|e| e.dir).map(|e| (e.path.clone(), e.newest.map(|n| n.max(e.own)).unwrap_or(e.own))).collect();
            l.rows = r;
            let gone: Vec<PathBuf> = l.open.iter().filter(|p| !k.contains_key(*p) && !p.is_dir()).cloned().collect();
            for p in gone { l.open.remove(&p); }
            l.kids = k;
            l.ordered = None;
            l.loaded = true;
        }
        Got::Chats(r) => {
            if l.order.is_empty() {   // the biggest pile first; put in order once, never while you're in it
                let skip = engine::custom::skip();
                l.kept_first = r.iter().filter_map(|x| x.path.clone()).filter(|p| engine::custom::is_skipped(p, &skip)).collect();
                let mut sums: Vec<(Key, u64)> = Vec::new();
                for x in &r { match sums.iter_mut().find(|s| s.0 == key_of(x)) { Some(s) => s.1 += x.old, None => sums.push((key_of(x), x.old)) } }
                sums.sort_by(|a, b| a.0.1.cmp(&b.0.1).then(b.1.cmp(&a.1)));   // the recent ones apart, after the old
                if !r.iter().any(|x| !x.new) { l.pile_open.insert((Pile::Chats, true)); }
                l.order = sums.into_iter().map(|s| s.0).collect();
            }
            for x in &r { if !l.order.contains(&key_of(x)) { l.order.push(key_of(x)); } }
            l.order.sort_by_key(|k| k.1);   // stable
            l.chats = r; l.loaded = true;
        }
        Got::Trash(t, at, ours) => { l.trash = t; l.last = Some((at, ours)); l.loaded = true; }
    }
}

// A chat's folder that somebody works in now stays, so a tick on it goes.
fn drop_busy(u: &Ui, id: &str) {
    let l = u.lists.look.borrow();
    let busy: Vec<&PathBuf> = l.rows.iter().filter(|e| e.busy).map(|e| &e.path).collect();
    if busy.is_empty() { return; }
    let mut st = u.st.borrow_mut();
    if let Some(c) = st.cats.iter_mut().find(|c| c.id == id) { c.picks.retain(|p| !busy.iter().any(|b| p.starts_with(b))); }
}

// What's in a folder, measured, biggest first; empty folders add nothing.
fn unfold(c: &Cat, dir: &Path, stop: &dyn Fn() -> bool) -> Option<Vec<Entry>> {
    let mut v = inside::list(c, dir);
    for e in v.iter_mut() { if !inside::measure(c, e, stop) { return None; } }
    v.retain(|e| !inside::is_empty(e));
    v.sort_by(|a, b| b.size.cmp(&a.size));
    Some(v)
}

// A folder opens under its own row, or closes. It's read afresh each time, so nothing new in it goes unseen.
fn toggle_folder(u: &Rc<Ui>, id: &str, dir: PathBuf) {
    {
        let mut l = u.lists.look.borrow_mut();
        l.kids.remove(&dir);
        if l.open.remove(&dir) { drop(l); fill_panel(u); return; }
        l.open.insert(dir.clone());
    }
    fill_panel(u);
    let c = match u.st.borrow().cats.iter().find(|c| c.id == id) { Some(c) => c.clone(), None => return };
    let turn = u.lists.folds.get() + 1;
    u.lists.folds.set(turn);
    let (tx, rx) = mpsc::channel::<Vec<Entry>>();
    let d = dir.clone();
    std::thread::spawn(move || { if let Some(v) = unfold(&c, &d, &|| false) { let _ = tx.send(v); } });
    let (uu, id) = (u.clone(), id.to_string());
    glib::timeout_add_local(Duration::from_millis(40), move || {
        let got = match rx.try_recv() { Ok(v) => v, Err(mpsc::TryRecvError::Empty) => return glib::ControlFlow::Continue, Err(_) => return glib::ControlFlow::Break };
        let wanted = {
            let mut l = uu.lists.look.borrow_mut();
            let w = l.id == id && l.open.contains(&dir);
            if w { l.kids.insert(dir.clone(), got); }
            w
        };
        if wanted && uu.st.borrow().open.as_deref() == Some(id.as_str()) { fill_panel(&uu); }
        glib::ControlFlow::Break
    });
}

// test hook: --into fold:N opens the Nth folder in the list
fn into(u: &Rc<Ui>) {
    let n = match u.opts.into.as_deref().and_then(|s| s.strip_prefix("fold:")).and_then(|s| s.parse::<usize>().ok()) { Some(n) => n, None => return };
    let (id, dir) = {
        let mut l = u.lists.look.borrow_mut();
        if l.into_done || !l.loaded { return; }
        l.into_done = true;
        let mut dirs: Vec<&Entry> = l.rows.iter().filter(|e| e.dir && !inside::is_empty(e)).collect();
        dirs.sort_by(|a, b| b.size.cmp(&a.size));
        (l.id.clone(), dirs.get(n).map(|e| e.path.clone()))
    };
    if let Some(d) = dir { let uu = u.clone(); glib::idle_add_local_once(move || toggle_folder(&uu, &id, d)); }
}

// ---- parts the lists share ----

fn later(u: &Rc<Ui>, f: impl FnOnce(&Rc<Ui>) + 'static) { let uu = u.clone(); glib::idle_add_local_once(move || f(&uu)); }   // once the click is over

fn link(text: &str) -> gtk::Button {
    let b = gtk::Button::with_label(text);
    b.add_css_class("link-btn"); b.set_valign(gtk::Align::Center);
    b
}

fn cut(l: &gtk::Label) { l.set_ellipsize(gtk::pango::EllipsizeMode::End); }

fn chevron(open: bool) -> gtk::DrawingArea {
    let d = gtk::DrawingArea::new();
    d.set_content_width(14); d.set_content_height(14); d.set_valign(gtk::Align::Center);
    d.set_draw_func(move |_, cr, _, _| {
        crate::theme::rgb(cr, crate::theme::pal().soft);
        cr.set_line_width(1.6);
        cr.set_line_cap(gtk::cairo::LineCap::Round);
        if open { cr.move_to(2.0, 5.0); cr.line_to(7.0, 10.0); cr.line_to(12.0, 5.0); } else { cr.move_to(5.0, 2.0); cr.line_to(10.0, 7.0); cr.line_to(5.0, 12.0); }
        let _ = cr.stroke();
    });
    d
}

// 0 off, 1 some of it (a dash), 2 on
fn tick_box(state: u8, locked: bool) -> gtk::CheckButton {
    let b = gtk::CheckButton::new();
    b.set_active(state > 0);
    b.set_inconsistent(state == 1);
    b.set_sensitive(!locked);
    b.set_valign(gtk::Align::Center);
    b
}

// how wide a text is under a row's name
fn wide(u: &Ui, text: &str) -> f64 { let l = layout(&u.explain, "Schibsted Grotesk 9"); l.set_text(text); l.pixel_size().0 as f64 }

fn room(u: &Ui) -> f64 { u.panel_w.get() as f64 - 60.0 }   // a line's width in the panel

// What to do here, with Tick all and Untick all only when they would do something. all: what Tick all is called here (empty: none).
fn bar(u: &Rc<Ui>, c: &Cat, state: &str, hint: &str, all_words: &str) {
    let b = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    b.add_css_class("rowline"); b.set_margin_top(4);
    let s = label(state, "list-do"); s.set_valign(gtk::Align::Center); cut(&s);
    b.append(&s);
    let h = label(hint, "row-sub"); h.set_hexpand(true); h.set_valign(gtk::Align::Center); cut(&h);
    b.append(&h);
    if !c.admin {
        for (text, all, show) in [(all_words, true, !c.checked && !all_words.is_empty()), ("Untick all", false, c.checked || c.partial())] {
            if !show { continue; }
            let k = link(text);
            k.set_margin_bottom(4);
            let (uu, id) = (u.clone(), c.id.clone());
            k.connect_clicked(move |_| { let id = id.clone(); later(&uu, move |u| set_item(u, &id, all)); });   // what you always keep stays kept
            b.append(&k);
        }
    }
    u.panel.append(&b);
}

fn note(u: &Ui, text: &str) { let l = label(text, "group-note"); l.set_margin_top(6); l.set_margin_bottom(6); cut(&l); u.panel.append(&l); }

fn show_in_files(p: &Path) { let _ = gtk::gio::AppInfo::launch_default_for_uri(&gtk::gio::File::for_path(p).uri(), None::<&gtk::gio::AppLaunchContext>); }

// name and size on one line, the words under it on the next
fn two_lines(title: &str, class: &str, size: &str, sub: &str, sub_class: &str) -> gtk::Box {
    let col = gtk::Box::new(gtk::Orientation::Vertical, 1);
    let line = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    let n = label(title, class); n.set_hexpand(true); cut(&n);
    line.append(&n);
    let s = label(size, "row-sub"); s.set_valign(gtk::Align::Center);
    line.append(&s);
    col.append(&line);
    let s = label(sub, sub_class); cut(&s);
    col.append(&s);
    col.set_hexpand(true);
    col
}

// ---- an item's files and folders ----

// In a ticked item everything ticked is cleaned and unticking keeps a file or folder for good; in an unticked item,
// ticking picks just that, for the next clean. A folder opens in place.
pub fn files(u: &Rc<Ui>, c: &Cat) {
    load(u, c);
    let skip = engine::custom::skip();
    let whole = inside::whole(c);
    {   // put in order: when it's first measured, and when the age or the tick on the whole item changes
        let mut l = u.lists.look.borrow_mut();
        let now = Some((whole, c.age_minutes));
        if l.loaded && l.ordered != now {
            let groups = l.rows.iter().map(|e| (e.path.clone(), inside::group_of(c, e, &skip, &l.tops))).collect();
            l.groups = groups;
            l.ordered = now;
        }
    }
    let l = u.lists.look.borrow();
    let group = |e: &Entry| l.groups.get(&e.path).copied().unwrap_or(0);
    let mut rows: Vec<&Entry> = l.rows.iter().filter(|e| !inside::is_empty(e)).collect();
    if l.loaded { rows.sort_by(|a, b| (group(a) == 2, group(a) == 3, group(a)).cmp(&(group(b) == 2, group(b) == 3, group(b))).then(b.size.cmp(&a.size))); }
    let heads = l.loaded && rows.iter().any(|e| group(e) != group(rows[0]));
    let state = if c.admin { "A system folder, cleaned as a whole".to_string() } else if c.checked && !c.plus() && !(c.yours > 0 && c.bytes == 0 && c.files == 0) { "Untick what should always stay".to_string() }
        else if !c.picks.is_empty() { format!("{}{} ticked{}", c.picks.len(), if c.plus() { " of yours" } else { "" }, c.pick_bytes.map(|b| format!("  \u{00B7}  {}", fmt(b))).unwrap_or_default()) }
        else { "Tick what to delete".to_string() };
    let hint = if c.partial() && inside::cutoff(c).is_some() { "whatever their age" } else if !whole && !c.partial() && l.loaded && rows.len() > 1 && !heads { "biggest first" } else { "" };
    bar(u, c, &state, hint, "Tick all");
    if rows.is_empty() { note(u, if l.loaded { "Empty" } else { "looking inside\u{2026}" }); }
    if !l.loaded {
        for e in rows.iter().take(FIRST) { file_row(u, c, e, 0, 0, &l, &skip); }
        if rows.len() > FIRST { note(u, &format!("+ {} more", engine::thousands((rows.len() - FIRST) as u64))); }
        return;
    }
    for g in [0u8, 1, 3, 2] {
        let mine: Vec<&Entry> = rows.iter().filter(|e| group(e) == g).copied().collect();
        if mine.is_empty() { continue; }
        let apart = g == 1 && c.sessions;   // recent chats' folders: always under their own heading
        if heads || apart {
            let changed_since = g == 2 && mine.iter().any(|e| !engine::custom::is_skipped(&e.path, &skip));
            let text = if changed_since { "Some of these are ticked again".to_string() } else { inside::heading(c, g) };
            let class = if apart || (g == 1 || g == 3) && !whole { "group-warn" } else { "group-head" };
            let line = gtk::Box::new(gtk::Orientation::Horizontal, 8);
            line.set_margin_top(8); line.set_margin_bottom(3);
            let h = label(&text, class); h.set_hexpand(true); cut(&h);
            line.append(&h);
            if g == 2 && !changed_since && !c.admin {   // everything you once unticked, ticked again
                let k = link("Tick these");
                let (uu, id, these) = (u.clone(), c.id.clone(), mine.iter().map(|e| (*e).clone()).collect::<Vec<Entry>>());
                k.connect_clicked(move |_| { let (id, these) = (id.clone(), these.clone()); later(&uu, move |u| tick_kept(u, &id, &these)); });
                line.append(&k);
            }
            // exactly the rows this ticks, and what they hold: none that's in use, none you unticked
            let few: Vec<Entry> = if apart { mine.iter().filter(|e| e.dir && !e.busy && !engine::custom::is_skipped(&e.path, &skip)).map(|e| (*e).clone()).collect() } else { Vec::new() };
            if few.len() > 1 {
                let all_on = few.iter().all(|e| inside::is_on(c, e, &skip));
                let short = if all_on { "Untick these".to_string() } else { format!("Tick these {}", few.len()) };
                let sum: u64 = few.iter().map(|e| e.size.unwrap_or(0)).sum();
                let long = format!("{}  \u{00B7}  {}", short, fmt(sum));
                // when it's tight the amount gives way, never the warning
                let mut pick = (text.clone(), short.clone());
                'fit: for t in if sum > 0 && !all_on { vec![long, short] } else { vec![short] } {
                    for h in [text.as_str(), "Held back. Only what you\u{2019}re done with", "Only if you\u{2019}re done"] {
                        if wide(u, h) + wide(u, &t) + 30.0 < room(u) { pick = (h.to_string(), t); break 'fit; }
                    }
                }
                h.set_text(&pick.0);
                let k = link(&pick.1);
                let (uu, id) = (u.clone(), c.id.clone());
                k.connect_clicked(move |_| { let (id, few) = (id.clone(), few.clone()); later(&uu, move |u| tick_few(u, &id, &few, all_on)); });
                line.append(&k);
            }
            u.panel.append(&line);
        }
        let all = l.shown.contains(&g);
        let cap = if all { MAX } else if g == 0 || g == 3 { FIRST } else if apart { 12 } else if g == 1 && whole { 3 } else { MAX };
        let n = if mine.len() <= cap + 2 { mine.len() } else { cap };   // never "Show the other 2"
        for e in mine.iter().take(n) { file_row(u, c, e, g, 0, &l, &skip); }
        if mine.len() > n {
            let left: u64 = mine.iter().skip(n).map(|e| e.size.unwrap_or(0)).sum();
            let rest = format!("\u{00B7}  {}{}", if left < 1024 { "under 1 KB".to_string() } else { fmt(left) }, if !whole { " together" } else if g == 0 { ", also cleaned" } else { ", also staying" });
            let count = engine::thousands((mine.len() - n) as u64);
            if all { note(u, &format!("+ {} smaller  {}", count, rest)); continue; }
            let t = gtk::Box::new(gtk::Orientation::Horizontal, 8);
            t.set_margin_top(6); t.set_margin_bottom(6); t.set_margin_start(28);
            let k = link(&format!("Show the other {}", count));
            let uu = u.clone();
            k.connect_clicked(move |_| { uu.lists.look.borrow_mut().shown.insert(g); later(&uu, fill_panel); });
            t.append(&k); t.append(&label(&rest, "row-sub"));
            u.panel.append(&t);
        }
    }
    let empties = l.rows.iter().filter(|e| inside::is_empty(e)).count();
    if empties > 0 { note(u, &format!("+ {} empty folder{}", engine::thousands(empties as u64), if empties == 1 { "" } else { "s" })); }
}

fn tick_kept(u: &Rc<Ui>, id: &str, these: &[Entry]) {
    let paths: Vec<PathBuf> = these.iter().map(|e| e.path.clone()).collect();
    engine::custom::release(&paths);
    if let Some(item) = u.st.borrow_mut().cats.iter_mut().find(|x| x.id == id) {
        let add: Vec<PathBuf> = these.iter().filter(|e| !e.busy && inside::by_hand(item, e) && !item.picks.iter().any(|q| e.path.starts_with(q))).map(|e| e.path.clone()).collect();
        item.picks.extend(add);
        item.pick_bytes = None;
    }
    u.lists.look.borrow_mut().ordered = None;
    changed(u, id, Did::Kept);
}

fn tick_few(u: &Rc<Ui>, id: &str, few: &[Entry], off: bool) {
    if let Some(item) = u.st.borrow_mut().cats.iter_mut().find(|x| x.id == id) {
        for e in few { item.picks.retain(|q| !q.starts_with(&e.path)); if !off { item.picks.insert(e.path.clone()); } }
        item.pick_bytes = None;
    }
    changed(u, id, Did::Picked);
}

fn file_row(u: &Rc<Ui>, c: &Cat, e: &Entry, group: u8, depth: i32, l: &Look, skip: &[String]) {
    let on = inside::is_on(c, e, skip);
    let aged = if inside::by_hand(c, e) { 2 } else { inside::age_of(c, e, &l.tops) };   // picked by hand, it goes whatever its age
    let locked = inside::locked(c, e, skip, &l.kids, &l.tops);
    let part = inside::partly(c, e, skip);
    let state = if on && aged == 0 { 0 } else if on && (aged == 1 || part) { 1 } else if on { 2 } else if part { 1 } else { 0 };
    let ind = depth.min(5) * 20;
    let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    row.add_css_class("rowline");
    row.set_margin_start(ind);
    row.set_tooltip_text(Some(&e.path.to_string_lossy()));   // where it really is
    let chk = tick_box(state, locked);
    {
        let (uu, id, e2) = (u.clone(), c.id.clone(), e.clone());
        chk.connect_toggled(move |_| {
            let (id, e3) = (id.clone(), e2.clone());
            later(&uu, move |u| {
                let did = {
                    let l = u.lists.look.borrow();
                    let mut st = u.st.borrow_mut();
                    let mut did = Did::Nothing;
                    if let Some(item) = st.cats.iter_mut().find(|x| x.id == id) {
                        did = inside::click(item, &e3, &l.kids, &l.tops);
                        if did != Did::Nothing { item.pick_bytes = None; }
                    }
                    did
                };
                changed(u, &id, did);
            });
        });
    }
    row.append(&chk);
    let opened = l.open.contains(&e.path);
    let room = room(u) - ind as f64 - 34.0 - if e.dir { 22.0 } else { 0.0 };
    let f = inside::face(c, e, group, depth > 0, skip, &l.tops, &|t| wide(u, t) <= room);
    let looking = opened && !l.kids.contains_key(&e.path);
    let words = two_lines(&f.title, if f.dim { "file-dim" } else { "file-name" }, &f.size, if looking { "Looking inside\u{2026}" } else { &f.sub }, if f.warn { "row-warn" } else { "row-sub" });
    if e.dir {
        let b = gtk::Button::new(); b.add_css_class("row-btn"); b.set_hexpand(true);
        let h = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        h.append(&words); h.append(&chevron(opened));
        b.set_child(Some(&h));
        let (uu, id, p) = (u.clone(), c.id.clone(), e.path.clone());
        b.connect_clicked(move |_| { let (id, p) = (id.clone(), p.clone()); later(&uu, move |u| toggle_folder(u, &id, p)); });
        row.append(&b);
    } else {
        words.set_margin_top(8); words.set_margin_bottom(8); words.set_margin_start(6); words.set_margin_end(6);
        row.append(&words);
    }
    u.panel.append(&row);
    let kids = match l.kids.get(&e.path) { Some(k) if opened => k, _ => return };
    let all = l.full.contains(&e.path);
    let n = if all { kids.len().min(MAX) } else if kids.len() <= FIRST + 2 { kids.len() } else { FIRST };
    for k in kids.iter().take(n) { file_row(u, c, k, group, depth + 1, l, skip); }
    // under an open folder: the rest of it, and a way to see it in the file manager
    let foot = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    foot.add_css_class("rowline");
    foot.set_margin_start((depth + 1).min(5) * 20 + 28);
    let left = engine::thousands((kids.len() - n) as u64);
    if kids.len() > n && !all {
        let k = link(&format!("Show the other {}", left));
        let (uu, p) = (u.clone(), e.path.clone());
        k.connect_clicked(move |_| { uu.lists.look.borrow_mut().full.insert(p.clone()); later(&uu, fill_panel); });
        foot.append(&k);
    } else if kids.len() > n { foot.append(&label(&format!("+ {} smaller", left), "row-sub")); }
    else if kids.is_empty() { foot.append(&label("Nothing in it to clean", "row-sub")); }
    foot.append(&hspacer());
    let o = link("Open in Files");
    o.set_margin_top(6); o.set_margin_bottom(6);
    let p = e.path.clone();
    o.connect_clicked(move |_| show_in_files(&p));
    foot.append(&o);
    u.panel.append(&foot);
}

fn changed(u: &Rc<Ui>, id: &str, did: Did) {
    if did == Did::Kept { u.described.borrow_mut().clear(); }
    fill_panel(u);
    if did != Did::Nothing { remeasure(u, id); }
}

// ---- AI chats, by name ----

type Key = (Pile, bool);   // a pile, and whether it's the one with what's newer than the age

fn key_of(r: &chats::Row) -> Key { (r.pile, r.new) }
fn pick_of(r: &chats::Row) -> Option<PathBuf> { r.path.as_ref().map(|p| if r.new { chats::as_new(p) } else { p.clone() }) }
fn kept(r: &chats::Row, skip: &[String]) -> bool { r.path.as_ref().map(|p| engine::custom::is_skipped(p, skip)).unwrap_or(false) }
fn pile_on(c: &Cat, k: Key) -> bool { c.checked && !k.1 || c.picks.contains(&chats::token_of(k.0, k.1)) }
fn row_on(c: &Cat, r: &chats::Row, skip: &[String]) -> bool { !r.busy && !kept(r, skip) && (pile_on(c, key_of(r)) || pick_of(r).map(|p| c.picks.contains(&p)).unwrap_or(false)) }

pub fn piles(u: &Rc<Ui>, c: &Cat) {
    load(u, c);
    let skip = engine::custom::skip();
    let l = u.lists.look.borrow();
    let state = if c.checked && !c.plus() { "Untick what should always stay".to_string() }
        else if !c.picks.is_empty() { match c.pick_bytes { Some(b) => format!("{} ticked", fmt(b + if c.checked { c.bytes } else { 0 })), None => "Measuring\u{2026}".to_string() } }
        else { "Tick what to delete".to_string() };
    let (any_old, any_new) = (l.chats.iter().any(|r| !r.new), l.chats.iter().any(|r| r.new));
    let all = if !l.loaded || any_old { if any_new { "Tick all older" } else { "Tick all" } } else { "" };
    bar(u, c, &state, if !c.checked && !c.partial() && l.loaded && l.order.len() > 1 { "biggest first" } else { "" }, all);
    if !l.loaded { note(u, "Reading your chats' names\u{2026}"); return; }
    let age = engine::fmt_age(c.age_minutes);
    if !any_old { note(u, &if c.age_minutes > 0 { format!("No chat here is older than {}.", age) } else { "No chats here.".to_string() }); }
    let mut headed = false;
    for k in l.order.iter().copied() {
        let (p, fresh) = k;
        let mut mine: Vec<&chats::Row> = l.chats.iter().filter(|r| key_of(r) == k).collect();
        if mine.is_empty() { continue; }
        if fresh && !headed {
            headed = true;
            let h = label(&format!("Used in the last {}. Tick only what you\u{2019}re done with", age), "group-warn");
            h.set_margin_top(12); h.set_margin_bottom(3); cut(&h);
            u.panel.append(&h);
        }
        mine.sort_by_key(|r| r.path.as_ref().map(|x| l.kept_first.contains(x)).unwrap_or(false));   // stable: biggest first stays
        let going: Vec<&&chats::Row> = mine.iter().filter(|r| !kept(r, &skip) && !r.busy).collect();
        let (n, size) = (going.len(), going.iter().map(|r| r.old).sum::<u64>());
        let in_use = mine.iter().filter(|r| r.busy).count();
        let on = pile_on(c, k);
        let some = if on { mine.iter().any(|r| kept(r, &skip)) } else { mine.iter().any(|r| row_on(c, r, &skip)) };
        let state = if n == 0 { 0 } else if on && !some { 2 } else if some { 1 } else { 0 };
        let (name, sub, class) = match p {
            Pile::Helpers => ("Logs AI helpers made while working".to_string(), "Your chats stay. You'll hardly ever need these.".to_string(), "row-sub"),
            Pile::Extras => ("Undo history and saved results".to_string(), if fresh { "You can't undo AI's recent edits any more." } else { "Your chats stay. You lose undo for old AI edits." }.to_string(), "row-sub"),
            Pile::Chats => (format!("{} {} chat{}", engine::thousands(n as u64), if fresh { "recent" } else { "old" }, if n == 1 { "" } else { "s" }),
                if in_use > 0 { format!("To the Trash. {} more in use, {}.", in_use, if in_use == 1 { "stays" } else { "stay" }) } else { "They go to the Trash until you empty it.".to_string() }, "row-warn"),
        };
        let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        row.add_css_class("rowline");
        let chk = tick_box(state, n == 0);
        let (uu, id) = (u.clone(), c.id.clone());
        chk.connect_toggled(move |_| { let id = id.clone(); later(&uu, move |u| tick_pile(u, &id, k)); });
        row.append(&chk);
        let open = l.pile_open.contains(&k);
        let b = gtk::Button::new(); b.add_css_class("row-btn"); b.set_hexpand(true);
        let h = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        h.append(&two_lines(&name, "row-name", "", &sub, class));
        let s = label(&fmt(size), "row-name"); s.set_valign(gtk::Align::Center);
        h.append(&s); h.append(&chevron(open));
        b.set_child(Some(&h));
        let uu = u.clone();
        b.connect_clicked(move |_| {
            { let mut l = uu.lists.look.borrow_mut(); if !l.pile_open.remove(&k) { l.pile_open.insert(k); } }
            later(&uu, fill_panel);
        });
        row.append(&b);
        u.panel.append(&row);
        if !open { continue; }
        const FEW: usize = 5;
        let full = l.pile_full.contains(&k);
        let show = mine.len().min(if full { MAX } else { FEW });
        for r in mine.iter().take(show) { chat_row(u, c, r, &skip); }
        if mine.len() > show {
            if full { note(u, &format!("+ {} smaller ones", engine::thousands((mine.len() - show) as u64))); continue; }
            let held = mine.iter().skip(show).filter(|r| kept(r, &skip)).count();
            let text = if mine.len() > MAX { format!("Show the biggest {}", MAX) }
                       else { format!("Show all {}{}", mine.len(), if held > 0 { format!(", with {} you unticked", held) } else { String::new() }) };
            let b = link(&text);
            b.set_halign(gtk::Align::Start); b.set_margin_start(56); b.set_margin_top(6); b.set_margin_bottom(6);
            let uu = u.clone();
            b.connect_clicked(move |_| { uu.lists.look.borrow_mut().pile_full.insert(k); later(&uu, fill_panel); });
            u.panel.append(&b);
        }
    }
    let held: u64 = l.chats.iter().filter(|r| kept(r, &skip)).map(|r| r.old).sum();
    if held >= 1 << 20 {   // everything you once unticked, ticked again in one go
        let b = link(&format!("Tick the {} you unticked", fmt(held)));
        b.set_halign(gtk::Align::Start); b.set_margin_top(10);
        let (uu, id) = (u.clone(), c.id.clone());
        b.connect_clicked(move |_| { let id = id.clone(); later(&uu, move |u| tick_kept_chats(u, &id)); });
        u.panel.append(&b);
    }
}

fn tick_kept_chats(u: &Rc<Ui>, id: &str) {
    {
        let skip = engine::custom::skip();
        let mut l = u.lists.look.borrow_mut();
        let back: Vec<chats::Row> = l.chats.iter().filter(|r| kept(r, &skip)).cloned().collect();
        let paths: Vec<PathBuf> = back.iter().filter_map(|r| r.path.clone()).collect();
        engine::custom::release(&paths);
        l.kept_first.clear();
        let mut st = u.st.borrow_mut();
        if let Some(item) = st.cats.iter_mut().find(|x| x.id == id) {
            for r in back.iter().filter(|r| !r.busy) { if !pile_on(item, key_of(r)) { if let Some(p) = pick_of(r) { item.picks.insert(p); } } }
            item.pick_bytes = None;
        }
    }
    changed(u, id, Did::Kept);
}

fn chat_row(u: &Rc<Ui>, c: &Cat, r: &chats::Row, skip: &[String]) {
    let is_kept = kept(r, skip) && !r.busy;
    let around = is_kept && !r.path.as_ref().map(|p| skip.iter().any(|k| Path::new(k) == p.as_path())).unwrap_or(false);   // a folder around it is kept: that decides
    let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    row.add_css_class("rowline");
    row.set_margin_start(28);
    let words = two_lines(r.title.as_deref().unwrap_or("\u{2026}"), if is_kept || r.busy { "file-dim" } else { "file-name" }, &fmt(r.old),
        &format!("{}{}{}", if r.busy { "In use, stays  \u{00B7}  " } else if around { "You unticked its whole folder  \u{00B7}  " } else if is_kept { "Unticked by you, stays  \u{00B7}  " } else { "" },
            r.place.as_deref().unwrap_or("Claude Code"), if r.busy { String::new() } else { format!("  \u{00B7}  used {}", engine::ago(r.used)) }), "row-sub");
    words.set_margin_top(7); words.set_margin_bottom(7);
    if r.path.is_some() && !around && !r.busy {
        let chk = tick_box(if row_on(c, r, skip) { 2 } else { 0 }, false);
        let (uu, id, r2) = (u.clone(), c.id.clone(), r.clone());
        chk.connect_toggled(move |_| { let (id, r) = (id.clone(), r2.clone()); later(&uu, move |u| tick_chat(u, &id, &r)); });
        row.append(&chk);
    } else { words.set_margin_start(28); }
    row.append(&words);
    u.panel.append(&row);
}

fn tick_chat(u: &Rc<Ui>, id: &str, r: &chats::Row) {
    let (path, pick) = match (r.path.clone(), pick_of(r)) { (Some(a), Some(b)) => (a, b), _ => return };
    let skip = engine::custom::skip();
    let was = kept(r, &skip);
    let mut did = Did::Picked;
    {
        let l = u.lists.look.borrow();
        let mut st = u.st.borrow_mut();
        let item = match st.cats.iter_mut().find(|x| x.id == id) { Some(i) => i, None => return };
        let k = key_of(r);
        let on = pile_on(item, k);
        if r.new && on && !was {   // one recent chat left out: the others stay ticked, one by one
            item.picks.remove(&chats::token_of(k.0, k.1));
            for x in l.chats.iter().filter(|x| key_of(x) == k && x.path != r.path && !x.busy && !kept(x, &skip)) { if let Some(p) = pick_of(x) { item.picks.insert(p); } }
        } else if was || on {   // unticked in a ticked pile, it stays until you tick it: one click either way
            engine::custom::set_skipped(&path.to_string_lossy(), !was);
            if was && !on { item.picks.insert(pick); }
            did = Did::Kept;
        } else if !item.picks.remove(&pick) { item.picks.insert(pick); }
        item.pick_bytes = None;
    }
    changed(u, id, did);
}

fn tick_pile(u: &Rc<Ui>, id: &str, k: Key) {
    {
        let l = u.lists.look.borrow();
        if l.chats.iter().filter(|r| key_of(r) == k).all(|r| r.busy) { return; }
        let mut st = u.st.borrow_mut();
        if let Some(item) = st.cats.iter_mut().find(|x| x.id == id) {
            let t = chats::token_of(k.0, k.1);
            if item.checked && !k.1 {   // the whole item was ticked: leave this pile out, keep the others
                item.checked = false;
                item.picks.retain(|q| chats::is_new(q));
                for q in l.order.iter().filter(|q| **q != k && !q.1 && l.chats.iter().any(|r| key_of(r) == **q)) { item.picks.insert(chats::token_of(q.0, false)); }
            } else if !item.picks.remove(&t) {
                for r in l.chats.iter().filter(|r| key_of(r) == k) { if let Some(x) = pick_of(r) { item.picks.remove(&x); } }
                item.picks.insert(t);
            }
            item.pick_bytes = None;
        }
        engine::settings::save(&st.cats);
    }
    changed(u, id, Did::Picked);
}

// ---- video render leftovers, project by project ----

fn run_on(c: &Cat, r: &Run) -> bool { !r.firm && (r.why.is_none() && c.checked || c.picks.contains(&r.key())) }

pub fn frames_list(u: &Rc<Ui>, c: &Cat) {
    { let mut l = u.lists.look.borrow_mut(); if l.id != c.id { *l = Look { id: c.id.clone(), ..Default::default() }; } }
    let l = u.lists.look.borrow();
    let ticked: u64 = c.runs.iter().filter(|r| run_on(c, r)).map(|r| r.bytes).sum();
    let ready: Vec<&Run> = c.runs.iter().filter(|r| r.why.is_none()).collect();
    bar(u, c, &if c.included() { format!("{} ticked", fmt(ticked)) } else { "Tick what to delete".to_string() }, "", if ready.is_empty() { "" } else { "Tick all" });
    if c.runs.is_empty() { note(u, if c.scanned { "No finished video has left its pictures behind." } else { "Looking through your project folders\u{2026}" }); }
    let mut projects: Vec<(PathBuf, Vec<&Run>)> = Vec::new();
    for r in ready { match projects.iter_mut().find(|p| p.0 == r.project_dir) { Some(p) => p.1.push(r), None => projects.push((r.project_dir.clone(), vec![r])) } }
    let size = |v: &Vec<&Run>| v.iter().map(|r| r.bytes).sum::<u64>();
    projects.sort_by(|a, b| size(&b.1).cmp(&size(&a.1)));
    for (dir, mut mine) in projects {
        mine.sort_by(|a, b| b.bytes.cmp(&a.bytes));
        let on = mine.iter().filter(|r| run_on(c, r)).count();
        let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        row.add_css_class("rowline");
        row.set_tooltip_text(Some(&dir.to_string_lossy()));
        let chk = tick_box(if on == 0 { 0 } else if on == mine.len() { 2 } else { 1 }, false);
        let (uu, id, keys) = (u.clone(), c.id.clone(), mine.iter().map(|r| r.key()).collect::<Vec<PathBuf>>());
        chk.connect_toggled(move |_| { let (id, keys) = (id.clone(), keys.clone()); later(&uu, move |u| tick_runs(u, &id, &keys)); });
        row.append(&chk);
        let open = !l.shut.contains(&dir);
        let b = gtk::Button::new(); b.add_css_class("row-btn"); b.set_hexpand(true);
        let h = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let pictures: u64 = mine.iter().map(|r| r.count).sum();
        h.append(&two_lines(&mine[0].project(), "row-name", "", &format!("{} pictures in {} folder{}  \u{00B7}  {}", engine::thousands(pictures), mine.len(), if mine.len() == 1 { "" } else { "s" }, engine::mid_path(&dir, 34)), "row-sub"));
        let s = label(&fmt(size(&mine)), "row-name"); s.set_valign(gtk::Align::Center);
        h.append(&s); h.append(&chevron(open));
        b.set_child(Some(&h));
        let (uu, d) = (u.clone(), dir.clone());
        b.connect_clicked(move |_| {
            { let mut l = uu.lists.look.borrow_mut(); if !l.shut.remove(&d) { l.shut.insert(d.clone()); } }
            later(&uu, fill_panel);
        });
        row.append(&b);
        u.panel.append(&row);
        if open { for r in mine { run_row(u, c, r); } }
    }
    for firm in [false, true] {
        let stay: Vec<&Run> = c.runs.iter().filter(|r| r.why.is_some() && r.firm == firm).collect();
        if stay.is_empty() { continue; }
        let h = label(if firm { "These stay" } else { "Held back. Tick only what you\u{2019}re done with" }, if firm { "group-head" } else { "group-warn" });
        h.set_margin_top(10); h.set_margin_bottom(3); cut(&h);
        u.panel.append(&h);
        for r in stay { run_row(u, c, r); }
    }
    if crate::frames::early() { note(u, "The search stopped early on a slow disk: there may be more."); }
}

fn run_row(u: &Rc<Ui>, c: &Cat, r: &Run) {
    let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    row.add_css_class("rowline");
    row.set_margin_start(28);
    row.set_tooltip_text(Some(&r.dir.to_string_lossy()));
    if !r.firm {
        let chk = tick_box(if run_on(c, r) { 2 } else { 0 }, false);
        let (uu, id, k) = (u.clone(), c.id.clone(), r.key());
        chk.connect_toggled(move |_| { let (id, k) = (id.clone(), k.clone()); later(&uu, move |u| tick_runs(u, &id, &[k])); });
        row.append(&chk);
    }
    let twins = c.runs.iter().filter(|q| q.dir == r.dir).count() > 1;
    let name = format!("{}{}{}", if r.why.is_some() { format!("{}/", r.project()) } else { String::new() }, r.inside(), if twins { format!("  ({}\u{2026})", r.stem) } else { String::new() });
    let sub = match &r.why {
        Some(w) => w.clone(),
        None => format!("{} pictures, {}  \u{00B7}  newer video: {}", engine::thousands(r.count), engine::ago(r.newest), r.video.as_ref().and_then(|v| v.file_name()).map(|n| n.to_string_lossy().to_string()).unwrap_or_default()),
    };
    let b = gtk::Button::new(); b.add_css_class("row-btn"); b.set_hexpand(true);   // look before you tick
    b.set_child(Some(&two_lines(&name, if r.firm { "file-dim" } else { "file-name" }, &fmt(r.bytes), &sub, "row-sub")));
    let d = r.dir.clone();
    b.connect_clicked(move |_| show_in_files(&d));
    row.append(&b);
    u.panel.append(&row);
}

fn tick_runs(u: &Rc<Ui>, id: &str, keys: &[PathBuf]) {
    {
        let mut st = u.st.borrow_mut();
        if let Some(item) = st.cats.iter_mut().find(|x| x.id == id) {
            let these: Vec<Run> = item.runs.iter().filter(|r| keys.contains(&r.key())).cloned().collect();
            if these.is_empty() { return; }
            let off = these.iter().all(|r| run_on(item, r));
            if item.checked && these[0].why.is_none() {   // everything was ticked: from here on, one by one
                item.checked = false;
                let ready: Vec<PathBuf> = item.runs.iter().filter(|r| r.why.is_none()).map(|r| r.key()).collect();
                item.picks.extend(ready);
            }
            for r in &these { if off { item.picks.remove(&r.key()); } else { item.picks.insert(r.key()); } }
            item.pick_bytes = None;
        }
        engine::settings::save(&st.cats);
    }
    changed(u, id, Did::Picked);
}

// ---- what's in the Trash, to look at only; what the last clean put there can go back, or be emptied by itself ----

fn undo_here(u: &Rc<Ui>, back: bool, shown: Vec<lastclean::Entry>) {
    let started = undo(u, back, shown, |u, say, _| { { let mut l = u.lists.look.borrow_mut(); l.said = Some(say); l.last = None; } if u.st.borrow().open.is_some() { fill_panel(u); } });
    if started { u.lists.look.borrow_mut().said = Some("Working\u{2026}".into()); fill_panel(u); }
}

pub fn trash(u: &Rc<Ui>, c: &Cat) {
    load(u, c);
    let l = u.lists.look.borrow();
    let none = Vec::new();
    let items = l.trash.as_ref().unwrap_or(&none);
    let b = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    if let Some(t) = &l.said { let t = label(t, "list-do"); t.set_margin_top(4); t.set_wrap(true); t.set_max_width_chars(46); u.panel.append(&t); }
    else if let Some((at, ours)) = l.last.as_ref().filter(|x| !x.1.is_empty()) {
        let t = label(&format!("From your last clean, {}  \u{00B7}  {}", trashlist::day(*at), fmt(ours.iter().map(|e| e.size).sum())), "list-do");
        t.set_margin_top(4); cut(&t);
        u.panel.append(&t);
        let line = gtk::Box::new(gtk::Orientation::Horizontal, 14);
        line.add_css_class("rowline");
        let back = link("Put it back"); back.set_margin_bottom(8);
        let only = link("Empty only this"); only.set_margin_bottom(8);
        let (uu, all) = (u.clone(), ours.clone());
        back.connect_clicked(move |_| { let all = all.clone(); later(&uu, move |u| undo_here(u, true, all)) });
        let (uu, ours) = (u.clone(), ours.clone());
        only.connect_clicked(move |_| { let (u2, all) = (uu.clone(), ours.clone()); ask_only_these(uu.win.upcast_ref::<gtk::Window>(), &ours, Rc::new(move || undo_here(&u2, false, all.clone()))); });
        line.append(&back); line.append(&only);
        u.panel.append(&line);
    }
    b.add_css_class("rowline"); b.set_margin_top(8);
    let h = label("What's in it", "list-do"); h.set_valign(gtk::Align::Center);
    b.append(&h);
    let s = label(if items.len() > 1 { "biggest first" } else { "" }, "row-sub"); s.set_hexpand(true); s.set_valign(gtk::Align::Center);
    b.append(&s);
    if !items.is_empty() {
        let o = link("Open to restore");
        o.set_margin_bottom(4);
        o.connect_clicked(|_| { let _ = gtk::gio::AppInfo::launch_default_for_uri("trash:///", None::<&gtk::gio::AppLaunchContext>); });
        b.append(&o);
    }
    u.panel.append(&b);
    if items.is_empty() {
        note(u, if !l.loaded { "looking inside\u{2026}" } else if l.trash.is_some() { "Your Trash is empty." } else { "Space Hunter isn't allowed to look inside." });
        return;
    }
    const FEW: usize = 12;
    let n = if l.trash_full { items.len().min(MAX) } else if items.len() <= FEW + 2 { items.len() } else { FEW };
    for i in items.iter().take(n) {
        let sub = [46usize, 42, 38, 34, 30, 26, 22, 18, 14].iter().map(|len| trashlist::sub(i, *len)).find(|t| wide(u, t) <= room(u)).unwrap_or_else(|| trashlist::sub(i, 14));
        let w = two_lines(&i.name, "file-name", &if i.size == 0 { "empty".to_string() } else { fmt(i.size) }, &sub, "row-sub");
        w.add_css_class("trash-row");
        let row = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        row.add_css_class("rowline");
        row.append(&w);
        u.panel.append(&row);
    }
    if items.len() > n {
        let rest = format!("{}, {}", engine::thousands((items.len() - n) as u64), fmt(items.iter().skip(n).map(|i| i.size).sum()));
        if l.trash_full { note(u, &format!("+ {} more", rest)); return; }
        let k = link(&format!("Show the other {}", rest));
        k.set_halign(gtk::Align::Start); k.set_margin_top(8);
        let uu = u.clone();
        k.connect_clicked(move |_| { uu.lists.look.borrow_mut().trash_full = true; later(&uu, fill_panel); });
        u.panel.append(&k);
    }
}
