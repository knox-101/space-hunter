// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// What's in the Recycle Bin, under the names and places the files had. Only shown: restoring is done in Windows' own bin.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Security.Principal;
using System.Threading;
using System.Windows.Forms;

namespace SpaceHunter
{
    class BinItem { public string Name, From; public long Size; public DateTime Deleted; public bool Dir; }

    static class Bin
    {
        public static string TestDir;   // test hook: a made-up bin instead of the real ones

        // Your own bin on every disk.
        public static List<string> Dirs()
        {
            var l = new List<string>(); if (TestDir != null) { l.Add(TestDir); return l; }
            string sid; try { sid = WindowsIdentity.GetCurrent().User.Value; } catch { return l; }
            foreach (var d in DriveInfo.GetDrives())
            {
                try { if (d.DriveType != DriveType.Fixed && d.DriveType != DriveType.Removable || !d.IsReady) continue; } catch { continue; }
                string dir = d.Name + @"$Recycle.Bin\" + sid; if (Directory.Exists(dir)) l.Add(dir);
            }
            return l;
        }

        // False when one of them couldn't be read.
        public static bool Read(List<BinItem> into)
        {
            bool ok = true; foreach (var dir in Dirs()) ok &= ReadDir(dir, into);
            return ok;
        }

        // Each deleted item is two files: $R... (it) and $I... (its size, when it was deleted, and where it was)
        public static bool ReadDir(string dir, List<BinItem> into)
        {
            string[] infos; try { infos = Directory.GetFiles(dir, "$I*"); } catch { return false; }
            foreach (var info in infos)
            {
                try
                {
                    string data = Path.Combine(dir, "$R" + Path.GetFileName(info).Substring(2));
                    bool isDir = Directory.Exists(data); if (!isDir && !File.Exists(data)) continue;   // already gone
                    var b = File.ReadAllBytes(info); string was = Engine.BinName(info); if (was == null) continue;
                    DateTime when; try { when = DateTime.FromFileTime(BitConverter.ToInt64(b, 16)); } catch { when = DateTime.MinValue; }
                    into.Add(new BinItem { Name = Path.GetFileName(was.TrimEnd('\\')), From = Path.GetDirectoryName(was), Size = Math.Max(0, BitConverter.ToInt64(b, 8)), Deleted = when, Dir = isDir });
                }
                catch { }
            }
            return true;
        }
    }

    class BinList : Canvas
    {
        float Top { get { return ours != null && ours.Count > 0 ? 62 : 0; } }   // the last clean's own line
        List<Binned> ours; string told; RectangleF backBox, onlyBox;
        public event EventHandler Changed;   // something was put back, or emptied
        const float BarH = 32, RowH = 42, TailH = 30; const int First = 12;
        readonly Font fDo = Theme.CBold(11f), fName = Theme.CSans(9.75f), fSize = Theme.CSans(8.75f), fSub = Theme.CSans(8.25f), fUp = Theme.CSemi(9.5f);
        List<BinItem> items; bool all, whole = true; int token; RectangleF openBox, moreBox; string hot;
        public event EventHandler Resized;
        public BinList() { BackColor = Theme.Pane; }

        public void Open(bool fresh)
        {
            if (fresh) { items = null; all = false; Fit(); }
            int my = ++token;
            new Thread(() =>
            {
                var got = new List<BinItem>(); bool ok = false; try { ok = Bin.Read(got); } catch { }
                got = got.OrderByDescending(i => i.Size).ToList(); var mine = LastClean.Busy ? new List<Binned>() : LastClean.Still();
                try { BeginInvoke((Action)(() => { if (my != token) return; items = got; whole = ok; ours = mine; if (mine.Count > 0) told = null; Fit(); })); } catch { }
            }) { IsBackground = true }.Start();
        }
        int Shown { get { return items == null ? 0 : all ? Math.Min(items.Count, 300) : items.Count <= First + 2 ? items.Count : First; } }
        void Fit()
        {
            bool tail = items != null && items.Count > Shown;
            Height = Theme.D((int)(Math.Max(Top, told != null ? 30 : 0) + BarH + RowH * Shown + (tail ? TailH : 0) + (Shown == 0 ? TailH : 0) + 6)); Invalidate(); if (Resized != null) Resized(this, EventArgs.Empty);
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            string h = openBox.Contains(X(e), Y(e)) ? "open" : backBox.Contains(X(e), Y(e)) ? "back" : onlyBox.Contains(X(e), Y(e)) ? "only" : moreBox.Contains(X(e), Y(e)) ? "more" : null;
            if (h != hot) { hot = h; Cursor = h != null ? Cursors.Hand : Cursors.Default; Invalidate(); }
        }
        protected override void OnMouseLeave(EventArgs e) { hot = null; Invalidate(); }
        protected override void OnMouseClick(MouseEventArgs e)
        {
            if (openBox.Contains(X(e), Y(e))) { try { Process.Start("explorer.exe", "shell:RecycleBinFolder"); } catch { } }
            else if (moreBox.Contains(X(e), Y(e))) { all = true; Fit(); }
            else if (backBox.Contains(X(e), Y(e))) { var shown = ours; Do(() => LastClean.PutBack(shown).Say()); }
            else if (onlyBox.Contains(X(e), Y(e))) { var shown = ours; if (Ask.OnlyThese(FindForm(), shown)) Do(() => Engine.Fmt(LastClean.EmptyThese(shown)) + " freed. The rest of your bin is as it was"); }
        }

