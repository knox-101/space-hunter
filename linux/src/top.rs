// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// The disks in the main display: a line for each, with what's used, ticked, not ticked and free. It grows with the
// number of disks; the big number keeps its size.

use super::*;
use crate::disks::{self, Disks, Line};
use crate::theme::DISPLAY_INK;

const MUTED: u32 = 0xA8A49C;
const NAME: &str = "Schibsted Grotesk Semi-Bold 10.5";
const ROW: f64 = 24.0;

#[derive(Default)]
pub struct Shown { pub disks: RefCell<Disks>, lines: RefCell<Vec<Line>>, scanning: Cell<bool>, read: Cell<u64>, pub risk: RefCell<Option<String>> }

// The parts of the display that change with the number of disks.
pub struct Parts {
    pub freed_top: gtk::Label,    // several disks: at the top right
    pub freed_low: gtk::Label,    // one disk: under its bar
    pub legend_top: gtk::Box,
    pub legend_low: gtk::Box,
    pub held: gtk::Label,         // how much of it is in memory, not on a disk
    pub heading: gtk::Label,
    pub beside: gtk::Button,      // the line beside the number; a click opens the item it names
}

pub fn legend() -> gtk::Box {
    let b = gtk::Box::new(gtk::Orientation::Horizontal, 26);
    b.append(&legend_item(0, &label("Ticked", "legend"))); b.append(&legend_item(1, &label("Not ticked", "legend")));
    b
}

// Which disks there are, and their free space: read on another thread, because a sleeping disk can take seconds.
pub fn read_disks(u: &Rc<Ui>) {
    let gen = u.shown.read.get() + 1;
    u.shown.read.set(gen);
    let made_up = u.opts.disks;
    let (tx, rx) = mpsc::channel::<Disks>();
    std::thread::spawn(move || {
        let mut d = disks::read();
        if made_up > 1 { d.make_up(made_up); }
        let _ = tx.send(d);
    });
    let uu = u.clone();
    glib::timeout_add_local(Duration::from_millis(50), move || {
        if uu.shown.read.get() != gen { return glib::ControlFlow::Break; }
        match rx.try_recv() {
            Ok(d) => { *uu.shown.disks.borrow_mut() = d; refresh_top(&uu); glib::ControlFlow::Break }
            Err(mpsc::TryRecvError::Empty) => glib::ControlFlow::Continue,
            Err(_) => glib::ControlFlow::Break,
        }
    });
}

// the disk a folder is on, by the name the display gives it
pub fn name_of(u: &Ui, p: &std::path::Path) -> String {
    use std::os::unix::fs::MetadataExt;
    let d = u.shown.disks.borrow();
    let dev = std::fs::metadata(p).map(|m| m.dev()).unwrap_or(0);
    let name = match d.at(dev, p) { disks::At::Disk(i) => d.list.get(i).map(|x| x.name.clone()), _ => None };
    name.unwrap_or_else(|| "this disk".into())
}

pub fn refresh(u: &Ui, cats: &[Cat], scanning: bool, freed: u64) {
    let (lines, held) = disks::lines(&u.shown.disks.borrow(), cats, scanning);
    let many = lines.len() > 1;
    let p = &u.parts;
    p.heading.set_text(if many { "Space to free up, all disks" } else { "Space to free up" });
    let text = if freed > 0 { format!("You\u{2019}ve freed {} so far", fmt(freed)) } else { String::new() };
    p.freed_top.set_text(&text); p.freed_low.set_text(&text);
    p.freed_top.set_visible(many); p.legend_top.set_visible(many); p.legend_low.set_visible(!many);
    p.held.set_text(&if held > 0 && !many { format!("{} of it is in memory, not on the disk", fmt(held)) } else { String::new() });
    let h = if many { (lines.len() as f64 * ROW) as i32 } else { 44 };
    if u.bar.content_height() != h { u.bar.set_content_height(h); }
    *u.shown.lines.borrow_mut() = lines;
    u.shown.scanning.set(scanning);
    u.bar.queue_draw();
}