        void Do(Func<string> what)
        {
            if (LastClean.Cleaning) { told = "Wait until the cleaning is done"; Fit(); return; }
            if (LastClean.Busy) return; LastClean.Busy = true; ours = null; told = "Working\u2026"; Fit();
            new Thread(() =>
            {
                string say; try { say = what(); } catch { say = "That didn't work. Use \u201cOpen to restore\u201d below"; }
                LastClean.Busy = false;
                try { BeginInvoke((Action)(() => { told = say; if (Changed != null) Changed(this, EventArgs.Empty); Open(false); })); } catch { }
            }) { IsBackground = true }.Start();
        }

        void Link(Graphics g, string t, RectangleF r, bool on)
        {
            using (var b = new SolidBrush(on ? Theme.OrangeDeep : Theme.Ink)) g.DrawString(t, fUp, b, r.X, r.Y);
            using (var pen = new Pen(on ? Theme.OrangeDeep : Theme.Ink)) g.DrawLine(pen, r.X + 3, r.Bottom, r.Right - 3, r.Bottom);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = Begin(e); g.Clear(Theme.Pane); float w = LW; openBox = moreBox = backBox = onlyBox = RectangleF.Empty;
            float up = Math.Max(Top, told != null ? 30 : 0);
            if (Top > 0)
            {
                using (var b = new SolidBrush(Theme.Ink)) g.DrawString("From your last clean, " + LastClean.At.ToString("d MMM") + "  \u00b7  " + Engine.Fmt(ours.Sum(o => o.Size)), fDo, b, 0, 5);
                var a = g.MeasureString("Put it back", fUp); backBox = new RectangleF(0, 29, a.Width, a.Height + 1); Link(g, "Put it back", backBox, hot == "back");
                var c = g.MeasureString("Empty only this", fUp); onlyBox = new RectangleF(a.Width + 14, 29, c.Width, c.Height + 1); Link(g, "Empty only this", onlyBox, hot == "only");
            }
            else if (told != null) using (var b = new SolidBrush(Theme.Ink)) g.DrawString(told, fUp, b, new RectangleF(0, 6, w, 22));
            g.TranslateTransform(0, up);
            string head = "What's in it"; var hs = g.MeasureString(head, fDo);
            using (var b = new SolidBrush(Theme.Ink)) g.DrawString(head, fDo, b, 0, 5);
            if (Shown > 1) using (var b = new SolidBrush(Theme.Soft)) g.DrawString("biggest first", fSize, b, hs.Width + 6, 8);
            string open = "Open to restore"; var os = g.MeasureString(open, fUp);
            if (Shown > 0) { openBox = new RectangleF(w - os.Width - 2, 6, os.Width, os.Height + 1); Link(g, open, openBox, hot == "open"); openBox.Offset(0, up); }
            using (var pen = new Pen(Theme.Line)) g.DrawLine(pen, 0, BarH - 1, w, BarH - 1);
            if (Shown == 0)
            {
                using (var b = new SolidBrush(Theme.Soft)) g.DrawString(items == null ? "looking inside\u2026" : whole ? "Your Recycle Bin is empty." : "Windows won't let Space Hunter look inside.", fName, b, 0, BarH + 7);
                return;
            }
            float y = BarH;
            using (var cut = new StringFormat { Trimming = StringTrimming.EllipsisCharacter, FormatFlags = StringFormatFlags.NoWrap })
                for (int i = 0; i < Shown; i++, y += RowH)
                {
                    var r = items[i]; string size = r.Size == 0 ? "empty" : Engine.Fmt(r.Size); var sm = g.MeasureString(size, fSize);
                    using (var b = new SolidBrush(Theme.Ink)) g.DrawString(r.Name, fName, b, new RectangleF(0, y + 5, w - sm.Width - 12, 20), cut);
                    string when = r.Deleted == DateTime.MinValue ? null : "deleted " + FolderSummary.Ago(r.Deleted);
                    string sub = null;
                    for (int len = 46; len >= 14; len -= 4)   // a long place gives way, never the date
                    {
                        sub = string.Join("  \u00b7  ", new[] { r.Dir ? "Folder" : null, string.IsNullOrEmpty(r.From) ? null : "from " + Theme.MidPath(r.From, len), when }.Where(q => q != null));
                        if (g.MeasureString(sub, fSub).Width <= w - 6) break;
                    }
                    if (sub.Length > 0) sub = char.ToUpperInvariant(sub[0]) + sub.Substring(1);
                    using (var b = new SolidBrush(Theme.Soft)) { g.DrawString(sub, fSub, b, new RectangleF(0, y + 22, w, 16), cut); g.DrawString(size, fSize, b, w - sm.Width - 4, y + 6); }
                    using (var pen = new Pen(Theme.Line)) g.DrawLine(pen, 3, y + RowH - 1, w, y + RowH - 1);
                }
            int left = items.Count - Shown; if (left <= 0) return;
            string rest = Engine.Fmt(items.Skip(Shown).Sum(q => q.Size));
            if (all) using (var b = new SolidBrush(Theme.Soft)) g.DrawString("+ " + left.ToString("N0") + " more, " + rest, fSize, b, 0, y + 7);
            else { string t = "Show the other " + left.ToString("N0") + ", " + rest; var ts = g.MeasureString(t, fUp); moreBox = new RectangleF(0, y + 6, ts.Width, ts.Height + 1); Link(g, t, moreBox, hot == "more"); moreBox.Offset(0, up); }
        }
    }
}