// The line beside the number: the biggest ticked item that isn't simply safe, by name.
pub fn risk_line(u: &Ui, cats: &[Cat]) -> Option<String> {
    let mut v: Vec<&Cat> = cats.iter().filter(|c| c.included() && !c.is_safe() && (c.clean_bytes() > 0 || c.checked && c.files > 0)).collect();
    v.sort_by(|a, b| b.clean_bytes().cmp(&a.clean_bytes()));
    *u.shown.risk.borrow_mut() = v.first().map(|c| c.id.clone());
    let c = v.first()?;
    let size = if c.clean_bytes() > 0 { format!(", {}", fmt(c.clean_bytes())) } else { String::new() };
    let more = if v.len() > 1 { format!(", and {} more to check", v.len() - 1) } else { String::new() };
    Some(format!("Includes {}{}{}{}", if c.kind == Kind::Trash { "your " } else { "" }, short_name(c), size, more))
}

fn width(l: &gtk::pango::Layout, text: &str) -> f64 { l.set_text(text); l.pixel_size().0 as f64 }

pub fn draw(u: &Ui, da: &gtk::DrawingArea, cr: &gtk::cairo::Context, w: f64) {
    let lines = u.shown.lines.borrow();
    let scanning = u.shown.scanning.get();
    let l = layout(da, NAME);
    let th = { l.set_text("Ag"); l.pixel_size().1 as f64 };
    let ink = |c: u32| rgba(cr, c, 1.0);
    let name = |x: &Line| if x.more > 0 { format!("{} more disk{}", x.more, if x.more == 1 { "" } else { "s" }) } else { x.name.clone() };
    let size = |x: &Line| if x.total > 0 { disks::round(x.total) } else { String::new() };
    if lines.len() == 1 {   // one disk: its words above a full-width bar
        let d = &lines[0];
        ink(MUTED); show_at(cr, &l, &format!("{}, {}", name(d), size(d)), 0.0, 0.0);
        let s = disks::says(d, scanning);
        let sw = width(&l, &s);
        ink(DISPLAY_INK); show_at(cr, &l, &s, w - sw, 0.0);
        one(cr, 0.0, 26.0, w, 16.0, d);
        return;
    }
    let names = lines.iter().map(|d| width(&l, &name(d))).fold(0.0, f64::max).min(w * 0.22);
    let sizes = lines.iter().map(|d| width(&l, &size(d))).fold(0.0, f64::max);
    let says: Vec<String> = lines.iter().map(|d| disks::says(d, scanning)).collect();
    let words = says.iter().map(|s| width(&l, s)).fold(0.0, f64::max);
    let x0 = names + 12.0 + sizes + 18.0;
    let bw = (w - x0 - words - 18.0).max(40.0);
    for (i, d) in lines.iter().enumerate() {
        let y = i as f64 * ROW;
        let ty = y + (ROW - th) / 2.0;
        l.set_ellipsize(gtk::pango::EllipsizeMode::End);
        l.set_width((names.ceil() * SC) as i32);
        ink(DISPLAY_INK); show_at(cr, &l, &name(d), 0.0, ty);
        l.set_width(-1);
        l.set_ellipsize(gtk::pango::EllipsizeMode::None);
        ink(MUTED); show_at(cr, &l, &size(d), names + 12.0, ty);
        if d.total > 0 { one(cr, x0, y + (ROW - 13.0) / 2.0, bw, 13.0, d); }
        let sw = width(&l, &says[i]);
        ink(if d.ticked + d.unticked > 0 || scanning { DISPLAY_INK } else { MUTED });
        show_at(cr, &l, &says[i], w - sw, ty);
    }
}

// used by everything else, ticked, not ticked, free; a small ticked part stays wide enough to see
fn one(cr: &gtk::cairo::Context, x: f64, y: f64, w: f64, h: f64, d: &Line) {
    let fill = |c: u32, x: f64, w: f64| { if w > 0.0 { rgba(cr, c, 1.0); cr.rectangle(x, y, w, h); let _ = cr.fill(); } };
    fill(TRACK, x, w);
    if d.total == 0 { return; }
    let used = d.total.saturating_sub(d.free);
    let px = |b: u64| w * b as f64 / d.total as f64;
    let (t, n) = (d.ticked.min(used), d.unticked.min(used - d.ticked.min(used)));
    let (tw, nw) = (if t > 0 { px(t).max(5.0) } else { 0.0 }, if n > 0 { px(n).max(5.0) } else { 0.0 });
    let rest = (px(used) - tw - nw).max(0.0);
    fill(USED, x, rest);
    fill(ORANGE, x + rest, tw);
    hatch(cr, x + rest + tw, y, nw, h);
    let screen = 0x121212;
    if tw > 0.0 && rest > 2.0 { fill(screen, x + rest - 2.0, 2.0); }
    if nw > 0.0 && rest + tw > 2.0 { fill(screen, x + rest + tw - 1.0, 2.0); }
}
