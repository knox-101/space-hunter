// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// Space Hunter (Windows) - the main window: the display, the three section tiles, the list,
// the item panel that slides in from the right, and the keys.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Linq;
using System.Threading;
using System.Windows.Forms;

namespace SpaceHunter
{
    // The dark display: the number you get back, the disk as one bar with a clear legend, and the history.
    // One line of the top panel: a disk, or the ones past the third together
    class DiskLine { public int At; public string Letter; public long Free, Total, Ticked, Unticked, Bin; public int More; }

    class DisplayPanel : Canvas
    {
        public long Selected, ReviewUnticked, HeldBack, Free, FreedAll;
        public List<DiskLine> Lines = new List<DiskLine>();
        const float RowH = 22;
        float BarY { get { return Slim ? 98 : Compact ? 112 : 142; } }
        public bool Scanning, Compact, Slim, OnlySafe = true;
        public int ScanDone, ScanTotal;   // items measured so far, while scanning
        public Category Risk; public int MoreRisks;   // the biggest ticked item that isn't simply safe, and how many others
        public event Action<Category> RiskClicked;
        public RectangleF RiskAt, MoreAt; bool overRisk, overMore;
        public event EventHandler MoreClicked;   // "+ 11.9 GB more you can check yourself"
        public string RiskText
        {
            get
            {
                if (Risk == null) return "Some ticked items need a look first";
                string size = Risk.CleanBytes > 0 ? ", " + Engine.Fmt(Risk.CleanBytes) : "";
                return "Includes " + (Risk.Kind == Kind.RecycleBin ? "your " : "") + Risk.Name + size + (MoreRisks > 0 ? ", and " + MoreRisks + " more to check" : "");
            }
        }
        protected override void OnMouseMove(MouseEventArgs e)
        {
            bool on = RiskAt.Contains(X(e), Y(e)); bool on2 = MoreAt.Contains(X(e), Y(e)); if (on != overRisk || on2 != overMore) { overRisk = on; overMore = on2; Cursor = on || on2 ? Cursors.Hand : Cursors.Default; Invalidate(); }
            base.OnMouseMove(e);
        }
        protected override void OnMouseLeave(EventArgs e) { if (overRisk || overMore) { overRisk = overMore = false; Cursor = Cursors.Default; Invalidate(); } base.OnMouseLeave(e); }
        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left && Risk != null && RiskAt.Contains(X(e), Y(e)) && RiskClicked != null) RiskClicked(Risk);
            else if (e.Button == MouseButtons.Left && MoreAt.Contains(X(e), Y(e)) && MoreClicked != null) MoreClicked(this, EventArgs.Empty);
            base.OnMouseDown(e);
        }
        Font fLabel = Theme.CSemi(11f), fBig = Theme.CDisplay(50f), fUnit = Theme.CDisplay(20f), fRow = Theme.CSemi(10.5f),
             fLegend = Theme.CSemi(10.5f);

        public float DesignHeight { get { float h = Slim ? 146 : Compact ? 172 : 206; return Lines.Count > 1 ? Math.Max(h, BarY + RowH * Lines.Count + 6) : h; } }   // each disk past two adds a line, so the number never shrinks

        // while the items are measured: one turning ring beside the number, moved by the clock (~60 fps)
        readonly System.Windows.Forms.Timer spinTick = new System.Windows.Forms.Timer { Interval = 16 };
        readonly System.Diagnostics.Stopwatch spin = System.Diagnostics.Stopwatch.StartNew();
        public DisplayPanel() { spinTick.Tick += (s, e) => { if (Scanning) Invalidate(); else spinTick.Stop(); }; }
        public void SetScanning(bool on) { if (on == Scanning) return; Scanning = on; if (on) { spin.Restart(); spinTick.Start(); } Invalidate(); }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = Begin(e); float W = LW, H = LH;
            g.Clear(Theme.Chassis);
            using (var p = Theme.Round(new RectangleF(0.5f, 0.5f, W - 1, H - 1), 7)) using (var b = new SolidBrush(Theme.Screen)) g.FillPath(b, p);
            using (var pen = new Pen(Color.Black, 2)) g.DrawLine(pen, 7, 2, W - 7, 2);   // inset lip
            if (Theme.IsDark)   // in dark, a 1 px bezel keeps the display apart from the chassis
                using (var p = Theme.Round(new RectangleF(0.5f, 0.5f, W - 1, H - 1), 7)) using (var pen = new Pen(Color.FromArgb(0x4A, 0x46, 0x40))) g.DrawPath(pen, p);
            float pad = 22, right = W - pad;
            // the right column is right-aligned into boxes that end on `right`, so every line ends on the same edge
            // (typographic: no GDI+ side padding, which differs by font size and made the ends ragged)
            var far = new StringFormat(StringFormat.GenericTypographic) { Alignment = StringAlignment.Far }; far.FormatFlags |= StringFormatFlags.NoWrap;
            using (var b = new SolidBrush(Color.FromArgb(0xB4, 0xB1, 0xAA)))
            {
                g.DrawString(Lines.Count > 1 ? "Space to free up, all disks" : "Space to free up", fLabel, b, pad, Slim ? 8 : 13, StringFormat.GenericTypographic);   // starts on the bar's edge
            }
            RiskAt = MoreAt = RectangleF.Empty;
            float up = Slim ? 9 : 0; string num, unit; Theme.SizeParts(Selected, out num, out unit);
            using (var b = new SolidBrush(Theme.Orange))
            {
                var ns = g.MeasureString(num, fBig);
                g.DrawString(num, fBig, b, pad - 12.5f, 30 - up);   // the digits start on the label's and the bar's edge
                g.DrawString(unit, fUnit, b, pad - 12.5f + ns.Width - 8, 30 - up + ns.Height - g.MeasureString(unit, fUnit).Height - 13);
                // beside the number: what kind of space it is, and what else is there if you look
                if (Scanning)
                {
                    // the same two lines as the "all safe to clean" text that replaces it, starting on the same edge:
                    // what's happening, then a text-sized ring with how far it has got (nothing moves when it ends)
                    float tx = pad - 12.5f + ns.Width - 8 + g.MeasureString(unit, fUnit).Width + 14, rr = 6f;
                    using (var ib = new SolidBrush(Theme.DisplayInk)) g.DrawString("measuring every item", fLegend, ib, tx, 44 - up);
                    var lh = g.MeasureString("Ag", fLegend).Height;
                    float gx = tx + g.MeasureString("Ag", fLegend).Width - g.MeasureString("Ag", fLegend, PointF.Empty, StringFormat.GenericTypographic).Width;   // where GDI+ puts the first letter
                    float cx = gx + rr, cy = 64 - up + lh / 2 + 0.5f;
                    var old = g.SmoothingMode; g.SmoothingMode = SmoothingMode.AntiAlias;
                    using (var pen = new Pen(Theme.DisplayTrack, 2f)) g.DrawEllipse(pen, cx - rr, cy - rr, 2 * rr, 2 * rr);
                    using (var pen = new Pen(Theme.Orange, 2f) { StartCap = LineCap.Round, EndCap = LineCap.Round })
                        g.DrawArc(pen, cx - rr, cy - rr, 2 * rr, 2 * rr, (float)(spin.Elapsed.TotalSeconds * 300 % 360), 110);
                    g.SmoothingMode = old;
                    if (ScanTotal > 0)
                        using (var mb = new SolidBrush(Theme.DisplayMuted)) g.DrawString(ScanDone + " of " + ScanTotal + " items", fLegend, mb, cx + rr + 5, 64 - up);
                }
                bool many0 = Lines.Count > 1;
                if (!Scanning && Selected > 0)
                {
                    float tx = pad - 12.5f + ns.Width - 8 + g.MeasureString(unit, fUnit).Width + 14;
                    using (var ib = new SolidBrush(Theme.DisplayInk))
                    {
                        if (OnlySafe) g.DrawString(FreedAll == 0 ? "all safe to clean  ·  press Clean to start" : "all safe to clean", fLegend, ib, tx, 44 - up);
                        else
                        {
                            // named, and a click opens it (its line stops short of the disk's name on the right)
                            using (var cut = new StringFormat { Trimming = StringTrimming.EllipsisCharacter, FormatFlags = StringFormatFlags.NoWrap })
                            {
                                float room = right - 140 - tx, tw = Math.Min(room, g.MeasureString(RiskText, fLegend).Width + 1);
                                g.DrawString(RiskText, fLegend, ib, new RectangleF(tx, 44 - up, tw, 22), cut);
                                if (Risk != null) { RiskAt = new RectangleF(tx, 42 - up, tw, 21); using (var pen = new Pen(overRisk ? Theme.DisplayInk : Theme.DisplayMuted, 1f)) g.DrawLine(pen, tx + 3, 62 - up, tx + 3 + Math.Min(tw - 7, g.MeasureString(RiskText, fLegend, PointF.Empty, StringFormat.GenericTypographic).Width), 62 - up); }
                            }
                        }
                    }
                    if (ReviewUnticked > 0)
                    {
                        string go = "+ " + Engine.Fmt(ReviewUnticked) + " more you can check yourself"; float gw = g.MeasureString(go, fLegend).Width; MoreAt = new RectangleF(tx, 65 - up, gw, 21);
                        using (var pen = new Pen(overMore ? Theme.DisplayInk : Theme.DisplayMuted, 1f)) g.DrawLine(pen, tx + 3, 84 - up, tx + gw - 5, 84 - up);
                        using (var mb = new SolidBrush(Theme.DisplayMuted)) g.DrawString(go + (HeldBack > 0 && !many0 && LW > 1000 ? "  ·  " + Engine.Fmt(HeldBack) + " held back" : ""), fLegend, mb, tx, 66 - up);
                    }
                }
            }
            float bh = Slim ? 12 : 16, by = BarY; bool many = Lines.Count > 1;
            var freed = FreedAll > 0 ? "You\u2019ve freed " + Engine.Fmt(FreedAll) + " so far" : "";
            using (var mb = new SolidBrush(Theme.DisplayMuted))
            using (var ib = new SolidBrush(Theme.DisplayInk))
            {
                if (many)
                {
                    // a line for each disk: its name and size, its bar, what's free now and after cleaning
                    g.DrawString(freed, fRow, mb, new RectangleF(pad, Slim ? 9 : 14, right - pad, 22), far);
                    float lw = LegendWidth(g); Legend(g, Legend(g, right - lw, 64 - up, false, "Ticked"), 64 - up, true, "Not ticked");
                    float textW = 0; foreach (var d in Lines) textW = Math.Max(textW, g.MeasureString(Says(d), fRow, PointF.Empty, StringFormat.GenericTypographic).Width);
                    for (int i = 0; i < Lines.Count; i++)
                    {
                        var d = Lines[i]; float y = by + i * RowH, ty = y - 2.5f;
                        bool found = d.Ticked + d.Unticked > 0;
                        if (d.More > 0) g.DrawString(d.More + " more disks", fRow, mb, pad, ty, StringFormat.GenericTypographic);
                        else
                        {
                            g.DrawString(d.Letter == null ? "Network" : "Disk " + d.Letter, fRow, ib, pad, ty, StringFormat.GenericTypographic);
                            if (d.Total > 0) { g.DrawString(Engine.Fmt(d.Total), fRow, mb, pad + 58, ty, StringFormat.GenericTypographic); Bar(g, new RectangleF(pad + 128, y, right - pad - 128 - textW - 18, 13), d); }
                        }
                        g.DrawString(Says(d), fRow, found ? ib : mb, new RectangleF(pad, ty, right - pad, 20), far);
                    }
                    return;
                }
                var one = Lines.FirstOrDefault(); if (one == null) return;
                g.DrawString("Disk " + one.Letter.TrimEnd(':') + ", " + Engine.Fmt(one.Total), fLegend, mb, new RectangleF(pad, 44 - up, right - pad, 22), far);
                g.DrawString(Says(one), fLegend, ib, new RectangleF(pad, 64 - up, right - pad, 22), far);
                Bar(g, new RectangleF(pad, by, right - pad, bh), one);
                float ly = by + bh + (Slim ? 9 : 12);
                Legend(g, Legend(g, pad, ly, false, "Ticked"), ly, true, "Not ticked");
                g.DrawString(freed, fRow, mb, new RectangleF(pad, ly + 1, right - pad, 22), far);
            }
        }

        // From 100 GB up (as rounded), no decimals: "about 620 GB"
        static string Round(long b) { return b >= 107320495309L && b < 1073688136909L ? (b / 1073741824.0).ToString("0", System.Globalization.CultureInfo.InvariantCulture) + " GB" : Engine.Fmt(b); }

        // "about": files in use are skipped, and what goes to the Recycle Bin frees nothing yet
        string Says(DiskLine d)
        {
            if (d.More > 0 || d.Total <= 0) return d.Ticked > 0 ? Engine.Fmt(d.Ticked) + " ticked" : d.Unticked > 0 ? Engine.Fmt(d.Unticked) + " not ticked" : Scanning ? "" : "nothing found";
            string free = Round(d.Free) + " free";
            if (Scanning) return free;
            if (d.Ticked <= 0) return d.Unticked > 0 ? free : free + ", nothing found";
            long now = d.Ticked - d.Bin; string bin = d.Bin < 1 << 20 ? "" : "+ " + Engine.Fmt(d.Bin) + " when you empty the bin";
            if (bin.Length > 0) return now < 1 << 20 ? free + "  ·  " + bin : free + "  \u2192  about " + Round(d.Free + now) + ", " + bin;
            string after = Round(d.Free + d.Ticked);
            return after == Round(d.Free) ? free + ", " + Engine.Fmt(d.Ticked) + " ticked" : free + "  \u2192  about " + after + " after cleaning";
        }

        // used | ticked (orange) | not ticked (hatched) | free. However little is ticked, it can be seen.
        void Bar(Graphics g, RectangleF r, DiskLine d)
        {
            using (var b = new SolidBrush(Theme.DisplayTrack)) g.FillRectangle(b, r);
            if (d.Total <= 0) return;
            double used = (double)(d.Total - d.Free) / d.Total, sel = Math.Min(used, (double)d.Ticked / d.Total), rev = Math.Min(used - sel, (double)d.Unticked / d.Total);
            float w0 = (float)(r.Width * (used - sel - rev)), w1 = (float)(r.Width * sel), w2 = (float)(r.Width * rev);
            if (d.Ticked > 0 && w1 < 5) { w1 = 5; w0 = Math.Max(0, w0 - 5); }
            if (d.Unticked > 0 && w2 < 5) { w2 = 5; w0 = Math.Max(0, w0 - 5); }
            using (var b = new SolidBrush(Theme.DisplayUsed)) g.FillRectangle(b, r.X, r.Y, w0, r.Height);
            using (var b = new SolidBrush(Theme.Orange)) g.FillRectangle(b, r.X + w0, r.Y, w1, r.Height);
            if (w2 > 0) Theme.Hatch(g, new RectangleF(r.X + w0 + w1, r.Y, w2, r.Height), Theme.Orange, Theme.DisplayTrack);
            using (var pen = new Pen(Theme.Screen, 2)) { if (w1 > 0) g.DrawLine(pen, r.X + w0, r.Y, r.X + w0, r.Bottom); if (w2 > 0) g.DrawLine(pen, r.X + w0 + w1, r.Y, r.X + w0 + w1, r.Bottom); }
        }

        float LegendWidth(Graphics g) { return 2 * 19 + g.MeasureString("Ticked", fLegend).Width + 24 + g.MeasureString("Not ticked", fLegend).Width - 3; }
        float Legend(Graphics g, float x, float y, bool hatch, string text)
        {
            var box = new RectangleF(x, y + 1.8f, 13, 13);   // centred on the words' x-height
            if (hatch) Theme.Hatch(g, box, Theme.Orange, Theme.Screen);
            else using (var b = new SolidBrush(Theme.Orange)) g.FillRectangle(b, box);
            using (var b = new SolidBrush(Theme.DisplayInk)) g.DrawString(text, fLegend, b, x + 19, y);
            return x + 19 + g.MeasureString(text, fLegend).Width + 24;
        }
    }

    // Three tiles, one per section, so every section is visible at once. Click one to list its items.
    class TierBar : Canvas
    {
        public Level Current = Level.Safe;
        public List<Category> Cats = new List<Category>();
        public event EventHandler Changed;
        public event Action<Level, bool> TickAll;   // the small box beside "11 of 11 ticked"
        readonly RectangleF[] boxes = new RectangleF[3];
        int hover = -1, boxHover = -1;
        Font fName = Theme.CBold(11.5f), fName2 = Theme.CSans(9.75f), fDesc = Theme.CSans(9f), fSize = Theme.CSemi(13f), fSub = Theme.CSans(8.75f), fSubB = Theme.CSemi(9.75f);
        static readonly Level[] Order = { Level.Safe, Level.Review, Level.Caution };
        const float Pad = 12, Gap = 6;   // text inset inside a tab; space between tabs
        static System.Drawing.Drawing2D.GraphicsPath TopRound(RectangleF r, float rad)
        {
            var p = new System.Drawing.Drawing2D.GraphicsPath(); float d = rad * 2;
            p.AddArc(r.X, r.Y, d, d, 180, 90); p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
            p.AddLine(r.Right, r.Bottom, r.X, r.Bottom); p.CloseFigure(); return p;
        }

        readonly System.Windows.Forms.Timer slide = new System.Windows.Forms.Timer { Interval = 15 };
        readonly System.Diagnostics.Stopwatch slideClock = new System.Diagnostics.Stopwatch();
        float markFrom = -1, markTo;   // the marker's x, in tile units (0, 1, 2)
        Font fBig = Theme.CDisplay(24f);

        public TierBar()
        {
            Cursor = Cursors.Hand; TabStop = false;
            slide.Tick += (s, e) => { Invalidate(); if (slideClock.ElapsedMilliseconds > 320) { slide.Stop(); markFrom = markTo; } };
        }

        RectangleF Tile(int i) { float w = (LW - 2 * 18 - 2 * Gap) / 3f; return new RectangleF(18 + i * (w + Gap), 4, w, LH - 4); }
        float MarkAt()
        {
            if (markFrom < 0) markFrom = markTo = Array.IndexOf(Order, Current);
            double t = Math.Min(1, slideClock.ElapsedMilliseconds / 320.0); t = 1 - Math.Pow(1 - t, 3);
            return slide.Enabled ? (float)(markFrom + (markTo - markFrom) * t) : markTo;
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            var pt = new PointF(X(e), Y(e)); int h = -1;
            for (int i = 0; i < 3; i++) if (Tile(i).Contains(pt)) h = i;
            int bh = -1; for (int i = 0; i < 3; i++) if (!boxes[i].IsEmpty && RectangleF.Inflate(boxes[i], 5, 5).Contains(pt)) bh = i;
            if (h != hover || bh != boxHover) { hover = h; boxHover = bh; Invalidate(); }
        }
        protected override void OnMouseLeave(EventArgs e) { hover = -1; boxHover = -1; Invalidate(); }
        protected override void OnMouseDown(MouseEventArgs e)
        {
            var pt = new PointF(X(e), Y(e));
            for (int i = 0; i < 3; i++)
                if (!boxes[i].IsEmpty && RectangleF.Inflate(boxes[i], 5, 5).Contains(pt))
                {
                    var its = CategoryList.ForAll(Cats.Where(c => c.Level == Order[i] && c.Refused == null && (c.Blocked || c.Bytes > 0 || c.Files > 0)), true);
                    if (its.Count > 0 && TickAll != null) TickAll(Order[i], !its.All(c => c.Checked));
                    return;
                }
            for (int i = 0; i < 3; i++)
                if (Tile(i).Contains(pt) && Current != Order[i])
                {
                    markFrom = MarkAt(); markTo = i; slideClock.Restart(); slide.Start();   // the marker slides over
                    Current = Order[i]; Invalidate(); if (Changed != null) Changed(this, EventArgs.Empty);
                }
        }

        // "14 of 17 MB" when both share a unit, else "900 MB of 2.1 GB"
        static string Of(long a, long b)
        {
            string x = Engine.Fmt(a), y = Engine.Fmt(b);
            string ux = x.Substring(x.LastIndexOf(' ') + 1), uy = y.Substring(y.LastIndexOf(' ') + 1);
            return (ux == uy ? x.Substring(0, x.LastIndexOf(' ')) : x) + " of " + y;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = Begin(e); g.Clear(Theme.Chassis);
            if (markTo != Array.IndexOf(Order, Current) && !slide.Enabled) markFrom = markTo = Array.IndexOf(Order, Current);   // set from outside
            float railY = LH - 3;
            using (var b = new SolidBrush(Theme.Line)) g.FillRectangle(b, 18, railY, LW - 36, 2);
            for (int i = 0; i < 3; i++)
            {
                var lvl = Order[i]; var r = Tile(i); bool on = lvl == Current, hot = hover == i && !on;
                var items = Cats.Where(c => c.Level == lvl).ToList();
                long total = items.Sum(c => c.Plus ? c.CleanBytes : c.Bytes), ticked = items.Where(c => c.Included).Sum(c => c.CleanBytes);
                int nTicked = items.Count(c => c.Included && (c.Blocked || c.Bytes > 0 || c.Files > 0));
                int nItems = items.Count(c => c.Blocked || c.Bytes > 0 || c.Files > 0);
                // the open section is a filled tab standing on the rail; a hovered one gets a faint fill
                if (on || hot)
                    using (var path = TopRound(new RectangleF(r.X, r.Y, r.Width, railY - r.Y), 6))
                    using (var b = new SolidBrush(on ? Theme.Selected : Theme.Hover)) g.FillPath(b, path);
                float x = r.X + Pad + 4;
                // risk in greyscale too: the same small gutter mark as the rows (none for Quick clean)
                var hf = on ? fSubB : fName2; Color hc = on || hot ? Theme.Ink : Theme.Muted;
                string nameDot = Theme.TierName(lvl);
                using (var b = new SolidBrush(hc)) g.DrawString(nameDot, hf, b, x, r.Y + 10);
                // placed by the semibold width always, so the box doesn't shift when the section opens
                float bx2 = x + g.MeasureString(nameDot, fSubB).Width + 10;
                boxes[i] = RectangleF.Empty;
                if (nItems > 0)   // the box: filled with a tick (all), a dash (some), or empty (none)
                {
                    float th2 = g.MeasureString("Ag", fSubB).Height;
                    var bxr = new RectangleF(bx2, r.Y + 10 + th2 / 2 - 7.5f, 14, 14); boxes[i] = bxr;
                    bool all = nTicked == nItems;
                    // rounded like the rows' boxes
                    if (nTicked == 0) using (var path = Theme.Round(bxr, 2)) using (var pen = new Pen(on || hot ? Theme.Ink : Theme.Soft, 1.4f)) g.DrawPath(pen, path);
                    else
                    {
                        using (var path = Theme.Round(bxr, 2)) using (var b = new SolidBrush(Theme.Orange)) g.FillPath(b, path);
                        if (all) using (var pen = new Pen(Theme.OnOrange, 1.7f)) g.DrawLines(pen, new[] { new PointF(bxr.X + 3f, bxr.Y + 7.2f), new PointF(bxr.X + 6f, bxr.Y + 10.2f), new PointF(bxr.X + 11.2f, bxr.Y + 3.8f) });
                        else using (var b = new SolidBrush(Theme.OnOrange)) g.FillRectangle(b, bxr.X + 3.5f, bxr.Y + 6.1f, 7, 2f);
                    }
                    bx2 = bxr.Right + 6;
                }
                string count = nItems == 0 ? "nothing to clean" : nTicked == 0 ? "none ticked" : ticked < (1L << 20) ? nTicked + " of " + nItems + " items ticked" : nTicked == nItems && ticked >= total ? "all " + Engine.Fmt(total) + " ticked" : (ticked > total ? Engine.Fmt(ticked) : Of(ticked, total)) + " ticked";   // more than the tab's size when held-back files are ticked
                using (var b = new SolidBrush(hc))
                using (var sf = new StringFormat { Trimming = StringTrimming.EllipsisCharacter, FormatFlags = StringFormatFlags.NoWrap })
                    g.DrawString(count, hf, b, new RectangleF(bx2, r.Y + 10, Math.Max(10, r.Right - bx2 - 10), 22), sf);
                if (nItems > 0)   // the box and its words are one target
                {
                    float cw = Math.Min(g.MeasureString(count, hf).Width, r.Right - bx2 - 10);
                    boxes[i] = new RectangleF(boxes[i].X, boxes[i].Y, bx2 + cw - boxes[i].X, boxes[i].Height);
                    if (boxHover == i) using (var pen = new Pen(hc)) g.DrawLine(pen, bx2 + 2, r.Y + 30, bx2 + cw - 2, r.Y + 30);
                }
                // the big size, and what's in it beside the number
                string size = Engine.Fmt(total); var ns = g.MeasureString(size, fBig);
                float ny = r.Y + 32;
                using (var b = new SolidBrush(on || hot ? Theme.Ink : Theme.Muted)) g.DrawString(size, fBig, b, r.X + Pad, ny);
                float dx = r.X + Pad + ns.Width + 6, dw = r.Right - dx - 12;
                if (dw > 60)
                    using (var b = new SolidBrush(on ? Theme.Muted : Theme.Soft))
                    using (var sf = new StringFormat { Trimming = StringTrimming.EllipsisWord })
                    {
                        string d = Theme.TierDesc(lvl);
                        dw = Theme.Balanced(g, d, fDesc, dw);   // two even lines, never one word alone on the second
                        var dm = g.MeasureString(d, fDesc, (int)dw);
                        float dh = Math.Min(dm.Height, 36);
                        g.DrawString(d, fDesc, b, new RectangleF(dx, ny + ns.Height / 2 - dh / 2 + 1, dw, dh + 2), sf);
                    }
            }
            // the orange marker under the open section, sliding when you switch
            float tw = Tile(0).Width, mx = 18 + MarkAt() * (tw + Gap);
            using (var b = new SolidBrush(Theme.Orange)) g.FillRectangle(b, mx, railY - 2, tw, 5);
        }
    }

    // The items of one section. One strong checkbox per row, a "what happens" line, the size, and a chevron:
    // the whole row opens the item's panel; only the box ticks it.
    // Light / Dark / System: three small segments at the top right. The lit one is dark (a pressed key).
    // Top right: the guide key, then Light / Dark / System as three icon keys. Hovering one names it beside them.
    class ThemeSwitch : Canvas
    {
        static readonly string[] Names = { "Light", "Dark", "System default" };
        static readonly Theme.Mode[] Modes = { Theme.Mode.Light, Theme.Mode.Dark, Theme.Mode.System };
        public event EventHandler GuideClicked;
        readonly Font fTip = Theme.CSans(8.75f), fQ = Theme.CBold(10f);
        int hover = -1;   // 0..2 theme, 3 guide
        const float C = 26, Gap = 10, H = 26;
        public static int DesignWidth { get { return (int)(C * 4 + Gap + 220); } }
        public static int ShortWidth { get { return (int)(C * 4 + Gap + 1); } }   // without room for the label: it shows as a tooltip
        readonly ToolTip tip = new ToolTip { InitialDelay = 300 };
        float X0 { get { return LW - C * 3; } }               // the theme group
        RectangleF GuideR { get { return new RectangleF(X0 - Gap - C, 1, C, H - 2); } }
        RectangleF Cell(int i) { return new RectangleF(X0 + i * C, 1, C, H - 2); }
        public RectangleF Bounds_ { get { var g = GuideR; return new RectangleF(g.X, 0, LW - g.X, H); } }   // for the guide's last step
        int Hit(float x, float y) { for (int i = 0; i < 3; i++) if (Cell(i).Contains(x, y)) return i; return GuideR.Contains(x, y) ? 3 : -1; }
        public ThemeSwitch() { Cursor = Cursors.Hand; }
        protected override void OnMouseMove(MouseEventArgs e) { int h = Hit(X(e), Y(e)); Cursor = h >= 0 ? Cursors.Hand : Cursors.Default; if (h != hover) { hover = h; tip.SetToolTip(this, LW > ShortWidth + 2 || h < 0 ? null : h == 3 ? "How it works" : Names[h]); Invalidate(); } }
        protected override void OnMouseLeave(EventArgs e) { hover = -1; Invalidate(); }
        protected override void OnMouseClick(MouseEventArgs e)
        {
            int i = Hit(X(e), Y(e));
            if (i == 3) { if (GuideClicked != null) GuideClicked(this, EventArgs.Empty); }
            else if (i >= 0) { Theme.SetMode(Modes[i]); Invalidate(); }
        }

        static void Icon(Graphics g, int i, RectangleF r, Color ink, Color bg)
        {
            float cx = r.X + r.Width / 2, cy = r.Y + r.Height / 2;
            using (var pen = new Pen(ink, 1.6f) { StartCap = LineCap.Round, EndCap = LineCap.Round })
            using (var b = new SolidBrush(ink))
            {
                if (i == 0)   // sun
                {
                    g.FillEllipse(b, cx - 3.6f, cy - 3.6f, 7.2f, 7.2f);
                    for (int k = 0; k < 8; k++) { double a = k * Math.PI / 4; g.DrawLine(pen, cx + (float)Math.Cos(a) * 6f, cy + (float)Math.Sin(a) * 6f, cx + (float)Math.Cos(a) * 8.2f, cy + (float)Math.Sin(a) * 8.2f); }
                }
                else if (i == 1)   // moon
                {
                    using (var disc = new GraphicsPath())
                    using (var cut = new GraphicsPath())
                    {
                        disc.AddEllipse(cx - 6.5f, cy - 6.5f, 13, 13); cut.AddEllipse(cx - 2.2f, cy - 9.2f, 12, 12);
                        using (var rg = new Region(disc)) { rg.Exclude(cut); g.FillRegion(b, rg); }
                    }
                }
                else if (i == 2)   // system: half light, half dark
                {
                    g.DrawEllipse(pen, cx - 6.5f, cy - 6.5f, 13, 13);
                    g.FillPie(b, cx - 6.5f, cy - 6.5f, 13, 13, 90, 180);
                }
                else   // guide
                {
                    g.DrawEllipse(pen, cx - 7.5f, cy - 7.5f, 15, 15);
                    using (var sf = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center }) g.DrawString("?", Theme.CBold(8.5f), b, new RectangleF(cx - 8, cy - 7.5f, 16, 16), sf);
                }
            }
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = Begin(e); g.Clear(Theme.Chassis);
            // the guide key: a small key of its own
            var gr = GuideR;
            using (var p = Theme.Round(new RectangleF(gr.X, gr.Y + 2, gr.Width, gr.Height), 4)) using (var b = new SolidBrush(Theme.KeyShadow)) g.FillPath(b, p);
            using (var p = Theme.Round(gr, 4)) using (var b = new SolidBrush(hover == 3 ? ControlPaint.Light(Theme.Key, 0.3f) : Theme.Key)) g.FillPath(b, p);
            Icon(g, 3, gr, Theme.Ink, Theme.Key);
            // the theme group: one strip, the chosen one lit
            var all = new RectangleF(X0, 1, C * 3, H - 2);
            using (var p = Theme.Round(new RectangleF(all.X, all.Y + 2, all.Width, all.Height), 4)) using (var b = new SolidBrush(Theme.KeyShadow)) g.FillPath(b, p);
            using (var p = Theme.Round(all, 4)) using (var b = new SolidBrush(Theme.Key)) g.FillPath(b, p);
            for (int i = 0; i < 3; i++)
            {
                var r = Cell(i); bool on = Theme.Chosen == Modes[i];
                var inner = RectangleF.Inflate(r, -2.5f, -2.5f);
                if (on) using (var p = Theme.Round(inner, 3)) using (var b = new SolidBrush(Theme.Ink)) g.FillPath(b, p);
                else if (i == hover) using (var p = Theme.Round(inner, 3)) using (var b = new SolidBrush(Theme.Hover)) g.FillPath(b, p);
                Icon(g, i, r, on ? Theme.Pane : Theme.Muted, on ? Theme.Ink : Theme.Key);
            }
            // the name of what's under the pointer, beside the keys
            if (hover >= 0)
            {
                string t = hover == 3 ? "Guide: how Space Hunter works" : Names[hover] + (Theme.Chosen == Modes[hover] ? "  (on)" : "");
                var m = g.MeasureString(t, fTip);
                using (var b = new SolidBrush(Theme.Ink)) g.DrawString(t, fTip, b, gr.X - 10 - m.Width, (H - m.Height) / 2 + 1);
            }
        }
    }

    class CategoryList : Canvas
    {
        class Row { public float Y, H; public Category C; public string Note; public bool Tools; }
        readonly List<Row> rows = new List<Row>();
        List<Category> cats = new List<Category>();
        public Level Tier = Level.Safe;
        float totalH, scroll, dragOffset; int hover = -1; bool dragThumb;
        const float RowH = 54, SmallH = 38;
        float toolsH = 110;   // the section header row: set from the measured explain text
        public float HeaderH { get { return toolsH; } }
        public Category Selected;
        // The row whose files are showing. It opens where it is: what it is and what you'd lose, right under its name.
        Category openItem; string openPlain = "", openKeep = ""; float openH = 78; RectangleF moreBox; public bool MoreOpen;
        public event EventHandler MoreRequested;
        public Category OpenItem
        {
            get { return openItem; }
            set
            {
                if (openItem == value) return;
                var was = value == null ? null : rows.FirstOrDefault(r => r.C == value); float at = was == null ? 0 : was.Y - scroll;
                openItem = value; MoreOpen = false; moreBox = RectangleF.Empty;
                if (value != null) { openPlain = value.PlainLine(); openKeep = value.KeepLine(); }
                Relayout(); ShowOpen(was == null ? (float?)null : at);
            }
        }
        // the row you clicked stays under your pointer, and all of it is in view
        void ShowOpen(float? at)
        {
            var r = openItem == null ? null : rows.FirstOrDefault(q => q.C == openItem); if (r == null) return;
            if (at != null) ScrollTo(r.Y - at.Value);
            float foot = r.Y + r.H + (rows.IndexOf(r) < rows.Count - 1 ? 30 : 0);   // and a piece of the next row, so there is always one to click
            if (foot > scroll + LH) ScrollTo(foot - LH);
            if (r.Y < scroll) ScrollTo(r.Y);
        }
        public event EventHandler SelectionChanged, CheckedChanged, PanelRequested;
        Font fName = Theme.CSemi(10.5f), fNameSel = Theme.CBold(10.5f), fLine = Theme.CSans(9f), fSize = Theme.CSemi(11f),
             fFiles = Theme.CSans(8.5f), fTool = Theme.CSemi(9f), fTitle = Theme.CBold(10f), fNote = Theme.CMonoSemi(7.5f), fNoticeB = Theme.CSemi(9.75f);
        RectangleF tickAll, tickNone;

        public CategoryList() { TabStop = true; }

        public void SetItems(List<Category> c) { cats = c; Relayout(); }

        public void Relayout()
        {
            rows.Clear(); float y = 0;
            float th = toolsH;   // the section's heading, its explain line(s) and call to action (measured in OnPaint)
            rows.Add(new Row { Y = y, H = th, Tools = true }); y += th;
            var items = cats.Where(x => x.Level == Tier).ToList();
            var full = items.Where(x => !IsEmpty(x)).OrderByDescending(x => x.Bytes + x.HeldBack).ToList();
            var empty = items.Where(IsEmpty).ToList();
            foreach (var it in full) { float rh = it == openItem ? openH : RowH; rows.Add(new Row { Y = y, H = rh, C = it }); y += rh; }
            if (empty.Count > 0)
            {
                rows.Add(new Row { Y = y, H = 34, Note = "Nothing to clean right now (" + empty.Count + ")" }); y += 34;
                foreach (var it in empty) { float rh = it == openItem ? openH : SmallH; rows.Add(new Row { Y = y, H = rh, C = it }); y += rh; }
            }
            totalH = y + 12;
            if (Selected == null || Selected.Level != Tier || !cats.Contains(Selected)) Selected = full.Concat(empty).FirstOrDefault();
            ScrollTo(scroll);
            Invalidate();
        }

        static bool IsEmpty(Category c) { return c.Refused == null && !c.Blocked && c.Scanned && c.Bytes == 0 && c.Files == 0 && c.Picks.Count == 0 && c.HeldBack == 0; }

        // Most of a full Temp folder is often AI tools' files, which are an item of their own: say where they are.
        string Elsewhere()
        {
            var a = cats.FirstOrDefault(x => x.Id == "aitemp"); long b = a == null ? 0 : a.Bytes + a.HeldBack;
            return b < 100L << 20 ? "" : "Another " + Engine.Fmt(b) + " here is AI tools\u2019 working files: open Deep clean to choose";
        }

        float MaxScroll { get { return Math.Max(0, totalH - LH); } }
        void ScrollTo(float v) { scroll = Math.Max(0, Math.Min(MaxScroll, v)); Invalidate(); }
        protected override void OnResize(EventArgs e) { base.OnResize(e); ScrollTo(scroll); }
        protected override void OnMouseWheel(MouseEventArgs e) { ScrollTo(scroll - e.Delta / 120f * RowH); }
        protected override bool IsInputKey(Keys k) { return k == Keys.Up || k == Keys.Down || k == Keys.Space || k == Keys.Enter || base.IsInputKey(k); }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            var list = rows.Where(r => r.C != null).Select(r => r.C).ToList();
            int i = list.IndexOf(Selected);
            if (e.KeyCode == Keys.Down && i < list.Count - 1) Select(list[i + 1]);
            else if (e.KeyCode == Keys.Up && i > 0) Select(list[i - 1]);
            else if (e.KeyCode == Keys.Space && Selected != null) Toggle(Selected);
            else if (e.KeyCode == Keys.Enter && Selected != null && PanelRequested != null) PanelRequested(Selected, EventArgs.Empty);
        }

        void Select(Category c)
        {
            Selected = c;
            var r = rows.First(x => x.C == c);
            if (r.Y < scroll) ScrollTo(r.Y);
            else if (r.Y + r.H > scroll + LH) ScrollTo(r.Y + r.H - LH);
            Invalidate();
            if (SelectionChanged != null) SelectionChanged(this, EventArgs.Empty);
        }

        readonly Font fChip = Theme.CSemi(8.25f);
        // what you picked, against the whole item: files and space
        static string PickChip(Category c)
        {
            if (c.PickBytes < 0) return "measuring your picks…";
            string files = c.PickFiles <= c.Files ? c.PickFiles.ToString("N0") + " of " + c.Files.ToString("N0") + " files"
                                                  : c.PickFiles.ToString("N0") + (c.PickFiles == 1 ? " file" : " files");
            string size = c.PickBytes <= c.Bytes ? Engine.Fmt(c.PickBytes) + " of " + Engine.Fmt(c.Bytes) : Engine.Fmt(c.PickBytes);
            return files + "  ·  " + size;
        }

        public void TestToggle(Category c) { Toggle(c); }   // test hook
        void Toggle(Category c)
        {
            if (IsEmpty(c) || c.Refused != null) return;
            if (c.OnlyHeld && !c.Partial && !c.Checked) { if (PanelRequested != null) { Selected = c; PanelRequested(c, EventArgs.Empty); } return; }   // nothing old in it: what goes is chosen inside
            bool picked = c.Partial;
            c.Checked = !picked && !c.Checked; c.Picks.Clear(); c.PickBytes = -1; Invalidate();   // ticked by your picks: unticking clears them
            if (CheckedChanged != null) CheckedChanged(this, EventArgs.Empty);
        }

        // Tick all never empties the Recycle Bin along the way: that's a tick of its own. Untick all unticks everything.
        public static List<Category> ForAll(IEnumerable<Category> its, bool on) { var all = its.ToList(); var most = all.Where(c => c.Kind != Kind.RecycleBin).ToList(); return on && most.Count > 0 ? most : all; }
        public void SetAll(bool on)
        {
            foreach (var c in ForAll(cats.Where(x => x.Level == Tier && !IsEmpty(x) && !(on && x.OnlyHeld)), on)) { c.Checked = on; c.Picks.Clear(); }
            Invalidate(); if (CheckedChanged != null) CheckedChanged(this, EventArgs.Empty);
        }

        RectangleF Thumb()
        {
            if (MaxScroll <= 0) return RectangleF.Empty;
            float h = Math.Max(40, LH * LH / totalH);
            return new RectangleF(LW - 8, (LH - h) * scroll / MaxScroll, 4, h);
        }

        Row At(float y) { y += scroll; return rows.FirstOrDefault(x => x.C != null && y >= x.Y && y < x.Y + x.H); }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            Focus();
            float x = X(e), y = Y(e);
            var th = Thumb();
            if (!th.IsEmpty && x >= LW - 12) { dragThumb = true; dragOffset = y - th.Y; return; }
            if (tickAll.Contains(x, y)) { SetAll(true); return; }
            if (tickNone.Contains(x, y)) { SetAll(false); return; }
            if (moreBox.Contains(x, y)) { if (MoreRequested != null) MoreRequested(this, EventArgs.Empty); return; }
            var r = At(y);
            if (r == null) return;
            if (x < 56) { Toggle(r.C); return; }
            Selected = r.C; Invalidate();
            if (PanelRequested != null) PanelRequested(r.C, EventArgs.Empty);
        }
        protected override void OnMouseMove(MouseEventArgs e)
        {
            float x = X(e), y = Y(e);
            if (dragThumb) { var th = Thumb(); float track = LH - th.Height; if (track > 0) ScrollTo((y - dragOffset) * MaxScroll / track); return; }
            var r = At(y); int hv = r == null ? -1 : rows.IndexOf(r);
            Cursor = hv >= 0 || tickAll.Contains(x, y) || tickNone.Contains(x, y) ? Cursors.Hand : Cursors.Default;
            if (hv != hover) { hover = hv; Invalidate(); }
        }
        protected override void OnMouseUp(MouseEventArgs e) { dragThumb = false; }
        protected override void OnMouseLeave(EventArgs e) { if (hover != -1) { hover = -1; Invalidate(); } }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = Begin(e); g.Clear(Theme.Chassis);
            // the rows span the same edges as the section rail above (18 in from each side)
            float x0 = 18, w = LW - 18;
            float wantTools = toolsH, wantOpen = openH; moreBox = RectangleF.Empty;
            var nowrap = new StringFormat { Trimming = StringTrimming.EllipsisCharacter, FormatFlags = StringFormatFlags.NoWrap };
            for (int ri = 0; ri < rows.Count; ri++)
            {
                var r = rows[ri];
                float top = r.Y - scroll;
                if (r.Tools)   // measured even when scrolled out of view, so its height is always right
                {
                    float ew0 = Theme.Balanced(g, Theme.TierExplain(Tier), fLine, Math.Min(w - 40, 820));
                    float eh0 = Math.Min(g.MeasureString(Theme.TierExplain(Tier), fLine, (int)ew0).Height, 38);
                    wantTools = (float)Math.Round(40 + eh0 + 8 + 20 + 12);   // heading, explain, gap, call to action, gap
                }
                if (top > LH || top + r.H < 0) continue;
                if (r.Tools)
                {
                    string t = Theme.TierName(Tier).ToUpperInvariant();   // the line under it says what's in it
                    using (var b = new SolidBrush(Theme.Ink)) g.DrawString(t, fTitle, b, 22, top + 14);
                    var a = "Untick all"; var n = "Tick all";
                    var aw = g.MeasureString(a, fTool); var nw = g.MeasureString(n, fTool);
                    tickNone = new RectangleF(w - aw.Width - 2, top + 13, aw.Width + 4, 22);   // its underline ends on the rail's end
                    tickAll = new RectangleF(tickNone.X - nw.Width - 22, top + 13, nw.Width + 4, 22);
                    using (var b = new SolidBrush(Theme.Ink)) { g.DrawString(n, fTool, b, tickAll.X + 2, top + 14); g.DrawString(a, fTool, b, tickNone.X + 2, top + 14); }
                    using (var p = new Pen(Theme.Ink)) { g.DrawLine(p, tickAll.X + 2, top + 33, tickAll.Right - 2, top + 33); g.DrawLine(p, tickNone.X + 2, top + 33, tickNone.Right - 2, top + 33); }
                    // what this section is, in one plain line (two even lines when it wraps)
                    float ew = Theme.Balanced(g, Theme.TierExplain(Tier), fLine, Math.Min(w - 40, 820));
                    var em = g.MeasureString(Theme.TierExplain(Tier), fLine, (int)ew);
                    using (var b = new SolidBrush(Theme.Muted)) g.DrawString(Theme.TierExplain(Tier), fLine, b, new RectangleF(22, top + 40, ew, 38));
                    // the call to action: its own line, an orange bar and orange-deep words
                    float cy2 = top + 40 + Math.Min(em.Height, 38) + 8;
                    using (var b = new SolidBrush(Theme.Orange)) g.FillRectangle(b, 22, cy2 + 1, 3, 17);
                    using (var b = new SolidBrush(Theme.OrangeDeep))
                    using (var sf = new StringFormat { Trimming = StringTrimming.EllipsisWord, FormatFlags = StringFormatFlags.NoWrap })
                        g.DrawString(Theme.TierCta(Tier), fNoticeB, b, new RectangleF(32, cy2, w - 50, 20), sf);
                    using (var p = new Pen(Theme.Line)) g.DrawLine(p, x0, top + r.H - 1, w, top + r.H - 1);
                    continue;
                }
                if (r.Note != null) { using (var b = new SolidBrush(Theme.Soft)) g.DrawString(r.Note, fLine, b, 22, top + 12); continue; }

                var c = r.C;
                bool empty = IsEmpty(c), small = r.H == SmallH, opened = c == openItem; float midH = opened ? RowH : r.H;
                // the fill spans exactly the separator's span
                if (c == Selected || c == OpenItem || hover == ri) using (var br = new SolidBrush(c == Selected || c == OpenItem ? Theme.Selected : Theme.Hover)) g.FillRectangle(br, x0, top, w - x0, r.H - 1);
                if (c == OpenItem) using (var br = new SolidBrush(Theme.Ink)) g.FillRectangle(br, x0, top, 3, r.H - 1);   // its panel is the one showing
                using (var p = new Pen(Theme.Line)) g.DrawLine(p, x0, top + r.H - 1, w, top + r.H - 1);

                // checkbox: filled orange with a dark tick, an ink outline, or grey when there's nothing to clear
                var box = new RectangleF(24, top + (midH - 17) / 2f, 17, 17);
                if (empty || c.Refused != null) using (var path = Theme.Round(box, 2)) using (var pen = new Pen(Theme.Line, 1.6f)) g.DrawPath(pen, path);
                else if (c.Checked || c.Partial)   // ticked, by the item or by the files you picked in it
                {
                    using (var path = Theme.Round(box, 2)) using (var br = new SolidBrush(Theme.Orange)) g.FillPath(br, path);
                    if (c.Partial) using (var br = new SolidBrush(Theme.OnOrange)) g.FillRectangle(br, box.X + 4, box.Y + 7.4f, 9, 2.2f);   // only some of it, as on the tabs
                    else using (var pen = new Pen(Theme.OnOrange, 2.2f) { StartCap = LineCap.Square, EndCap = LineCap.Square })
                        g.DrawLines(pen, new[] { new PointF(box.X + 4, box.Y + 8.5f), new PointF(box.X + 7.5f, box.Y + 12), new PointF(box.X + 13, box.Y + 5) });
                }
                else using (var path = Theme.Round(box, 2)) using (var pen = new Pen(Theme.Ink, 1.6f)) g.DrawPath(pen, path);

                // chevron at the end: the whole row opens its panel
                using (var pen = new Pen(c == OpenItem || hover == ri ? Theme.Ink : Theme.Soft, c == OpenItem ? 2.4f : 1.8f) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round })
                {
                    float cx = w - 12, cy = top + midH / 2f;
                    g.DrawLines(pen, new[] { new PointF(cx - 4, cy - 6), new PointF(cx + 2, cy), new PointF(cx - 4, cy + 6) });
                }

                float x = 56, right = w - 34;
                string size = c.Blocked ? "measured as it's cleaned" : !c.Scanned ? "..." : c.Kind == Kind.RunHistory ? c.Files + (c.Files == 1 ? " entry" : " entries") :
                              c.Partial ? (c.PickBytes < 0 ? "..." : Engine.Fmt(c.PickBytes)) :
                              small && c.Busy >= 1 << 20 ? c.BusyLine() : small && c.Stay >= 1 << 20 ? (c.Yours == 0 ? c.StayLine() : Engine.Fmt(c.Stay) + " may be yours") : c.OnlyHeld && !c.Checked ? Engine.Fmt(c.HeldBack) : Engine.Fmt(c.Checked ? c.CleanBytes : c.Bytes);
                string files = !small && !c.Blocked && c.Scanned && c.Kind != Kind.RunHistory ? (c.Partial ? "ticked" : c.OnlyHeld && !c.Checked ? "held back" : (c.Files + (c.PicksGo ? c.PickFiles : 0)).ToString("N0") + (c.Files + (c.PicksGo ? c.PickFiles : 0) == 1 ? " file" : " files")) : "";
                bool held = c.HeldBack > 0 && !c.OnlyHeld && !c.Partial && !c.PicksGo && !small; if (held) files = "+ " + Engine.Fmt(c.HeldBack) + " held back";   // as loud as what can go now
                bool said = small && !c.Blocked && c.Scanned && (c.Stay >= 1 << 20 || c.Busy >= 1 << 20);   // nothing to clean, but something stays
                var sizeFont = c.Blocked || said ? fLine : fSize;
                var sz = g.MeasureString(size, sizeFont); var fz = g.MeasureString(files, held ? fSize : fFiles);
                // the size sits on the name's baseline, the file count on the subline's
                using (var br = new SolidBrush(empty || c.Blocked ? Theme.Soft : Theme.Ink)) g.DrawString(size, sizeFont, br, right - sz.Width, top + (said ? 10 : c.Blocked ? 18 : small ? 7.6f : 7.4f));
                using (var br = new SolidBrush(held || c.OnlyHeld && !c.Partial ? Theme.Ink : Theme.Soft)) using (var far = new StringFormat { Alignment = StringAlignment.Far }) g.DrawString(files, held ? fSize : fFiles, br, held ? right + 1.5f : right, top + (held ? 27.4f : 30.8f), far);

                float tw = right - Math.Max(sz.Width, fz.Width) - 18 - x;
                var nameFont = c == Selected ? fNameSel : fName;
                if (small)
                {
                    using (var br = new SolidBrush(Theme.Soft)) g.DrawString(c.Name, fLine, br, new RectangleF(x, top + 10, tw, 20), nowrap);
                    continue;
                }
                using (var br = new SolidBrush(Theme.Ink)) g.DrawString(c.Name, nameFont, br, new RectangleF(x, top + 8, tw, 22), nowrap);
                float chipY = top + 30;
                if (opened)
                {
                    string ml = MoreOpen ? "Hide notes" : "More about this"; var mm = g.MeasureString(ml, fTool);
                    float lw = Math.Max(120, right - Math.Max(mm.Width, Math.Max(sz.Width, fz.Width)) - 24 - x), ly = top + 31;
                    if (openPlain.Length > 0) { float h1 = g.MeasureString(openPlain, fLine, (int)lw).Height; using (var br = new SolidBrush(Theme.Muted)) g.DrawString(openPlain, fLine, br, new RectangleF(x, ly, lw, h1 + 2)); ly += h1 + 2; }
                    if (openKeep.Length > 0) { float h2 = g.MeasureString(openKeep, fNoticeB, (int)lw).Height; using (var br = new SolidBrush(Theme.Ink)) g.DrawString(openKeep, fNoticeB, br, new RectangleF(x, ly, lw, h2 + 2)); ly += h2 + 2; }
                    float my = Math.Max(top + 51, ly - 19); moreBox = new RectangleF(right - mm.Width, my - 2, mm.Width, 22);
                    using (var br = new SolidBrush(Theme.Ink)) g.DrawString(ml, fTool, br, right - mm.Width, my);
                    using (var pen = new Pen(Theme.Ink)) g.DrawLine(pen, right - mm.Width + 2, my + 17, right - 2, my + 17);
                    chipY = ly + 3; float need = (float)Math.Ceiling(Math.Max(my + 21, c.Partial ? chipY + 20 : ly) - top + 7);
                    if (Math.Abs(need - openH) > 0.5f) wantOpen = need;
                    if (!c.Partial) continue;
                }
                if (c.Partial)   // a small display chip: "1 of 10 files · 12 MB of 340 MB"
                {
                    string chip = PickChip(c), says = opened ? "" : c.ByChat ? Chats.PickShort(c) : c.Short;
                    var cs = g.MeasureString(chip, fChip);
                    float cw = Math.Min(cs.Width + 12, tw);
                    // the item's own description first, then the chip; the description gives way when space is short
                    float dw = Math.Min(g.MeasureString(says, fLine, PointF.Empty, StringFormat.GenericTypographic).Width + 14, tw - cw - 8);
                    if (dw > 30) using (var br = new SolidBrush(Theme.Soft)) g.DrawString(says, fLine, br, new RectangleF(x, top + 30, dw, 18), nowrap);
                    else dw = opened ? -4 : -8;
                    var cr = new RectangleF(x + dw + 4, chipY - 1, cw, 19);
                    using (var p = Theme.Round(cr, 3)) using (var br = new SolidBrush(Theme.Screen)) g.FillPath(br, p);
                    using (var br = new SolidBrush(Theme.DisplayInk)) g.DrawString(chip, fChip, br, new RectangleF(cr.X + 6, cr.Y + 2.5f, cr.Width - 8, 16), nowrap);
                    continue;
                }
                string elsewhere = c.Id != "temp" ? "" : Elsewhere();
                string open = c.BusyLine().Length > 0 ? c.BusyLine() + "  ·  " : "";   // first, so it's never cut off or left out
                string sub = c.Blocked ? "A Windows system folder" : open + (c.HeldBack > 0 && !c.Plus ? (c.OnlyHeld ? c.HeldLine() : (c.AgeMinutes > 0 ? "Older than " + Engine.FmtAge(c.AgeMinutes) : c.Short) + "  ·  open to tick " + (c.AgeMinutes > 0 ? "newer ones" : "the rest") + (c.Kept >= 1 << 20 ? "  ·  " + Engine.Fmt(c.Kept) + " unticked by you" : "")) : elsewhere.Length > 0 && !c.Plus ? elsewhere :
                             c.Short + (c.Plus ? "  ·  with " + (c.PickBytes < 0 ? "…" : Engine.Fmt(c.PickBytes)) + " of yours" : "") + (c.StayLine().Length > 0 ? "  ·  " + c.StayLine() : "") + (c.AgeChoice ? (c.AgeMinutes > 0 ? "  ·  older than " + Engine.FmtAge(c.AgeMinutes) : "  ·  everything") : (c.Kind == Kind.Contents || c.Kind == Kind.Subfolders) && open.Length == 0 && c.StayLine().Length == 0 ? "  ·  all of it" : ""));
                using (var br = new SolidBrush(Theme.Soft)) g.DrawString(sub, fLine, br, new RectangleF(x, top + 30, tw, 18), nowrap);
            }
            var th = Thumb();
            if (!th.IsEmpty) using (var p = Theme.Round(th, 2)) using (var br = new SolidBrush(Color.FromArgb(120, Theme.Ink))) g.FillPath(br, p);
            if (Math.Abs(wantTools - toolsH) > 0.5f) { toolsH = wantTools; Relayout(); }   // the header's real height: lay out again
            if (Math.Abs(wantOpen - openH) > 0.5f) { openH = wantOpen; Relayout(); ShowOpen(null); }
        }
    }

    // The panel for one item: what to clean (older-than or everything), the notes, and its folders with a keep switch.
    // How things are cleaned (delete or Recycle Bin) is chosen once, in the confirm window.
    class DetailPanel : Panel, IMessageFilter
    {
        public event EventHandler AgeChanged, KeepChanged, CloseRequested, WidenRequested, RemoveFromHome, TickChanged;
        Category cat; Key wideKey; readonly ToolTip wideTip = new ToolTip();
        public void Widened(bool wide, bool can) { wideKey.Arrows = wide ? -1 : 1; wideKey.Visible = can; string t = wide ? "Make this narrower" : "Make this wider"; if (wideKey.AccessibleName != t) { wideKey.AccessibleName = t; wideTip.SetToolTip(wideKey, t); } PlaceHead(); }
        readonly Panel clip = new Panel(), thumb = new Panel();
        readonly FlowLayoutPanel flow = new FlowLayoutPanel();
        Label tag, title, stats, what, deletes, safe, after, ageHint, ageValue, foldersHead, whatHead;
        Key olderKey, allKey, minus, plus, uMin, uHrs, uDays, closeKey, removeKey;
        FlowLayoutPanel modeRow, ageRow, folders, removeRow;
        Label insideHead, insideHint, plainLine, keepLine; FlowLayoutPanel statRow; InsideList inside; PileList piles; FrameList frames; bool byFrames; FlowLayoutPanel linkRow; LinkLabel ageLink; bool ageOpen;
        TableLayoutPanel summary; Label sumWhat, sumGoes, sumAfter; LinkLabel moreLink; bool more;
        readonly List<Control> details = new List<Control>();   // the full notes, shown by "More about this item"
        int value = 14, unit = 2;   // unit: 0 minutes, 1 hours, 2 days
        bool loading;

        public DetailPanel()
        {
            BackColor = Theme.Pane; DoubleBuffered = true;
            // a fixed band for the section name and Close; one pixel at the left keeps the Line-coloured rule visible
            Padding = new Padding(1, Theme.D(52), 0, 0);
            clip.Dock = DockStyle.Fill; clip.BackColor = Theme.Pane; Controls.Add(clip);
            flow.FlowDirection = FlowDirection.TopDown; flow.WrapContents = false;
            flow.AutoScroll = false; flow.AutoSize = true; flow.AutoSizeMode = AutoSizeMode.GrowAndShrink;
            flow.Padding = new Padding(Theme.D(28) - 1, Theme.D(2), Theme.D(24), Theme.D(30));   // less the rule's pixel flow.BackColor = Theme.Pane; flow.Location = Point.Empty;
            clip.Controls.Add(flow);
            // no stock scrollbar: the wheel moves the content, and a thin bar shows where you are
            thumb.BackColor = Theme.Disabled; thumb.Width = Theme.D(4); thumb.Visible = false;
            clip.Controls.Add(thumb); thumb.BringToFront();
            clip.Resize += (s, e) => { flow.MinimumSize = new Size(clip.ClientSize.Width, 0); flow.MaximumSize = new Size(clip.ClientSize.Width, 0); FitWidths(); ScrollBy(0); };
            flow.SizeChanged += (s, e) => ScrollBy(0);
            Application.AddMessageFilter(this);
            Disposed += (s, e) => Application.RemoveMessageFilter(this);

            closeKey = new Key("\u00d7") { Height = Theme.D(28), AccessibleName = "Close" }; closeKey.Font = Theme.Semi(13f); closeKey.FitWidth(); new ToolTip().SetToolTip(closeKey, "Close (Esc)");
            closeKey.Click += (s, e) => { if (CloseRequested != null) CloseRequested(this, EventArgs.Empty); };
            Controls.Add(closeKey); closeKey.BringToFront();
            wideKey = new Key("") { Height = closeKey.Height, Width = closeKey.Width, Arrows = 1 };
            wideKey.Click += (s, e) => { if (WidenRequested != null) WidenRequested(this, EventArgs.Empty); };
            Controls.Add(wideKey); wideKey.BringToFront();
            Resize += (s, e) => { PlaceHead(); };

            tag = L(Theme.Semi(9.5f), Theme.Muted, 2);
            flow.Controls.Remove(tag); Controls.Add(tag); tag.Location = new Point(Theme.D(28 + 1.6f), Theme.D(26));   // letters on the title's left edge
            tag.SizeChanged += (s, e) => PlaceHead();
            // the name wraps to a second line rather than cutting off (FitWidths caps it at two lines)
            title = L(Theme.Bold(14f), Theme.Ink, 3); title.AutoEllipsis = true;
            stats = L(Theme.Sans(10f), Theme.Muted, 4);
            stats.Margin = new Padding(Theme.D(0.8f), 0, 0, Theme.D(4));   // smaller type sits a hair further in: line its letters up with the title's

            whatHead = Head("What to clean");
            modeRow = Row(6);
            olderKey = new Key("only older than"); allKey = new Key("everything");
            olderKey.Margin = Theme.Pad(0, 0, 4, 0); allKey.Margin = new Padding(0);
            modeRow.Controls.AddRange(new Control[] { olderKey, allKey });
            ageRow = Row(4);
            minus = new Key("−") { Width = Theme.D(34) }; plus = new Key("+") { Width = Theme.D(34) };
            ageValue = new Label { AutoSize = false, Width = Theme.D(48), Height = Theme.D(34), TextAlign = ContentAlignment.MiddleCenter, Font = Theme.Semi(13f), ForeColor = Theme.Ink, BackColor = Theme.Pane };
            uMin = new Key("min"); uHrs = new Key("hours"); uDays = new Key("days");
            minus.Margin = new Padding(0); plus.Margin = Theme.Pad(0, 0, 10, 0);
            foreach (var k in new[] { uMin, uHrs, uDays }) k.Margin = Theme.Pad(0, 0, 4, 0);
            ageRow.Controls.AddRange(new Control[] { minus, ageValue, plus, uMin, uHrs, uDays });
            ageHint = L(Theme.Sans(9.25f), Theme.Soft, 18);

            olderKey.Click += (s, e) => { if (cat != null && cat.AgeMinutes == 0) SetAge(cat.LastAge > 0 ? cat.LastAge : 14 * Engine.Day); };
            allKey.Click += (s, e) => { if (cat != null && cat.AgeMinutes > 0) { cat.LastAge = cat.AgeMinutes; SetAge(0); } };
            minus.Click += (s, e) => { if (value > 1) { value--; AgeFromKeys(); } };
            plus.Click += (s, e) => { if (value < 999) { value++; AgeFromKeys(); } };
            uMin.Click += (s, e) => { unit = 0; AgeFromKeys(); };
            uHrs.Click += (s, e) => { unit = 1; AgeFromKeys(); };
            uDays.Click += (s, e) => { unit = 2; AgeFromKeys(); };

            what = Section("What is it?");
            deletes = Section("What gets cleaned");
            safe = Section("Is it safe?");
            after = Section("What happens after");
            // three short lines always in view; the full notes above open with "More about this item"
            summary = new TableLayoutPanel { AutoSize = true, ColumnCount = 2, RowCount = 3, BackColor = Theme.Pane, Margin = new Padding(Theme.D(1.6f), Theme.D(4), 0, Theme.D(4)), Padding = new Padding(0) };
            summary.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, Theme.D(92))); summary.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            // the key a pixel lower, so it shares its value's baseline
            Func<string, Label> sk = t => new Label { Text = t, AutoSize = true, Font = Theme.Sans(9.5f), ForeColor = Theme.Muted, BackColor = Theme.Pane, Margin = new Padding(0, Math.Max(1, Theme.D(0.8f)), 0, Theme.D(4)), UseMnemonic = false };
            Func<Label> sv = () => new Label { AutoSize = true, Font = Theme.Sans(9.75f), ForeColor = Theme.Ink, BackColor = Theme.Pane, Margin = Theme.Pad(0, 0, 0, 4), UseMnemonic = false };
            sumWhat = sv(); sumGoes = sv(); sumAfter = sv();
            summary.Controls.Add(sk("What it is"), 0, 0); summary.Controls.Add(sumWhat, 1, 0);
            summary.Controls.Add(sk("What goes"), 0, 1); summary.Controls.Add(sumGoes, 1, 1);
            summary.Controls.Add(sk("After"), 0, 2); summary.Controls.Add(sumAfter, 1, 2);
            flow.Controls.Add(summary);
            moreLink = new LinkLabel { Text = "About this item", AutoSize = true, Font = Theme.Semi(9.5f), LinkColor = Theme.Ink, ActiveLinkColor = Theme.OrangeDeep, VisitedLinkColor = Theme.Ink, BackColor = Theme.Pane, Margin = new Padding(Theme.D(1.6f), 0, 0, Theme.D(14)), LinkBehavior = LinkBehavior.AlwaysUnderline, UseMnemonic = false };
            moreLink.LinkClicked += (s, e) => { more = !more; ShowMore(); };
            // two links under the name: the full notes, and the age rule
            linkRow = Row(6); linkRow.Margin = new Padding(Theme.D(1.6f), Theme.D(2), 0, Theme.D(4));
            moreLink.Margin = Theme.Pad(0, 0, 18, 0); linkRow.Controls.Add(moreLink);
            ageLink = new LinkLabel { Text = "Change the age", AutoSize = true, Font = Theme.Semi(9.5f), LinkColor = Theme.Ink, ActiveLinkColor = Theme.OrangeDeep, VisitedLinkColor = Theme.Ink, BackColor = Theme.Pane, Margin = new Padding(0), LinkBehavior = LinkBehavior.AlwaysUnderline, UseMnemonic = false };
            ageLink.LinkClicked += (s, e) => { ageOpen = !ageOpen; ShowMode(); };
            linkRow.Controls.Add(ageLink);
            ageLink.LinkBehavior = LinkBehavior.NeverUnderline; ageLink.Padding = Theme.Pad(0, 0, 0, 4);   // underlined like the other links, clear of the letters
            ageLink.Paint += (s, e) => { using (var pen = new Pen(Theme.Ink)) e.Graphics.DrawLine(pen, Theme.D(3), ageLink.Height - Theme.D(3), ageLink.Width - Theme.D(3), ageLink.Height - Theme.D(3)); };
            linkRow.Visible = false;
            // the size, with the age rule's link right beside it; the full notes' link sits in the band, by the section's name
            statRow = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Margin = new Padding(0, 0, 0, Theme.D(4)), BackColor = Theme.Pane };
            flow.Controls.Add(statRow); stats.Margin = new Padding(Theme.D(0.8f), 0, 0, 0); statRow.Controls.Add(stats);
            ageLink.Margin = Theme.Pad(8, 0, 0, 0); statRow.Controls.Add(ageLink);
            statRow.Controls.Remove(ageLink); Controls.Add(ageLink); ageLink.BringToFront(); ageLink.SizeChanged += (s, e) => PlaceHead();
            plainLine = L(Theme.Sans(10f), Theme.Ink, 0); plainLine.Margin = new Padding(Theme.D(0.8f), 0, 0, Theme.D(1));
            keepLine = L(Theme.Semi(10f), Theme.Ink, 2); keepLine.Margin = new Padding(Theme.D(0.8f), 0, 0, Theme.D(2));
            piles = new PileList { Margin = Theme.Pad(0, 0, 0, 14), Visible = false };
            piles.Changed += (s, e) => { if (KeepChanged != null && cat != null) KeepChanged(cat, EventArgs.Empty); };
            piles.TickChanged += (s, e) => { if (cat == null) return; ShowMode(); if (TickChanged != null) TickChanged(cat, EventArgs.Empty); };
            piles.Resized += (s, e) => ScrollBy(0);
            flow.Controls.Add(piles);
            frames = new FrameList { Margin = Theme.Pad(0, 0, 0, 14), Visible = false };
            frames.TickChanged += (s, e) => { if (cat == null) return; ShowMode(); if (TickChanged != null) TickChanged(cat, EventArgs.Empty); };
            frames.Resized += (s, e) => ScrollBy(0);
            flow.Controls.Add(frames);
            binList = new BinList { Margin = Theme.Pad(0, 0, 0, 14), Visible = false }; binList.Resized += (s, e) => ScrollBy(0); binList.Changed += (s, e) => { if (BinChanged != null) BinChanged(this, EventArgs.Empty); };
            flow.Controls.Add(binList);
            foldersHead = Head("Folders  ·  keep one to never clean it");
            folders = new FlowLayoutPanel { AutoSize = true, FlowDirection = FlowDirection.TopDown, WrapContents = false, Margin = Theme.Pad(0, 4, 0, 8), BackColor = Theme.Pane };
            flow.Controls.Add(folders);
            // a folder you added: look inside it and untick what should stay
            insideHead = Head("Inside this folder  \u00b7  untick what should stay");
            insideHint = L(Theme.Sans(9.25f), Theme.Soft, 4);
            insideHint.Text = "Ticked files and folders are cleaned (older than the age above). Click a folder's name to look inside it.";
            inside = new InsideList { Margin = Theme.Pad(0, 2, 0, 14) };
            inside.Changed += (s, e) => { described.Clear(); if (cat != null) Describe(cat); if (KeepChanged != null && cat != null) KeepChanged(cat, EventArgs.Empty); };
            inside.Resized += (s, e) => { ScrollBy(0); };
            flow.Controls.Add(inside);
            // right under the age setting, so it's the first thing you see for your own folder
            int at = 1;
            flow.Controls.SetChildIndex(insideHead, at); flow.Controls.SetChildIndex(insideHint, at + 1); flow.Controls.SetChildIndex(inside, at + 2);
            removeRow = Row(8);
            removeKey = new Key("remove from cleanup list");
            removeKey.Click += (s, e) => { if (RemoveFromHome != null && cat != null) RemoveFromHome(cat, EventArgs.Empty); };
            removeRow.Controls.Add(removeKey);
            inside.TickChanged += (s, e) => { if (cat == null) return; ShowMode(); if (TickChanged != null) TickChanged(cat, EventArgs.Empty); };
            // top to bottom: name and size, the short summary, what to clean, the files; the full notes and folders after
            var order = new List<Control> { title, statRow, plainLine, keepLine, linkRow, summary };
            order.AddRange(details);   // the full notes open right under their link
            order.AddRange(new Control[] { whatHead, modeRow, ageRow, ageHint, insideHead, insideHint, inside, piles, frames, binList }); order.Add(foldersHead); order.Add(folders); order.Add(removeRow);
            for (int i = 0; i < order.Count; i++) flow.Controls.SetChildIndex(order[i], i);
            foreach (var d in details) d.Visible = false;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            using (var p = new Pen(Theme.Line)) e.Graphics.DrawLine(p, 0, 0, 0, Height);
        }

        public bool PreFilterMessage(ref Message m)
        {
            if (m.Msg != 0x020A || !Visible || !IsHandleCreated || Width < 50) return false;   // WM_MOUSEWHEEL over this panel
            if (!RectangleToScreen(ClientRectangle).Contains(Cursor.Position)) return false;
            int delta = (short)(((long)m.WParam >> 16) & 0xFFFF);
            ScrollBy(delta / 120 * Theme.D(64));
            return true;
        }

        void ScrollBy(int d)
        {
            int min = Math.Min(0, clip.ClientSize.Height - flow.Height);
            flow.Top = Math.Max(min, Math.Min(0, flow.Top + d));
            thumb.Visible = min < 0;
            if (min < 0)
            {
                int h = Math.Max(Theme.D(30), clip.ClientSize.Height * clip.ClientSize.Height / flow.Height);
                thumb.SetBounds(clip.ClientSize.Width - Theme.D(8), (int)((clip.ClientSize.Height - h) * (double)flow.Top / min), Theme.D(4), h);
            }
        }

        FlowLayoutPanel Row(int bottom)
        {
            var r = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Margin = Theme.Pad(0, 4, 0, bottom), BackColor = Theme.Pane };
            flow.Controls.Add(r); return r;
        }
        Label L(Font f, Color col, int bottom)
        {
            var l = new Label { AutoSize = true, Font = f, ForeColor = col, Margin = Theme.Pad(0, 0, 0, bottom), BackColor = Theme.Pane, UseMnemonic = false };
            flow.Controls.Add(l); return l;
        }
        Label Head(string t) { var h = L(Theme.Semi(10f), Theme.Muted, 2); h.Margin = new Padding(Theme.D(0.8f), 0, 0, Theme.D(2)); h.Text = t; return h; }
        Label Section(string heading) { var h = Head(heading); var l = L(Theme.Sans(10.25f), Theme.Ink, 14); details.Add(h); details.Add(l); return l; }
        public void TestInto(string dir) { inside.TestGo(dir); }   // test hook
        public void TestOpen(string part) { if (part == "end") { ScrollBy(-99999); return; } more = part == "about"; ageOpen = part == "age"; ShowMore(); ShowMode(); }   // test hook
        void ShowMore()
        {
            foreach (var d in details) d.Visible = more;
            FitWidths(); ScrollBy(0);
        }
        // the first sentence of a note, for the short summary
        static string First(string t)
        {
            if (string.IsNullOrEmpty(t)) return "";
            int i = t.IndexOf(". "); return i > 0 && i < 160 ? t.Substring(0, i + 1) : t;
        }

        public bool More { get { return more; } }
        public void ToggleMore() { more = !more; ShowMore(); if (more) { flow.Top = 0; ScrollBy(0); } }
        void Compact()
        {
            Padding = new Padding(1, Theme.D(44), 0, 0);
            tag.Text = title.Text; tag.AutoEllipsis = true;
            // its row, on the left, says what it is; here only what stops it, if anything does
            title.Visible = plainLine.Visible = keepLine.Visible = false; statRow.Visible = cat.Refused != null;
        }
        // one line: whose files these are, how old they must be, Close
        void PlaceHead()
        {
            if (closeKey == null || tag == null || ageLink == null) return;
            closeKey.Location = new Point(Width - closeKey.Width - Theme.D(24), Theme.D(10));
            wideKey.Location = new Point(closeKey.Left - wideKey.Width - Theme.D(4), closeKey.Top);
            int right = (wideKey.Visible ? wideKey.Left : closeKey.Left) - Theme.D(16), mid = closeKey.Top + closeKey.Height / 2;
            ageLink.Location = new Point(right - ageLink.Width, mid - ageLink.Height / 2);
            if (ageOn) right = ageLink.Left - Theme.D(14);
            tag.MaximumSize = new Size(Math.Max(Theme.D(60), right - tag.Left), TextRenderer.MeasureText("Ag", tag.Font).Height);
            tag.Location = new Point(tag.Left, mid - tag.Height / 2);
        }
        bool ageOn;

        void FitWidths()
        {
            int w = Math.Max(Theme.D(200), clip.ClientSize.Width - flow.Padding.Horizontal - Theme.D(4));
            foreach (Control c in flow.Controls) if (c is Label && c != title) c.MaximumSize = new Size(w, 0);
            title.MaximumSize = new Size(w, 2 * TextRenderer.MeasureText("Ag", title.Font).Height);   // two lines at most
            stats.MaximumSize = new Size(w, 0);   // in its own row, so it wraps too
            PlaceHead();
            inside.Width = w; piles.Width = w; frames.Width = w; binList.Width = w;
            foreach (var l in new[] { sumWhat, sumGoes, sumAfter }) l.MaximumSize = new Size(Math.Max(Theme.D(120), w - Theme.D(96)), 0);
        }

        public Category Current { get { return cat; } }

        public void ShowCategory(Category c) { ShowCategory(c, false); }
        // keepPlace: the same item refreshed (a re-measure after a tick or an age change), so stay where you were
        public void ShowCategory(Category c, bool keepPlace)
        {
            keepPlace = keepPlace && c == cat;
            if (c != cat) { ageOpen = false; more = false; }   // each item opens with its files in view
            loading = true; cat = c;
            int br = c.IsCustom ? -1 : c.Name.IndexOf(" (");
            title.Text = br > 0 ? c.Name.Substring(0, br) : c.Name;   // the examples in brackets are on its row, and in About this item
            stats.Text = !c.Scanned ? "Scanning..." : c.Kind == Kind.RunHistory ? c.Files + " entries" :
                         Engine.Fmt(c.Bytes) + "  ·  " + c.Files.ToString("N0") + (c.Files == 1 ? " file" : " files") + (c.AgeChoice && c.AgeMinutes > 0 ? " older than " + Engine.FmtAge(c.AgeMinutes) : "");
            if (c.Refused != null) stats.Text = "Space Hunter won't clean this: " + c.Refused + ". Use “Remove from cleanup list” below.";
            what.Text = c.What; deletes.Text = c.Deletes; safe.Text = c.SafeText; after.Text = c.After;
            sumWhat.Text = First(c.What); sumAfter.Text = First(c.After);
            removeRow.Visible = c.IsCustom;
            ShowAge();

            // every item that cleans folders shows what's in them (a single file you added has nothing inside)
            bool files = c.Kind == Kind.Contents || c.Kind == Kind.Subfolders || c.Kind == Kind.Frames;
            hasInside = files && c.Refused == null && !(c.IsCustom && File.Exists(c.Roots[0]));
            byChat = hasInside && c.ByChat; byFrames = hasInside && c.Kind == Kind.Frames;
            insideHead.Visible = piles.Visible = false; insideHint.Visible = false; inside.Visible = hasInside && !byChat && !byFrames; piles.Visible = byChat; frames.Visible = byFrames;
            bool bin = c.Kind == Kind.RecycleBin; binList.Visible = bin; if (bin) binList.Open(!keepPlace);
            summary.Visible = !hasInside && !bin;   // nothing to list: the short notes take the room
            keepLine.Text = c.IsCustom ? First(c.SafeText) + " Check before ticking." : c.KeepIf ?? First(c.After);
            keepLine.Visible = c.Refused == null;
            plainLine.Text = string.Join(" ", new[] { c.Plain, c.LastRan() }.Where(q => q != null)); plainLine.Visible = c.Refused == null && c.Plain != null && hasInside;
            Compact();
            if (c.IsCustom) Describe(c);
            if (byFrames) frames.Open(c); else if (byChat) piles.Open(c, !keepPlace); else if (hasInside) inside.Open(c, !keepPlace);
            ShowMode();
            if (c.Refused != null) { sumGoes.Text = "Nothing. This is never cleaned."; sumAfter.Text = "Taking it off the list doesn't delete it."; }
            ShowMore();
            folders.Controls.Clear();
            var list = hasInside || c.IsCustom ? new List<string>() : FolderList(c);   // the list above already shows the folders
            foldersHead.Visible = folders.Visible = list.Count > 0;
            foreach (var path in list.Take(14))
            {
                var p = path;
                bool kept = Keep.IsKept(p);
                var row = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Margin = Theme.Pad(0, 2, 0, 2), BackColor = Theme.Pane };
                var k = new Key(kept ? "kept" : "keep") { Height = Theme.D(28), Toggled = kept, Enabled = !Keep.IsBuiltIn(p) };   // Space Hunter's own folder stays kept
                k.Font = Theme.Semi(8.5f);
                k.Click += (s, e) => { if (Keep.IsKept(p)) Keep.Remove(p); else Keep.Add(p); if (KeepChanged != null) KeepChanged(cat, EventArgs.Empty); ShowCategory(cat, true); };
                var ll = new LinkLabel { Text = Theme.MidPath(p, 44), AutoSize = true, Font = Theme.Sans(9.5f), LinkColor = kept ? Theme.Soft : Theme.Ink, ActiveLinkColor = Theme.OrangeDeep, VisitedLinkColor = Theme.Ink, Margin = Theme.Pad(8, 6, 0, 0), LinkBehavior = LinkBehavior.HoverUnderline, UseMnemonic = false };
                ll.LinkClicked += (s, e) => { try { Process.Start("explorer.exe", "\"" + p + "\""); } catch { } };
                row.Controls.Add(k); row.Controls.Add(ll);
                folders.Controls.Add(row);
            }
            if (list.Count > 14) folders.Controls.Add(new Label { Text = "+ " + (list.Count - 14) + " more", AutoSize = true, ForeColor = Theme.Soft, Font = Theme.Sans(9f) });
            FitWidths();
            if (!keepPlace) flow.Top = 0;
            ScrollBy(0);
            loading = false;
        }

        public event EventHandler BinChanged;   // the last clean was put back, or emptied
        bool hasInside, byChat; BinList binList;
        public int ScrollTop { get { return flow.Top; } }   // test hook
        public void ShowFiles() { if (hasInside) { ScrollBy(-flow.Top - (byFrames ? frames : byChat ? piles : (Control)inside).Top + Theme.D(12)); } }   // test hook: scroll to the files
        // What the item will clean right now: all of it (by its age rule), only what you picked, or nothing yet.
        void ShowMode()
        {
            var c = cat;
            bool age = c.AgeChoice && c.Refused == null && (!c.Partial || byChat);
            ageOn = ageLink.Visible = age && hasInside; ageLink.Text = ageOpen ? "Done" : c.AgeMinutes > 0 ? "Only older than " + Engine.FmtAge(c.AgeMinutes) + "  \u25be" : "Any age  \u25be";
            // the item's name is never cut for the sake of one word
            if (ageOn && ageLink.Text.StartsWith("Only ") && TextRenderer.MeasureText(title.Text, tag.Font).Width + TextRenderer.MeasureText(ageLink.Text, ageLink.Font).Width > Width - closeKey.Width - wideKey.Width - tag.Left - Theme.D(24 + 4 + 16 + 14 + 6)) ageLink.Text = "O" + ageLink.Text.Substring(6);
            whatHead.Visible = modeRow.Visible = ageRow.Visible = ageHint.Visible = age && (ageOpen || !hasInside);
            sumGoes.Text = c.Partial ? "Only the files you tick below, whatever their age, in the next clean." :
                           !c.Checked && hasInside ? "Nothing yet: tick the item, or tick files below to clean just those." :
                           c.AgeChoice ? (c.AgeMinutes > 0 ? "Files untouched for " + Engine.FmtAge(c.AgeMinutes) + " or more." : "Everything in it, whatever its age.") :
                           First(c.Deletes);
            inside.Regroup(); inside.Invalidate(); piles.Invalidate(); frames.Invalidate();
            FitWidths(); ScrollBy(0);
        }

        // The folders an item works on. For folder-per-session items, the sessions themselves (so one can be kept).
        static List<string> FolderList(Category c)
        {
            var roots = Engine.ExistingRoots(c).ToList();
            if (c.Kind != Kind.Subfolders) return roots;
            var subs = new List<string>();
            foreach (var r in roots)
                try { subs.AddRange(Directory.GetDirectories(r).OrderByDescending(d => { try { return new DirectoryInfo(d).LastWriteTime; } catch { return DateTime.MinValue; } })); } catch { }
            return subs;
        }

        void ShowAge()
        {
            bool older = cat.AgeMinutes > 0;
            olderKey.Toggled = older; allKey.Toggled = !older;
            int m = older ? cat.AgeMinutes : (cat.LastAge > 0 ? cat.LastAge : 14 * Engine.Day);
            if (m % Engine.Day == 0) { unit = 2; value = m / Engine.Day; }
            else if (m % Engine.Hour == 0) { unit = 1; value = m / Engine.Hour; }
            else { unit = 0; value = m; }
            ageValue.Text = value.ToString();
            ageValue.ForeColor = older ? Theme.Ink : Theme.Disabled;
            foreach (var k in new[] { minus, plus, uMin, uHrs, uDays }) k.Enabled = older;
            uMin.Toggled = older && unit == 0; uHrs.Toggled = older && unit == 1; uDays.Toggled = older && unit == 2;
            ageHint.Text = (older ? "Files changed or added in the last " + Engine.FmtAge(cat.AgeMinutes) + " stay." : "Every file, whatever its age.") +
                           " Files an app has locked are skipped.";
            if (sumGoes != null && !loading && hasInside) ShowMode();
            foreach (var k in new Key[] { olderKey, allKey, uMin, uHrs, uDays }) k.Invalidate();
        }

        void SetAge(int minutes)
        {
            cat.AgeMinutes = minutes; if (minutes > 0) cat.LastAge = minutes;
            ShowAge(); ShowMode();
            if (byChat) piles.Open(cat); else if (inside != null) { inside.Regroup(); inside.Invalidate(); }   // What's inside ticks and unticks by the new age at once
            if (!loading && AgeChanged != null) AgeChanged(cat, EventArgs.Empty);
        }

        void AgeFromKeys()
        {
            int mult = unit == 2 ? Engine.Day : unit == 1 ? Engine.Hour : 1;
            SetAge(Math.Max(1, value) * mult);
        }

        public void RefreshStats(Category c) { if (c == cat) ShowCategory(c, true); }

        // A folder you added: say what's actually in it (worked out here, nothing is sent anywhere).
        readonly Dictionary<string, string> described = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        void Describe(Category c)
        {
            string root = c.Roots[0], text;
            if (described.TryGetValue(root, out text)) { what.Text = text; return; }
            what.Text = "Looking inside " + Path.GetFileName(root) + "...";
            var t = new Thread(() =>
            {
                string d = FolderSummary.Describe(root);
                try { BeginInvoke((Action)(() => { described[root] = d; if (cat != null && cat.IsCustom && string.Equals(cat.Roots[0], root, StringComparison.OrdinalIgnoreCase)) { what.Text = d; FitWidths(); ScrollBy(0); } })); } catch { }
            }) { IsBackground = true };
            t.Start();
        }
    }

    // The item panel docks at the right and pushes the list over, so nothing gets covered.
    // It glides open (ease-out, 260 ms) and closed (200 ms); the form is composited, so frames don't tear.
    class Drawer
    {
        readonly Control host; readonly Panel slot; public readonly DetailPanel Panel;
        readonly System.Windows.Forms.Timer anim = new System.Windows.Forms.Timer { Interval = 10 };
        readonly Stopwatch clock = new Stopwatch();
        bool opening; public bool IsOpen;
        // As wide as you made it: drag its left edge, or press the key beside Close. The list always keeps room for its rows.
        static int Narrow { get { return Theme.D(460); } }
        int Most { get { return Math.Max(Narrow, host.ClientSize.Width - Theme.D(580)); } }
        int want = Math.Max(0, PanelWidth.Read());   // as set, in 100% pixels; 0 = the usual width
        int W { get { return Math.Max(Narrow, Math.Min(Most, Theme.D(want))); } }
        readonly Grip grip = new Grip(); int from;
        bool Widest { get { return W > Narrow + Theme.D(20); } }
        void Wide(int px, bool keep)
        {
            want = px <= Narrow ? 0 : (int)Math.Round(px / Theme.S); if (keep) PanelWidth.Save(want);
            Panel.Widened(Widest, Most > Narrow + Theme.D(20)); grip.Visible = Most > Narrow + Theme.D(20);
        }
        void Set() { slot.Width = W; Lay(); }
        void Lay() { Panel.SetBounds(slot.Width - W, 0, W, slot.Height); grip.SetBounds(0, 0, Theme.D(9), slot.Height); }
        public void Toggle()
        {
            if (!IsOpen) return;
            from = slot.Width; Wide(Widest ? Narrow : Math.Min(Most, Theme.D(900)), true);
            opening = true; Lay(); clock.Restart(); anim.Start();
        }

        public Drawer(Control host)
        {
            this.host = host;
            slot = new DoubleBufferedPanel { Dock = DockStyle.Right, Width = 0, BackColor = Theme.Pane };
            Panel = new DetailPanel();
            slot.Controls.Add(Panel);
            host.Controls.Add(slot);   // added after the list, so it docks first and the list fills what's left
            slot.Controls.Add(grip); grip.BringToFront();
            slot.Resize += (s, e) => Lay();
            host.Resize += (s, e) => { if (IsOpen && !anim.Enabled) Set(); Panel.Widened(Widest, grip.Visible = Most > Narrow + Theme.D(20)); };
            Panel.WidenRequested += (s, e) => Toggle();
            grip.DoubleClick += (s, e) => Toggle();
            grip.Moved += (s, e) => { if (!IsOpen || anim.Enabled) return; int x = ((MouseEventArgs)e).X; Wide(Math.Max(Narrow, Math.Min(Most, slot.Width - x + grip.Held)), false); Set(); host.Update(); };
            grip.Dropped += (s, e) => PanelWidth.Save(want);
            anim.Tick += (s, e) =>
            {
                double t = Math.Min(1, clock.ElapsedMilliseconds / (opening ? 260.0 : 200.0));
                double k = opening ? 1 - Math.Pow(1 - t, 3) : t * t * t;   // decelerate in, accelerate out
                slot.Width = (int)Math.Round(opening ? from + (W - from) * k : W * (1 - k));
                host.Update();
                if (t >= 1) { anim.Stop(); if (!opening) slot.Width = 0; }
            };
        }

        public void Open(Category c, bool instant = false)
        {
            Panel.ShowCategory(c);
            if (IsOpen) return;
            IsOpen = true; opening = true; from = 0; Panel.Widened(Widest, grip.Visible = Most > Narrow + Theme.D(20));
            if (instant) { slot.Width = W; return; }
            clock.Restart(); anim.Start();
        }

        public void Close()
        {
            if (!IsOpen) return;
            IsOpen = false; opening = false;
            clock.Restart(); anim.Start();
        }
    }

    // The panel's left edge: drag it to make the panel wider or narrower.
    class Grip : Control
    {
        public event EventHandler Moved, Dropped; public int Held; bool hover, held;
        public Grip()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw | ControlStyles.StandardClick | ControlStyles.StandardDoubleClick, true);
            Cursor = Cursors.SizeWE; BackColor = Theme.Pane; AccessibleName = "Drag to resize the panel";
        }
        protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); }
        protected override void OnMouseLeave(EventArgs e) { hover = false; Invalidate(); }
        protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left) { Held = e.X; held = true; } base.OnMouseDown(e); }
        protected override void OnMouseMove(MouseEventArgs e) { if (held && Moved != null) Moved(this, e); }
        protected override void OnMouseUp(MouseEventArgs e) { if (held && Dropped != null) Dropped(this, e); held = false; Invalidate(); base.OnMouseUp(e); }
        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics; g.Clear(Theme.Pane);
            using (var pen = new Pen(hover || Capture ? Theme.Ink : Theme.Line)) g.DrawLine(pen, 0, 0, 0, Height);
            // two short strokes halfway down: something to hold
            using (var pen = new Pen(hover || Capture ? Theme.Ink : Theme.Soft, Math.Max(1, Theme.S)))
                foreach (float x in new[] { 4f, 7f }) g.DrawLine(pen, x * Theme.S, Height / 2f - 11 * Theme.S, x * Theme.S, Height / 2f + 11 * Theme.S);
        }
    }

    static class PanelWidth
    {
        static string File_ { get { return System.IO.Path.Combine(Engine.AppDir, "panel-width.txt"); } }
        public static int Read() { int v; try { return int.TryParse(System.IO.File.ReadAllText(File_).Trim(), out v) && v < 10000 ? v : 0; } catch { return 0; } }
        public static void Save(int v) { try { System.IO.Directory.CreateDirectory(Engine.AppDir); System.IO.File.WriteAllText(File_, v.ToString()); } catch { } }
    }

    class MainForm : Form
    {
        List<Category> cats;
        CategoryList list; TierBar tiers; DisplayPanel disp; Drawer drawer; Panel body;
        Key cleanKey, finderKey, protectKey, resetKey; Label status;
        bool cleaning;   // a clean is running in its window
        ProgressForm running;
        readonly object qLock = new object();
        readonly Queue<Category> scanQueue = new Queue<Category>();
        bool workerRunning;
        readonly System.Windows.Forms.Timer ageDebounce = new System.Windows.Forms.Timer { Interval = 600 };
        readonly HashSet<Category> pendingAge = new HashSet<Category>();   // ages just changed: Clean waits for the new sizes
        public int GuideAt = -1;   // test hook: open the guide at this step, then snapshot
        ThemeSwitch topKeys; GuideOverlay guide; bool testRun, askShown, guideSeenAtStart = GuideOverlay.Seen;   // test runs never open the guide by themselves
        public int TestAge = -1;   // test hook: the opened item's age, in minutes (not saved)
        public Control CleanKeyForTest { get { return cleanKey; } }
        public int Settle; public string TestInto, TestPart, SnapshotPath, OpenPanelFor, FramesDir, KeepPlaceOut; public List<string> PickPaths;   // test hook: picks in the opened item

        // Composited painting: the whole window is drawn off-screen first, so the sliding panel never tears.
        protected override CreateParams CreateParams { get { var cp = base.CreateParams; cp.ExStyle |= 0x02000000; return cp; } }

        public MainForm()
        {
            Theme.Window(this, "Space Hunter", 1200, 820);
            MinimumSize = SizeFromClientSize(Theme.Fit(940, 600));
            StartPosition = FormStartPosition.CenterScreen; KeyPreview = true;

            disp = new DisplayPanel();
            disp.Compact = ClientSize.Height / Theme.S < 760;   // short screens (e.g. 150% on a laptop): a slimmer display
            disp.Slim = ClientSize.Height / Theme.S < 680;
            disp.Dock = DockStyle.Top; disp.Height = Theme.D(disp.DesignHeight);
            var top = new Panel { Dock = DockStyle.Top, Height = Theme.D(disp.DesignHeight + 8 + 32 + 64), Padding = Theme.Pad(18, 8, 18, 0), BackColor = Theme.Chassis };
            var strip = new Panel { Dock = DockStyle.Top, Height = Theme.D(32), BackColor = Theme.Chassis };
            topKeys = new ThemeSwitch { Dock = DockStyle.Right, Width = Theme.D(ThemeSwitch.DesignWidth) };
            strip.Controls.Add(topKeys);
            topKeys.GuideClicked += (s, e) => StartGuide(0);
            var keys = new Panel { Dock = DockStyle.Bottom, Height = Theme.D(64), BackColor = Theme.Chassis };
            finderKey = new Key("storage map") { Accent = true }; protectKey = new Key("protected folders"); resetKey = new Key("back to recommended");
            cleanKey = new Key("clean", true);
            cleanKey.Font = Theme.Semi(11.5f); cleanKey.Height = Theme.D(46); cleanKey.MinimumSize = Theme.D(240, 46); cleanKey.FitWidth();
            keys.Controls.AddRange(new Control[] { finderKey, protectKey, resetKey, cleanKey });
            keys.Resize += (s, e) => PlaceKeys(keys);
            Action room = () =>   // on a short window the switch sits beside Storage map, if the row has space for it
            {
                bool up = disp.Slim && keys.Width > finderKey.Width + Theme.D(ThemeSwitch.ShortWidth) + protectKey.Width + resetKey.Width + cleanKey.Width + Theme.D(70);
                if (up == (topKeys.Parent == keys)) return;
                topKeys.Dock = up ? DockStyle.None : DockStyle.Right; topKeys.Parent = up ? (Control)keys : strip; topKeys.Size = Theme.D(up ? ThemeSwitch.ShortWidth : ThemeSwitch.DesignWidth, up ? 26 : 32); strip.Visible = !up;
                top.Height = Theme.D(disp.DesignHeight + 8 + (up ? 0 : 32) + 64); PlaceKeys(keys);
            };
            // never from inside a layout pass: Windows would finish it with the old heights and cut the buttons off
            Action settle = () =>
            {
                room(); disp.Height = Theme.D(disp.DesignHeight); top.Height = Theme.D(disp.DesignHeight + 8 + (topKeys.Parent == keys ? 0 : 32) + 64);
                top.PerformLayout(); PlaceKeys(keys);
            };
            settleTop = settle;
            keys.Resize += (s, e) => { if (IsHandleCreated && !IsDisposed) try { BeginInvoke(settle); } catch { } };
            Load += (s, e) => settle();
            top.Controls.Add(keys); top.Controls.Add(disp); top.Controls.Add(strip);
            // System follows Windows: when Windows switches between light and dark, so does Space Hunter
            Microsoft.Win32.UserPreferenceChangedEventHandler follow = (s, e) => { if (Theme.Chosen == Theme.Mode.System) try { BeginInvoke((Action)Theme.Apply); } catch { } };
            Microsoft.Win32.SystemEvents.UserPreferenceChanged += follow;
            FormClosed += (s, e) => Microsoft.Win32.SystemEvents.UserPreferenceChanged -= follow;

            body = new Panel { Dock = DockStyle.Fill, BackColor = Theme.Chassis };
            tiers = new TierBar { Dock = DockStyle.Top, Height = Theme.D(disp.Compact ? 88 : 100) };
            list = new CategoryList { Dock = DockStyle.Fill };
            var listHost = new Panel { Dock = DockStyle.Fill, BackColor = Theme.Chassis };
            listHost.Controls.Add(list);
            body.Controls.Add(listHost); body.Controls.Add(tiers);
            drawer = new Drawer(listHost);

            status = new Label { Dock = DockStyle.Bottom, Height = Theme.D(34), Padding = Theme.Pad(20, 10, 0, 0), ForeColor = Theme.Muted, Font = Theme.Sans(9f), BackColor = Theme.Chassis, UseMnemonic = false };
            // which version this is, always visible (bottom right)
            var ver = new Label { Text = "Space Hunter " + AppVersion.Text, Dock = DockStyle.Right, AutoSize = false, Width = Theme.D(170), Padding = new Padding(0, Theme.D(9.8f), Theme.D(12.8f), 0),   // on the status line's baseline, ending on the display's right edge
                                  TextAlign = ContentAlignment.TopRight, ForeColor = Theme.Soft, Font = Theme.Sans(8.5f), BackColor = Theme.Chassis, UseMnemonic = false, Cursor = Stats.Enabled ? Cursors.Hand : Cursors.Default };
            ver.Click += (s, e) => { if (!updateBar.Visible || askMode) ShowAsk(); };   // change your answer about the public totals
            status.Controls.Add(ver);
            divider = new Panel { Dock = DockStyle.Bottom, Height = Math.Max(1, Theme.D(1)), BackColor = Theme.Line };
            BuildUpdateBar();
            Controls.Add(body); Controls.Add(top); Controls.Add(updateBar); Controls.Add(divider); Controls.Add(status);

            Load_();
            tiers.Changed += (s, e) => { list.Tier = tiers.Current; list.Relayout(); if (drawer.IsOpen && list.Selected != null) drawer.Open(list.Selected); else drawer.Close(); list.OpenItem = drawer.IsOpen ? drawer.Panel.Current : null; };
            list.SelectionChanged += (s, e) => { if (drawer.IsOpen && list.Selected != null) { drawer.Open(list.Selected); list.OpenItem = list.Selected; } };
            disp.RiskClicked += Reveal;
            disp.MoreClicked += (s, e) => ShowSection(MostUnticked());
            list.MoreRequested += (s, e) => { if (!drawer.IsOpen) return; drawer.Panel.ToggleMore(); list.MoreOpen = drawer.Panel.More; list.Invalidate(); };
            list.PanelRequested += (s, e) => { var c = (Category)s; if (drawer.IsOpen && drawer.Panel.Current == c) drawer.Close(); else drawer.Open(c); list.OpenItem = drawer.IsOpen ? drawer.Panel.Current : null; list.Invalidate(); };
            list.CheckedChanged += (s, e) => { Settings.Save(cats); if (drawer.IsOpen && drawer.Panel.Current != null) drawer.Panel.ShowCategory(drawer.Panel.Current, true); Refresh_(); };   // an open panel shows the same ticks
            tiers.TickAll += (lvl, on) =>
            {
                foreach (var c in CategoryList.ForAll(cats.Where(x => x.Level == lvl && x.Refused == null && (x.Blocked || x.Bytes > 0 || x.Files > 0)), on)) { c.Checked = on; c.Picks.Clear(); }
                Settings.Save(cats); list.Invalidate(); Refresh_();
                if (drawer.IsOpen && drawer.Panel.Current != null) drawer.Panel.ShowCategory(drawer.Panel.Current, true);
            };
            drawer.Panel.CloseRequested += (s, e) => { drawer.Close(); list.OpenItem = null; list.Invalidate(); };
            drawer.Panel.AgeChanged += (s, e) => { pendingAge.Add((Category)s); Settings.Save(cats); Refresh_(); ageDebounce.Stop(); ageDebounce.Start(); };
            drawer.Panel.BinChanged += (s, e) => { ReadDisk(); Enqueue(cats); };
            drawer.Panel.KeepChanged += (s, e) => Enqueue(new[] { (Category)s });
            drawer.Panel.TickChanged += (s, e) => { var c = (Category)s; Settings.Save(cats); c.PickBytes = -1; list.Invalidate(); Refresh_(); Enqueue(new[] { c }); };
            drawer.Panel.RemoveFromHome += (s, e) => { var c = (Category)s; foreach (var r in c.Roots) Custom.Remove(r); drawer.Close(); list.OpenItem = null; Load_(); Enqueue(cats); status.Text = "Removed from the cleanup list: " + c.Name; };
            ageDebounce.Tick += (s, e) => { ageDebounce.Stop(); var now = pendingAge.ToList(); pendingAge.Clear(); Enqueue(now); Refresh_(); };
            cleanKey.Click += (s, e) =>
            {
                if (running != null) { if (running.WindowState == FormWindowState.Minimized) running.WindowState = FormWindowState.Normal; running.Activate(); return; }
                Clean();
            };
            finderKey.Click += (s, e) =>
            {
                using (var f = new FinderForm(cats))
                {
                    f.ShowDialog(this);
                    if (f.Added) { drawer.Close(); list.OpenItem = null; Load_(); tiers.Current = Level.Caution; list.Tier = Level.Caution; list.Relayout(); Enqueue(cats); status.Text = "Cleanup list updated. Folders you added are in Deep clean, unticked."; }
                }
            };
            protectKey.Click += (s, e) =>
            {
                using (var pf = new ProtectForm())
                {
                    pf.ShowDialog(this);
                    if (pf.Changed) { if (drawer.IsOpen && drawer.Panel.Current != null) drawer.Panel.ShowCategory(drawer.Panel.Current); Enqueue(cats); }
                }
            };
            resetKey.Click += (s, e) => ResetAll();
            FormClosing += (s, e) =>
            {
                if (!cleaning) return;
                e.Cancel = true;   // closing now would cut a clean off halfway
                status.Text = "Cleaning is still running. Press Stop in its window first, or wait for it to finish.";
                foreach (Form f in OwnedForms) if (f is ProgressForm) f.Activate();
            };
            KeyDown += (s, e) => { if (e.KeyCode == Keys.Escape && guide == null && drawer.IsOpen) { drawer.Close(); list.OpenItem = null; list.Invalidate(); e.Handled = true; } };
            Shown += (s, e) =>
            {
                if (PickPaths != null && OpenPanelFor != null) { var pc = cats.FirstOrDefault(x => x.Id == OpenPanelFor); if (pc != null) { if (!PickPaths.All(p => pc.Stays(p, true))) pc.Checked = false; foreach (var pp in PickPaths) pc.Picks.Add(pp); } }
                testRun = SnapshotPath != null || FramesDir != null || KeepPlaceOut != null || GuideAt >= 0;
                list.Focus(); Enqueue(cats);
                if (SnapshotPath == null && FramesDir == null)   // one quiet check for a newer version; offline = nothing happens
                    new Thread(() => { var r = Updater.Check(); if (r != null) try { BeginInvoke((Action)(() => ShowUpdate(r))); } catch { } }) { IsBackground = true }.Start();
            };
            ReadDisk();
        }

        // The first-run guide: the window dims, a lit cut-out sits on each real part in turn. "?" replays it.
        RectangleF Part(Control c, int extraH = 0)
        {
            var p = PointToClient(c.Parent.PointToScreen(c.Location));
            return new RectangleF(p.X / Theme.S, p.Y / Theme.S, c.Width / Theme.S, (c.Height + extraH) / Theme.S);
        }
        void StartGuide(int at)
        {
            if (guide != null) return;
            if (drawer.IsOpen) { drawer.Close(); list.OpenItem = null; list.Invalidate(); }
            Refresh();   // paint everything first: the dimmed backdrop is a picture of this window
            Func<RectangleF> rail = () => { var r = Part(tiers); return new RectangleF(r.X + 8, r.Y, r.Width - 16, r.Height); };
            Func<RectangleF> rows = () => { var lp = Part(list); float hh = list.HeaderH; return new RectangleF(lp.X + 8, lp.Y + hh, lp.Width - 16, Math.Min(lp.Height - hh, 3 * 54)); };
            Action openFirst = () =>
            {
                var first = cats.Where(c => c.Level == tiers.Current && (c.Bytes > 0 || c.Files > 0)).OrderByDescending(c => c.Bytes).FirstOrDefault();
                if (first != null && (!drawer.IsOpen || drawer.Panel.Current != first)) { list.Selected = first; list.OpenItem = first; drawer.Open(first, true); list.Invalidate(); Refresh(); }
            };
            Action closePanel = () => { if (drawer.IsOpen) { drawer.Close(); list.OpenItem = null; list.Invalidate(); Refresh(); } };
            var steps = new List<GuideStep>
            {
                new GuideStep { Get = () => Part(disp), Title = "This is what you can free",
                    Body = "The big number is what's ticked right now. Each bar is one of your disks: orange is ticked, hatched is what you could still free. Beside it, the space you have now and after cleaning." },
                new GuideStep { Get = rail, Enter = closePanel, Title = "Three sections, by how careful to be",
                    Body = "Quick clean is safe and ticked for you. Big caches come back when they're needed. Deep clean may include your work. The small box ticks or unticks a whole section." },
                new GuideStep { Get = rows, Enter = closePanel, Title = "Each row is one thing to clean",
                    Body = "Tick a row to include it. Click the row itself to see what it is. Deep clean goes to the Recycle Bin, so its space comes back when you empty the bin. \u201cHeld back\u201d means recent, or not surely finished with: open the row to tick it yourself." },
                new GuideStep { Get = () => Part(drawer.Panel), Enter = openFirst, Title = "What's in it, right beside it",
                    Body = "The row you open says what it is and whether you'd miss it. Here are its files: untick what should stay, or tick just a few to clean only those. Click a folder to look inside. The age at the top decides how old files must be." },
                new GuideStep { Get = () => Part(finderKey), Enter = closePanel, Title = "See what fills your disk",
                    Body = "Storage map shows every folder by size, on any drive. Nothing there deletes anything; you can add a folder to your cleanup list." },
                new GuideStep { Get = () => { var a = Part(protectKey); var b = Part(resetKey); return RectangleF.Union(a, b); }, Title = "Protect folders, or start over",
                    Body = "Protected folders are never cleaned, whatever is ticked; your own files already are. Back to recommended ticks only Quick clean again." },
                new GuideStep { Get = () => Part(cleanKey), Title = "Clean always asks first",
                    Body = "You see the list of what goes and choose Permanently delete or Recycle Bin. When it's done, a ring shows the space you got back." },
                new GuideStep { Get = () => { var r = Part(topKeys); var b = topKeys.Bounds_; return new RectangleF(r.X + b.X, r.Y + b.Y, b.Width, b.Height); },
                    Title = "Your look, and this guide",
                    Body = "Light, dark or your computer's setting. The ? key shows this guide again whenever you want." },
            };
            guide = new GuideOverlay(this, steps, at);
            guide.Closed += () => { var g = guide; guide = null; Controls.Remove(g); g.Dispose(); list.Focus(); };
            Controls.Add(guide); guide.BringToFront(); guide.Focus();
        }

        // (Re)build the item list, e.g. after a folder is added to or removed from the cleanup list.
        void Load_()
        {
            // Deep clean ticks aren't saved, so they're carried over when the list is only being rebuilt
            var ticked = new HashSet<string>(cats == null ? new string[0] : cats.Where(c => c.Checked && !c.Remembered).Select(c => c.Id));
            cats = Engine.Build(); Category.Listed = cats;
            foreach (var c in cats) if (ticked.Contains(c.Id) && c.Refused == null) c.Checked = true;
            tiers.Cats = cats;
            list.Tier = tiers.Current;
            list.SetItems(cats);
        }

        // Back to the defaults: only "Quick clean" ticked, default ages. Protected folders stay protected.
        void ResetAll()
        {
            foreach (var c in cats) c.ResetToDefault();
            Settings.Save(cats);
            if (drawer.IsOpen && drawer.Panel.Current != null) drawer.Panel.ShowCategory(drawer.Panel.Current);
            Enqueue(cats);
            status.Text = "Back to recommended: only Quick clean ticked, the usual ages. Protected folders stay protected.";
        }

        void PlaceKeys(Control keys)
        {
            // The Storage map is a tool of its own, alone at the left. The cleaning keys sit together at the right:
            // protected folders and back to recommended lead into the one big Clean key.
            // the row spans the display above it exactly: Storage map on its left edge, Clean ending on its right edge,
            // and Clean centred on the other keys' centre
            int y = Theme.D(14);
            cleanKey.Location = new Point(keys.Width - cleanKey.Width, y + (resetKey.Height - cleanKey.Height) / 2);
            finderKey.Location = new Point(0, y);
            if (topKeys.Parent == keys) topKeys.Location = new Point(finderKey.Right + Theme.D(14), y + (resetKey.Height - topKeys.Height) / 2);
            int x = cleanKey.Left - Theme.D(12);
            foreach (var k in new[] { resetKey, protectKey }) { x -= k.Width; k.Location = new Point(x, y); x -= Theme.D(8); }
        }

        Action settleTop; public int TestDisks;   // test hook: this many disks, the extra ones made up
        List<DriveChoice> drives = new List<DriveChoice>(); int driveRead;
        // The other disks are read off to the side: one that's asleep takes seconds to wake.
        void ReadDrives()
        {
            int my = ++driveRead;
            new Thread(() =>
            {
                List<DriveChoice> got; try { got = DriveChoice.All(); } catch { return; }
                if (TestDisks > 1) for (int i = 1; i < TestDisks; i++) got.Add(new DriveChoice { Root = (char)('C' + i) + ":\\", Letter = (char)('C' + i) + ":", Name = "Example", Total = 1000204886016L / i, Free = 657129996288L / i / i });
                try { BeginInvoke((Action)(() => { if (my != driveRead) return; drives = got; Refresh_(); })); } catch { }
            }) { IsBackground = true }.Start();
        }

        // A line for each disk: Windows' first, then by letter. Past six, the ones that matter most and the rest together.
        void PutDisks(bool busy)
        {
            int win = Disks.At(Engine.W); var all = new List<DiskLine>();
            Func<int, long> ticked = i => cats.Sum(c => c.CleanOn(i)), un = i => cats.Where(c => !c.Included && !c.Safe && c.Kind != Kind.RecycleBin).Sum(c => c.On[i]), bin = i => cats.Sum(c => c.BinOn(i));
            foreach (var d in drives)
            {
                int at = Disks.At(d.Root); var l = new DiskLine { At = at, Letter = d.Letter, Free = d.Free, Total = d.Total, Ticked = ticked(at), Unticked = un(at), Bin = bin(at) };
                if (at == win || !d.Removable || l.Ticked + l.Unticked > 0) all.Add(l);   // a USB stick only when something on it is listed
            }
            if (!all.Any(l => l.At == win)) all.Add(new DiskLine { At = win, Letter = (char)('A' + win) + ":", Free = disp.Free, Total = diskTotal, Ticked = ticked(win), Unticked = un(win), Bin = bin(win) });
            for (int i = 0; i < Disks.Count; i++) if (!all.Any(l => l.At == i) && ticked(i) + un(i) > 0) all.Add(new DiskLine { At = i, Letter = i == Disks.Elsewhere ? null : (char)('A' + i) + ":", Ticked = ticked(i), Unticked = un(i) });
            all = all.OrderBy(l => l.At == win ? -1 : l.At).ToList();
            int most = disp.Slim ? 5 : 6;   // the panel grows a line for each disk; only past this do the rest share one
            if (all.Count > most)
            {
                var keep = (busy ? all.Skip(1) : all.Skip(1).OrderByDescending(l => l.Ticked).ThenByDescending(l => l.Unticked)).Take(most - 2).ToList();
                var rest = all.Skip(1).Where(l => !keep.Contains(l)).ToList();
                all = all.Where(l => !rest.Contains(l)).Concat(new[] { new DiskLine { At = -1, More = rest.Count, Ticked = rest.Sum(l => l.Ticked), Unticked = rest.Sum(l => l.Unticked) } }).ToList();
            }
            bool other = all.Count != disp.Lines.Count; disp.Lines = all;
            if (other && settleTop != null && IsHandleCreated) settleTop();
        }
        long diskTotal;
        public List<DiskLine> DiskLines { get { return disp.Lines; } }   // for the tests

        // From the top panel: its section, its row and its files
        void Reveal(Category c)
        {
            tiers.Current = c.Level; list.Tier = c.Level; list.Relayout();
            list.Selected = c; drawer.Open(c, true); list.OpenItem = c; tiers.Invalidate(); list.Invalidate();
        }

        // The section with the most you haven't ticked, its biggest first: nothing is ticked by going there.
        Level MostUnticked()
        {
            Func<Level, long> un = l => cats.Where(c => c.Level == l && !c.Included && c.Kind != Kind.RecycleBin).Sum(c => c.Bytes);
            return un(Level.Caution) > un(Level.Review) ? Level.Caution : Level.Review;
        }
        void ShowSection(Level l)
        {
            tiers.Current = l; list.Tier = l; list.Relayout(); drawer.Close(); list.OpenItem = null; tiers.Invalidate(); list.Invalidate();
        }

        // You closed the program that held some files and came back: measured again, so the figure is right without a click.
        DateTime lookedAt = DateTime.MinValue;
        protected override void OnActivated(EventArgs e)
        {
            base.OnActivated(e);
            if (cleaning || (DateTime.Now - lookedAt).TotalSeconds < 3) return;
            lookedAt = DateTime.Now; var held = cats.Where(c => c.Scanned && c.Busy >= 1 << 20).ToList(); if (held.Count == 0) return;
            System.Threading.ThreadPool.QueueUserWorkItem(_ =>
            {
                var free = held.Where(c => c.BusyPaths.ToList().Any(p => { try { return !Engine.InUse(p); } catch { return false; } })).ToList();
                if (free.Count > 0) Ui(() => { if (!cleaning) Enqueue(free); });
            });
        }

        void ReadDisk()
        {
            try { var d = new DriveInfo(Path.GetPathRoot(Engine.W)); disp.Free = d.AvailableFreeSpace; diskTotal = d.TotalSize; } catch { }
            int cl; disp.FreedAll = History.FreedAllTime(out cl);
            if (IsHandleCreated) ReadDrives();
        }

        void Refresh_()
        {
            bool busy; lock (qLock) busy = workerRunning || pendingAge.Count > 0;
            disp.Selected = cats.Where(c => c.Included).Sum(c => c.CleanBytes);
            disp.OnlySafe = !cats.Any(c => c.Included && !c.Safe && (c.Bytes > 0 || c.Files > 0) || c.PicksGo && c.Work);
            var risks = cats.Where(c => c.Included && !c.Safe && (c.Bytes > 0 || c.Files > 0)).OrderByDescending(c => c.CleanBytes).ToList();
            disp.Risk = risks.FirstOrDefault(); disp.MoreRisks = Math.Max(0, risks.Count - 1);
            disp.ReviewUnticked = cats.Where(c => !c.Included && !c.Safe && c.Kind != Kind.RecycleBin).Sum(c => c.Bytes);
            disp.HeldBack = cats.Sum(c => Math.Max(0, c.HeldBack - (c.PicksGo ? Math.Max(0, c.PickBytes) : 0)));   // what you ticked of it isn't held any more
            disp.ScanDone = cats.Count(c => c.Scanned); disp.ScanTotal = cats.Count;
            disp.SetScanning(busy); PutDisks(busy);
            disp.Invalidate(); tiers.Invalidate(); list.Invalidate();
            cleanKey.Text = cleaning ? "show cleaning" : busy ? "scanning …" : CleanWords(disp.Selected, cats.Sum(c => c.On.Select((z, i) => c.BinOn(i)).Sum()));   // the key you're waiting for says why
            cleanKey.Busy = busy && !cleaning; if (cats.Count > 0) cleanKey.Progress = cats.Count(c => c.Scanned) / (float)cats.Count;
            cleanKey.Enabled = cleaning || !busy && cats.Any(c => c.Checked && (c.Blocked || c.Scanned && (c.Bytes > 0 || c.Files > 0)) || c.PicksGo);
            resetKey.Enabled = !cleaning;   // ticks and ages stay as they were until the clean is done
            PlaceKeys(cleanKey.Parent);
        }

        // ---- updates: a card at the bottom, in place of the status line, when GitHub has a newer version ----
        Panel updateBar, divider; Label updateText, updateSub; Key updateKey, laterKey, newsKey; Release pending;
        bool askMode;   // the card is asking about the public totals, not offering an update

        // Asked once (after the first-run guide, on a later launch), and again only when you click the version number.
        public void ShowAsk()
        {
            if (!Stats.Enabled) return;
            askMode = true; bool on = Stats.On;
            updateText.Text = on ? "You're counted in Space Hunter's public totals" : "Count yourself in Space Hunter's public totals?";
            updateSub.Text = "Shares only how much you've freed and your version. Never file names or what was cleaned.";
            updateKey.Text = on ? "keep counting me" : "count me in"; laterKey.Text = on ? "stop" : "no thanks"; newsKey.Text = "what's sent";
            updateKey.Enabled = laterKey.Enabled = newsKey.Enabled = true;
            status.Visible = divider.Visible = false; updateBar.Visible = true; LayoutBar(); updateBar.Invalidate();
        }
        void EndAsk(bool on)
        {
            Stats.Set(on); if (on) Stats.MaybeSend(true);
            askMode = false; updateKey.Text = "update & relaunch"; laterKey.Text = "later"; newsKey.Text = "what's new";
            HideUpdate();
            status.Text = on ? "Thanks: you're counted in the public totals. Click the version number to change it." : "Not counted. Click the version number at the bottom right if you change your mind.";
        }

        void BuildUpdateBar()
        {
            updateBar = new Panel { Dock = DockStyle.Bottom, Height = Theme.D(84), BackColor = Theme.Chassis, Visible = false };
            updateBar.Paint += (s, e) =>
            {
                var g = e.Graphics; Theme.Hq(g); float S = Theme.S;
                var card = new RectangleF(18 * S, 8 * S, updateBar.Width - 36 * S, updateBar.Height - 18 * S);
                using (var p = Theme.Round(card, 7 * S)) using (var b = new SolidBrush(Theme.Screen)) g.FillPath(b, p);
                using (var b = new SolidBrush(Theme.Orange)) g.FillEllipse(b, card.X + 20 * S, card.Y + card.Height / 2 - 5 * S, 10 * S, 10 * S);
            };
            updateBar.Resize += (s, e) => updateBar.Invalidate();
            updateText = new Label { AutoSize = false, Font = Theme.Semi(11f), ForeColor = Theme.DisplayInk, TextAlign = ContentAlignment.BottomLeft, UseMnemonic = false, BackColor = Theme.Screen, AutoEllipsis = true };
            updateSub = new Label { AutoSize = false, Font = Theme.Sans(9f), ForeColor = Theme.DisplayMuted, TextAlign = ContentAlignment.TopLeft, UseMnemonic = false, BackColor = Theme.Screen, AutoEllipsis = true };
            updateKey = new Key("update & relaunch"); laterKey = new Key("later"); newsKey = new Key("what's new");
            updateBar.Controls.Add(updateText); updateBar.Controls.Add(updateSub); updateBar.Controls.Add(newsKey); updateBar.Controls.Add(laterKey); updateBar.Controls.Add(updateKey);
            updateBar.Resize += (s, e) => LayoutBar();
            laterKey.Click += (s, e) => { if (askMode) EndAsk(false); else HideUpdate(); };
            newsKey.Click += (s, e) => { if (askMode) { try { Process.Start(Stats.Explained); } catch { } } else if (pending != null && pending.Page != null) try { Process.Start(pending.Page); } catch { } };
            updateKey.Click += (s, e) =>
            {
                if (askMode) { EndAsk(true); return; }
                if (pending == null) return;
                if (cleaning) { updateSub.Text = "A clean is running. Update once it's done."; return; }   // never two copies at once
                updateKey.Enabled = laterKey.Enabled = newsKey.Enabled = false;
                var r = pending;
                new Thread(() =>
                {
                    string why = Updater.Install(r, msg => Ui((Action)(() => updateSub.Text = msg)));
                    BeginInvoke((Action)(() =>
                    {
                        if (why == null) { Close(); return; }   // the new version is starting
                        updateSub.Text = why; laterKey.Enabled = newsKey.Enabled = true; updateKey.Enabled = true; updateKey.Text = "try again";
                    }));
                }) { IsBackground = true }.Start();
            };
        }

        void LayoutBar()
        {
            {
                int mid = Theme.D(8) + (updateBar.Height - Theme.D(18)) / 2, gap = Theme.D(8);
                int y = mid - updateKey.Height / 2;
                updateKey.Location = new Point(updateBar.Width - updateKey.Width - Theme.D(34), y);
                laterKey.Location = new Point(updateKey.Left - laterKey.Width - gap, y);
                newsKey.Location = new Point(laterKey.Left - newsKey.Width - gap, y);
                int tx = Theme.D(18 + 44), tw = Math.Max(10, newsKey.Left - tx - Theme.D(16));
                updateText.Bounds = new Rectangle(tx, mid - Theme.D(22), tw, Theme.D(21));
                updateSub.Bounds = new Rectangle(tx, mid + Theme.D(1), tw, Theme.D(20));
            }
        }

        public void ShowUpdate(Release r)
        {
            pending = r;
            if (askMode) { askMode = false; askShown = false; updateKey.Text = "update & relaunch"; laterKey.Text = "later"; newsKey.Text = "what's new"; updateKey.Enabled = laterKey.Enabled = newsKey.Enabled = true; }
            updateText.Text = "Space Hunter " + r.Version + " is ready";
            updateSub.Text = "You have " + AppVersion.Text + ". Updating takes a few seconds and keeps your settings.";
            // the card takes the status line's place instead of stacking on top of it
            status.Visible = divider.Visible = false;
            updateBar.Visible = true;
        }

        void HideUpdate() { updateBar.Visible = false; status.Visible = divider.Visible = true; }

        void Enqueue(IEnumerable<Category> items)
        {
            if (cleaning) return;   // measured again once the clean is done
            // Safe-to-delete items first, so the ticked total and the CLEAN key are ready first;
            // a few items are measured at once (an SSD answers several folder reads in parallel)
            int start;
            lock (qLock)
            {
                foreach (var c in items.OrderBy(x => x.Level)) { c.ScanGen++; if (!scanQueue.Contains(c)) { c.Scanned = false; scanQueue.Enqueue(c); } }
                start = Math.Min(ScanWorkers - workers, scanQueue.Count);
                if (start <= 0) { list.Invalidate(); return; }
                workers += start; workerRunning = true;
            }
            Refresh_();
            for (int w = 0; w < start; w++) StartScanWorker();
        }

        const int ScanWorkers = 4;
        int _cl;
        int workers;

        void Ui(Action a) { try { BeginInvoke(a); } catch { } }   // the window may be closing

        void StartScanWorker()
        {
            var t = new Thread(() =>
            {
                while (true)
                {
                    Category c;
                    int gen;
                    lock (qLock) { if (scanQueue.Count == 0) { workers--; break; } c = scanQueue.Dequeue(); gen = c.ScanGen; }
                    Ui((Action)(() => status.Text = "Scanning  " + c.Name + " ..."));
                    var cnt = new Counter();
                    try { Engine.Process(c, false, cnt); } catch { }   // a problem in one item never closes the app
                    lock (qLock) { if (c.ScanGen != gen) continue; }   // a newer measurement of this item is on its way
                    long pf = 0, pb = -1; var pon = new long[Disks.Count];
                    if (c.Picks.Count > 0) { var pc = new Counter(); try { Engine.ProcessPicks(c, false, pc); } catch { } pf = pc.Files; pb = pc.Bytes; pon = pc.On; }   // what you picked
                    if (c.ByChat) cnt.Yours = 0;   // the names of chats that stay aren't yours to choose
                    lock (qLock) { if (c.ScanGen != gen) continue; }   // your picks changed while they were measured
                    c.Files = cnt.Files; c.Bytes = cnt.Bytes; c.PickFiles = pf; c.PickBytes = pb; c.On = cnt.On; c.PickOn = pon; c.Yours = cnt.Yours; c.Kept = cnt.Kept; c.Held = cnt.Held;
                    c.BusyBy = cnt.Busy >= 1 << 20 ? OpenFiles.Who(cnt.BusyPaths) : ""; c.BusyPaths = new HashSet<string>(cnt.BusyPaths, StringComparer.OrdinalIgnoreCase); c.Busy = cnt.Busy; c.BusySizes = cnt.BusyPaths.Distinct(StringComparer.OrdinalIgnoreCase).Select(p => { long n = 0; try { n = new FileInfo(p).Length; } catch { } return new KeyValuePair<string, long>(p, n); }).ToList();
                    if (TestDisks > 1 && c.Kind == Kind.RecycleBin) { int w = Disks.At(Engine.W); var o = new long[Disks.Count]; o[w + 1] = c.On[w]; c.On = o; }
                    c.Scanned = true;
                    Ui((Action)(() => { drawer.Panel.RefreshStats(c); Refresh_(); }));
                }
                lock (qLock) { if (workers > 0) return; workerRunning = false; }   // the last worker out finishes the scan
                Ui((Action)(() =>
                {
                    ReadDisk(); History.Record(disp.Free);
                    list.Relayout(); Refresh_();
                    status.Text = Keep.Unread ? "Your protected folders list can't be read right now, so nothing will be cleaned. Close other apps and open Space Hunter again." : History.FreedAllTime(out _cl) == 0
                        ? "Quick clean is ticked for you: press Clean, check the list, and it's done."
                        : "Scan done.  Click a row to see what it is.  Nothing is deleted until you press Clean.";
                    if (OpenPanelFor == "risk" && disp.Risk != null) Reveal(disp.Risk);   // test hook: as if the top panel's line was clicked
                    if (OpenPanelFor != null) { var oc = cats.FirstOrDefault(x => x.Id == OpenPanelFor); if (oc != null) { if (TestAge >= 0) oc.AgeMinutes = TestAge; tiers.Current = oc.Level; list.Tier = oc.Level; list.Relayout(); list.Selected = oc; drawer.Open(oc, true); list.OpenItem = oc; if (PickPaths != null || KeepPlaceOut != null || TestAge >= 0) drawer.Panel.ShowFiles();
                        if (KeepPlaceOut != null)   // test hook: a re-measure must leave the panel where it was
                        {
                            var kc = oc; var kt = new System.Windows.Forms.Timer { Interval = 1500 };
                            kt.Tick += (s9, e9) => { kt.Stop(); int before = drawer.Panel.ScrollTop; drawer.Panel.RefreshStats(kc); int after = drawer.Panel.ScrollTop;
                                File.WriteAllText(KeepPlaceOut, before + " " + after); Environment.Exit(0); };
                            kt.Start();
                        } } OpenPanelFor = null; }
                    if (GuideAt >= 0 && SnapshotPath != null)   // test hook
                    {
                        var sp = SnapshotPath; SnapshotPath = null; StartGuide(GuideAt);
                        var gt = new System.Windows.Forms.Timer { Interval = 700 };
                        gt.Tick += (s8, e8) => { gt.Stop(); Program.Snap(this, sp); Close(); };
                        gt.Start();
                    }
                    if (SnapshotPath == null && !testRun && Stats.Asked) Stats.MaybeSend(false);   // its own check: never in the guide's way
                    if (SnapshotPath != null && Settle > 0)   // test hook: give the lists time to fill
                    {
                        if (TestInto != null) drawer.Panel.TestInto(TestInto);
                        var sp = SnapshotPath; SnapshotPath = null; var wt = new System.Windows.Forms.Timer { Interval = Settle };
                        wt.Tick += (s6, e6) => { wt.Stop(); bool flip = TestPart == "tick"; if (flip) list.TestToggle(drawer.Panel.Current); else if (TestPart != null) drawer.Panel.TestOpen(TestPart); if (TestAge >= 0) drawer.Panel.ShowFiles(); Application.DoEvents(); Program.Snap(this, sp); if (flip) list.TestToggle(drawer.Panel.Current); Close(); }; wt.Start();
                    }
                    else if (SnapshotPath != null) { var sp = SnapshotPath; SnapshotPath = null; BeginInvoke((Action)(() => { Program.Snap(this, sp); Close(); })); }
                    else if (!testRun && !Stats.Asked && guideSeenAtStart && !askShown && guide == null && !cleaning && !updateBar.Visible) { askShown = true; ShowAsk(); }
                    else if (!GuideOverlay.Seen && !testRun && guide == null && !cleaning)
                    {
                        if (ActiveForm == this) StartGuide(0);
                        else { EventHandler once = null; once = (s7, e7) => { Activated -= once; if (guide == null && !cleaning && !GuideOverlay.Seen) StartGuide(0); }; Activated += once; }   // wait until you're looking at it
                    }
                }));
            });
            t.IsBackground = true; t.Start();
        }

        // What a ticked row puts in the clean: the item by its own rule, what you picked in it, or both as two entries, so
        // your own files go to the Recycle Bin while the leftovers beside them are simply deleted.
        internal static IEnumerable<Category> Parts(Category c)
        {
            if (c.Checked && (c.Blocked || c.Bytes > 0 || c.Files > 0)) { var s = c.Snapshot(); s.Picks.Clear(); yield return s; }
            if (c.PicksGo) { var s = c.Snapshot(); s.Checked = false; s.Bytes = c.PickBytes; s.Files = c.PickFiles; s.Name = c.ByChat ? Chats.PickName(c) : c.Name + " (your picks)"; yield return s; }
        }

        // what's free at once and what waits in the bin are never one figure
        static string CleanWords(long all, long bin) { return bin < 1 << 20 || all - bin < 1 << 20 ? "clean " + Engine.Fmt(all) : "clean " + Engine.Fmt(all - bin) + " + bin " + Engine.Fmt(bin); }
        bool BinBusy() { if (LastClean.Busy) status.Text = "Still working on your last clean's files. Try again in a moment."; return LastClean.Busy; }
        void Clean()
        {
            if (pendingAge.Count > 0 || BinBusy()) return;
            // the Recycle Bin item always runs first, so files moved to the bin in this clean are never emptied by it
            var originals = cats.Where(c => c.Checked && (c.Blocked || c.Bytes > 0 || c.Files > 0) || c.PicksGo).OrderBy(c => c.Kind == Kind.RecycleBin ? 0 : 1).ToList();
            if (originals.Count == 0) return;
            // frozen copies: Reset or age changes mid-clean don't touch it; a picked item counts only what you picked
            var sel = originals.SelectMany(c => Parts(c)).ToList();
            long total = sel.Sum(c => c.Bytes);
            bool recycle, work = sel.Any(c => c.Work && !c.CantBin);
            using (var cf = new ConfirmForm(sel))
            {
                if (cf.ShowDialog(this) != DialogResult.OK) return;
                recycle = cf.Recycle;
            }
            if (BinBusy()) return;   // started while you were reading
            foreach (var c in cats) if (!c.Remembered && !originals.Contains(c)) c.Checked = false;   // ticked, but nothing in it to clean now
            foreach (var c in sel) { c.Recycle = recycle && !work; c.ForGood = work && !recycle; }   // with work in it, the choice is about the work only: tools' files are simply deleted
            // the cleaning window doesn't block: you can keep looking around; Clean waits until this one is done
            cleaning = true; Refresh_();
            var pf = new ProgressForm(sel, total) { StartPosition = FormStartPosition.Manual };
            pf.Location = new Point(Left + (Width - pf.Width) / 2, Top + (Height - pf.Height) / 2);
            running = pf;
            var watch = new System.Windows.Forms.Timer { Interval = 400 };   // live progress here, even with the cleaning window minimised
            watch.Tick += (s, e) =>
            {
                if (running == null) { watch.Stop(); return; }
                status.Text = running.Done ? "Cleaning finished. Close its window to measure again."
                            : "Cleaning  ·  item " + running.ItemNow + " of " + running.ItemCount + "  ·  " + Engine.Fmt(running.FreedSoFar) + " freed" +
                              (running.BinnedSoFar > 0 ? " + " + Engine.Fmt(running.BinnedSoFar) + " to the Recycle Bin" : "") + " so far.  You can keep looking around.";
            };
            watch.Start();
            pf.FormClosed += (s, e) =>
            {
                foreach (var c in sel) c.Recycle = c.ForGood = false;
                foreach (var c in originals) { c.Picks.Clear(); c.PickBytes = -1; if (!c.Remembered) c.Checked = false; }   // picks and Deep clean ticks are for one clean
                cleaning = false; running = null; watch.Stop(); pf.Dispose();
                Frames.Forget(); ReadDisk(); Enqueue(cats);
                if (!testRun) Stats.MaybeSend(true);   // the total now includes this clean (only if you said yes)
                status.Text = "Cleaning finished. The list is being measured again.";
            };
            pf.Show(this);
            status.Text = "Cleaning in its own window. You can keep looking around here; Clean is ready again when it's done.";
        }
    }
}

namespace SpaceHunter
{
    // What an item cleans: the files and folders in its folders, each with a tick box and, at the top, a small line
    // saying which folder it comes from. Unticked ones stay; clicking a folder opens it, and Back goes up (never above
    // the item's own folders). It follows the item's rules: only installer files in Downloads, no "memory" folders.
    class InsideList : Canvas
    {
        class Entry { public int Group; public bool Busy; public string Where; public string Holds; public string Path, Name, Sub, Title; public List<Entry> Kids; public Entry Foot, Up; public int Depth; public bool Dir, Timed, Looked, Here0, Denied, Opened, All; public long OldSize; public long Size = -1; public DateTime Modified, Own, Newest = DateTime.MinValue, Oldest = DateTime.MaxValue; }   // a folder's size is -1 until measured
        int token;
        readonly List<Entry> rows = new List<Entry>();
        List<string> roots = new List<string>();
        HashSet<string> exts, exclude = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        bool topOnly;
        public string Key, Here;     // Here: null = the top, all of the item's folders at once
        Category cat;                // ticked: everything here is cleaned unless unticked; unticked: only what you tick here
        public event EventHandler TickChanged;   // picks, Select all or Clear
        int hover = -1, more;
        const int First = 8, TailH = 30;   // each group's small ones wait behind its own "Show the other 149"
        readonly HashSet<int> open = new HashSet<int>();                                                           // groups shown in full
        readonly Dictionary<int, KeyValuePair<int, long>> cut = new Dictionary<int, KeyValuePair<int, long>>();    // group: how many are hidden, and their size
        readonly Dictionary<int, RectangleF> moreBoxes = new Dictionary<int, RectangleF>();
        bool Tail(int i) { return sorted && cut.ContainsKey(rows[i].Group) && (i == rows.Count - 1 || rows[i + 1].Group != rows[i].Group); }
        public event EventHandler Changed, Resized;
        Font fName = Theme.CSans(9.75f), fSize = Theme.CSans(8.75f), fSub = Theme.CSans(8.25f), fUp = Theme.CSemi(9.5f), fHead = Theme.CSemi(8.75f);

        readonly ToolTip tip = new ToolTip { InitialDelay = 600 };
        public InsideList() { BackColor = Theme.Pane; hold.Tick += (s, e) => { if (wantSort) TrySort(); else hold.Stop(); }; Disposed += (s, e) => { tip.Dispose(); hold.Dispose(); }; }

        const float RowH = 42, HeadH = 27;   // each row says what it is; a heading opens each group
        const float BarH = 32;   // what to do here, Tick all, Untick all
        Font fDo = Theme.CBold(11f);
        RectangleF allBox, clearBox, openBox, recentBox, freeBox;
        // Every recent chat's folder at once, but for the ones in use or kept.
        List<Entry> RecentOnes { get { return every.Where(r => r.Group == 1 && r.Dir && !r.Busy && r.Timed && !Custom.IsSkipped(r.Path, Custom.Skip)).ToList(); } }

        public void Open(Category c, bool fresh = false)   // fresh: the panel was just opened, so list and sort again
        {
            bool same = Key == c.Id;
            Key = c.Id; cat = c;
            roots = Engine.ExistingRoots(c).Select(r => r.TrimEnd('\\')).ToList();
            exts = c.Extensions; topOnly = c.TopLevelOnly;
            exclude = c.Leave();
            string to = same && Here != null && roots.Any(r => Under(Here, r)) ? Here : null;
            if (!fresh && same && to == Here && rows.Count > 0) Refill(); else Go(to);
        }

        static bool Under(string p, string root) { return p.Equals(root, StringComparison.OrdinalIgnoreCase) || p.StartsWith(root + "\\", StringComparison.OrdinalIgnoreCase); }
        string RootOf(string p) { return roots.FirstOrDefault(r => Under(p, r)); }

        void List(string dir, string sub)
        {
            try
            {
                var items = new DirectoryInfo(dir).GetFileSystemInfos().Where(i => (i.Attributes & FileAttributes.ReparsePoint) == 0).ToList();
                if (!topOnly)
                    foreach (var i in items.OfType<DirectoryInfo>().Where(d => !Engine.Left(exclude, d.FullName, d.Name) && !Engine.AllElsewhere(exclude, d.FullName)).OrderBy(x => x.Name, StringComparer.CurrentCultureIgnoreCase))
                        rows.Add(new Entry { Path = i.FullName, Name = i.Name, Dir = true, Size = -1, Sub = sub, Here0 = sub != null });
                foreach (var f in items.OfType<FileInfo>().Where(f => exts == null || exts.Contains(f.Extension)).OrderByDescending(x => { try { return Engine.OnDisk(x.FullName, x.Attributes, x.Length); } catch { return 0L; } }))
                    { var t = Engine.AgeTime(f); rows.Add(new Entry { Path = f.FullName, Name = f.Name, Size = Engine.OnDisk(f.FullName, f.Attributes, f.Length), Modified = t, Newest = t, Oldest = t, Timed = true, Sub = sub }); }
            }
            catch { }
        }

        // A folder opens under its own row; its files are measured first, so they arrive in order and nothing jumps.
        void Unfold(Entry r)
        {
            r.Opened = !r.Opened; if (!r.Opened) { Flat(); return; }
            r.Kids = null; Invalidate(); int my = token;   // read afresh each time, so nothing new in it goes unseen
            new System.Threading.Thread(() =>
            {
                var kids = new List<Entry>();
                try
                {
                    foreach (var i in new DirectoryInfo(r.Path).GetFileSystemInfos().Where(i => (i.Attributes & FileAttributes.ReparsePoint) == 0))
                    {
                        var d = i as DirectoryInfo; if (d != null && (Engine.Left(exclude, d.FullName, d.Name) || Engine.AllElsewhere(exclude, d.FullName))) continue;
                        if (d == null && exts != null && !exts.Contains(i.Extension)) continue;
                        var k = new Entry { Path = i.FullName, Name = i.Name, Dir = d != null, Size = -1, Depth = r.Depth + 1, Up = r };
                        if (d == null) { k.Size = Engine.OnDisk(i.FullName, i.Attributes, ((FileInfo)i).Length); k.Modified = k.Newest = k.Oldest = Engine.AgeTime(i); k.Timed = true; }
                        else if (!MeasureDir(k, k, my)) { try { BeginInvoke((Action)(() => { r.Opened = false; if (rows.Contains(r)) Unfold(r); })); } catch { } return; }   // measured again meanwhile: start over, if it is still listed
                        if (d == null || k.Denied || k.Oldest != DateTime.MaxValue) kids.Add(k);   // empty folders add nothing here
                    }
                }
                catch { }
                try { BeginInvoke((Action)(() => { r.Kids = kids.OrderByDescending(k => k.Size).ToList(); r.Foot = new Entry { Path = r.Path, Name = "", Depth = r.Depth + 1, Foot = r }; Flat(); })); } catch { }
            }) { IsBackground = true }.Start();
        }
        List<Entry> flatTop = new List<Entry>();
        // the rows in view: each top row, then what's inside the open ones
        void Flat()
        {
            rows.Clear(); foreach (var r in flatTop) Put(r);
            hover = -1; Fit(); Invalidate(); if (Resized != null) Resized(this, EventArgs.Empty);
        }
        void Put(Entry r)
        {
            rows.Add(r); if (!r.Opened || r.Kids == null) return;
            foreach (var k in r.Kids.Take(Shown(r))) { k.Group = r.Group; Put(k); }
            r.Foot.Group = r.Group; rows.Add(r.Foot);
        }
        static int Shown(Entry r) { return r.All ? 300 : r.Kids.Count <= First + 2 ? r.Kids.Count : First; }
        static bool IsFoot(Entry r) { return r.Foot != null && r.Name.Length == 0; }
        static float Ind(Entry r) { return Math.Min(r.Depth, 5) * 20; }

        public void TestGo(string dir) { if (dir.StartsWith("fold:")) { var d = rows.Where(r => r.Dir).Skip(int.Parse(dir.Substring(5))).FirstOrDefault(); if (d != null) Unfold(d); return; } Go(dir); }   // test hook
        void Go(string dir)
        {
            Here = dir; rows.Clear(); hover = -1; more = 0; open.Clear(); cut.Clear(); moreBoxes.Clear();
            if (dir == null) foreach (var r in roots) List(r, roots.Count > 1 ? "in " + Theme.MidPath(r, 34) : "");
            else List(dir, null);
            touched = sorted = measured = wantSort = false; empties = 0;
            var measure = rows.ToList(); every = measure; Trim();   // everything is measured, so the biggest are the ones shown
            Fit();
            Invalidate();
            // each folder's size, measured in the background and filled in as it's known
            int my = ++token;
            new System.Threading.Thread(() =>
            {
                var seen = System.Diagnostics.Stopwatch.StartNew();
                foreach (var r in measure.Where(q => q.Dir))
                {
                    if (!MeasureDir(r, r, my)) return;
                    if (seen.ElapsedMilliseconds < 120) continue;   // a folder can hold thousands: repaint now and then
                    seen.Restart(); try { BeginInvoke((Action)Invalidate); } catch { return; }
                }
                SortRows(measure, my);
            }) { IsBackground = true }.Start();
            if (Resized != null) Resized(this, EventArgs.Empty);
        }

        // an agent's folder whose chat is gone: its name is a code that starts with the day it was made
        static string Unnamed(string path)
        {
            var m = System.Text.RegularExpressions.Regex.Match(System.IO.Path.GetFileName(path), "^scratch-(\\d{4}-\\d\\d-\\d\\d)-"); DateTime d;
            return m.Success && DateTime.TryParse(m.Groups[1].Value, System.Globalization.CultureInfo.InvariantCulture, System.Globalization.DateTimeStyles.None, out d) ? "Unnamed folder, " + d.ToString("d MMM yyyy", System.Globalization.CultureInfo.InvariantCulture) : null;
        }

        bool Mine(Entry r) { return cat != null && cat.Stays(r.Path, r.Dir); }
        bool ByHand(Entry r) { return !Whole || Mine(r) || Recent(r); }
        bool Recent(Entry r) { return cat != null && cat.Sessions && AgeOf(r) == 0; }   // a recent chat's folder: yours to tick, even beside the ticked old ones
        static bool InUse(Entry r) { for (; r != null; r = r.Up) if (r.Busy) return true; return false; }   // goes only if you tick it: in an unticked item, or your own file in a ticked one
        bool Own(Entry r) { return cat != null && (cat.Stays(r.Path, r.Dir) || Whole && cat.Kind == Kind.Subfolders && !r.Dir && cat.Roots.Any(q => string.Equals(q.TrimEnd('\\'), System.IO.Path.GetDirectoryName(r.Path), StringComparison.OrdinalIgnoreCase))); }   // your own document, loose in Temp
        // 0 old enough, 1 newer or partly newer (look before ticking), 3 your own documents, 2 kept by you
        int GroupOf(Entry r)
        {
            if (r.Busy && !Custom.IsSkipped(r.Path, Custom.Skip)) return 1;   // in use: shown with the recent ones
            if (Custom.IsSkipped(r.Path, Custom.Skip) || InheritedSkip(r.Path)) return 2;
            if (Own(r)) return 3;
            int a = AgeOf(r); return a == 0 || a == 1 && !Whole ? 1 : 0;   // a hand tick takes the new files in a folder too
        }

        // Rows are put in order once they're measured, and again when the age, a tick on the whole item or a kept row changes
        // which group they belong to. Never under your pointer: that waits until it rests or leaves.
        List<Entry> every = new List<Entry>(); bool wantSort; DateTime moved = DateTime.MinValue;
        readonly System.Windows.Forms.Timer hold = new System.Windows.Forms.Timer { Interval = 250 };
        bool OverRows { get { return IsHandleCreated && Visible && RectangleToScreen(new Rectangle(0, Theme.D(BarH), Width, Math.Max(0, Height - Theme.D(BarH)))).Contains(Cursor.Position); } }
        void SortRows(List<Entry> all, int my)
        {
            try { BeginInvoke((Action)(() => { if (my != token) return; every = all; measured = true; TrySort(); })); } catch { }
        }
        bool measured;
        void TrySort()
        {
            if (!measured) return;
            if (OverRows && (touched || (DateTime.Now - moved).TotalMilliseconds < 700)) { wantSort = true; hold.Start(); Invalidate(); return; }
            wantSort = false; hold.Stop(); touched = false;
            Arrange();
        }
        void Arrange()
        {
            var full = every.Where(r => r.Denied || !(r.Dir && r.Timed && r.Oldest == DateTime.MaxValue)).ToList(); empties = every.Count - full.Count;   // empty folders are only counted
            foreach (var r in full) r.Group = GroupOf(r);
            var was = rows.ToList();
            rows.Clear(); rows.AddRange(full.OrderBy(r => r.Group == 2 ? 4 : r.Group).ThenByDescending(r => r.Size)); more = 0; sorted = true; Trim();
            if (OverRows && !was.SequenceEqual(rows)) shifted = DateTime.Now; hover = -1; Fit(); Invalidate(); if (Resized != null) Resized(this, EventArgs.Empty);
        }
        // the age or the item's own tick changed: put the rows under the right headings if any has moved
        public void Regroup() { if (sorted && every.Any(r => (r.Denied || !(r.Dir && r.Timed && r.Oldest == DateTime.MaxValue)) && r.Group != GroupOf(r))) TrySort(); }   // the ones past "+ N smaller ones" count too
        public bool Short { get { return sorted && rows.Count <= 1; } }
        DateTime shifted = DateTime.MinValue;   // rows just moved under the pointer: a click right then was meant for another row

        // A folder's size and dates, into "to". False when the list has moved on meanwhile.
        bool MeasureDir(Entry r, Entry to, int my)
        {
            int age = cat != null && cat.AgeChoice ? cat.AgeMinutes : 0; var oldCut = DateTime.Now.AddMinutes(-age);
            if (r.Here0 && cat != null && cat.Id == "scratch") { to.Title = Chats.TitleOfFolder(r.Path) ?? Unnamed(r.Path); to.Looked = true; }
            else if (cat != null && cat.Id == "hf") { string n = System.IO.Path.GetFileName(r.Path); if (n.StartsWith("models--") || n.StartsWith("datasets--")) to.Title = n.Substring(n.IndexOf("--") + 2).Replace("--", "/") + (n[0] == 'm' ? "" : " (data)"); }
            else if (r.Depth == 0 && Here == null && cat != null && cat.Sessions && cat.Id != "scratch") { string wh; to.Title = Chats.TitleOfWork(r.Path, out wh); to.Where = wh; to.Looked = true; }
            bool model = to.Title != null && cat.Id == "hf";
            var kinds = new FolderSummary.Tally();
            bool denied = false; long sum = 0, oldSum = 0; var st = new Stack<DirectoryInfo>(); st.Push(new DirectoryInfo(r.Path));
            DateTime newest = DateTime.MinValue, oldest = DateTime.MaxValue;
            DateTime own = DateTime.MinValue; try { own = Engine.AgeTime(new DirectoryInfo(r.Path)); } catch { }   // its own date: counts for a whole subfolder, or when it has no files
            while (st.Count > 0)
            {
                if (my != token) return false;
                FileSystemInfo[] items; var at = st.Pop(); try { items = at.GetFileSystemInfos(); } catch { denied = true; continue; }
                bool near = at.FullName.Length <= r.Path.Length || at.FullName.Substring(r.Path.Length + 1).IndexOf('\\') < 0;
                foreach (var i in items)
                {
                    if ((i.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                    var d = i as DirectoryInfo; if (d != null) { if (!exclude.Contains(d.FullName)) st.Push(d); continue; }
                    try { long len = Engine.OnDisk(i.FullName, i.Attributes, ((FileInfo)i).Length); sum += len; kinds.Add((FileInfo)i, len, near); var t = Engine.AgeTime(i); if (t > newest) newest = t; if (t < oldest) oldest = t; if (t < oldCut) oldSum += len; } catch { }
                }
            }
            to.Holds = model ? (System.IO.Path.GetFileName(r.Path)[0] == 'm' ? "AI model" : "Data for AI") : kinds.Say(); to.Denied = denied && oldest == DateTime.MaxValue; if (to.Denied) to.Holds = "Couldn't look inside"; to.OldSize = oldSum; to.Size = sum; to.Newest = newest; to.Oldest = oldest; to.Own = own; to.Timed = true;
            to.Busy = cat != null && cat.Sessions && r.Depth == 0 && Here == null && Chats.FolderBusy(r.Path);
            lock (tops) tops[r.Path] = newest > own ? newest : own;
            return true;
        }

        // The same list measured again (after a tick or a clean): the rows stay where they are, only their figures change.
        void Refill()
        {
            int my = ++token; var now = (measured ? rows : every).Where(r => !IsFoot(r)).ToList(); Invalidate();
            new System.Threading.Thread(() =>
            {
                var fresh = new List<Entry>(); bool gone = false; var lost = new List<Entry>();
                foreach (var r in now)
                {
                    var n = new Entry { Path = r.Path, Dir = r.Dir, Here0 = r.Here0 };
                    if (r.Dir) { if (!Directory.Exists(r.Path)) { if (r.Up != null) { lost.Add(r); fresh.Add(null); continue; } gone = true; break; } if (!MeasureDir(r, n, my)) return; }
                    else
                    {
                        var f = new FileInfo(r.Path); if (!f.Exists) { if (r.Up != null) { lost.Add(r); fresh.Add(null); continue; } gone = true; break; }
                        n.Size = Engine.OnDisk(f.FullName, f.Attributes, f.Length); n.Modified = n.Newest = n.Oldest = Engine.AgeTime(f); n.Timed = true;
                    }
                    fresh.Add(n);
                }
                try { BeginInvoke((Action)(() =>
                {
                    if (my != token) return;
                    if (gone) { Go(Here != null && !Directory.Exists(Here) ? null : Here); return; }   // something was cleaned: list it afresh
                    for (int i = 0; i < now.Count; i++) { var r = now[i]; var n = fresh[i]; if (n == null) continue; r.Size = n.Size; r.OldSize = n.OldSize; r.Modified = n.Modified; r.Newest = n.Newest; r.Oldest = n.Oldest; r.Own = n.Own; r.Timed = n.Timed; r.Holds = n.Holds; r.Denied = n.Denied; r.Title = n.Title; r.Looked = n.Looked; r.Busy = n.Busy; r.Where = n.Where; }
                    if (cat != null && cat.Sessions) foreach (var r in now) if (r.Busy) cat.Picks.Remove(r.Path);
                    foreach (var r in lost) { r.Up.Kids.Remove(r); cat.Picks.Remove(r.Path); }
                    if (lost.Count > 0) Flat();
                    if (!measured) SortRows(now, my); else Regroup();
                    Invalidate();
                })); } catch { }
            }) { IsBackground = true }.Start();
        }
        bool touched, sorted; int empties;
        void Trim()
        {
            var full = rows.ToList(); rows.Clear(); cut.Clear();
            if (!sorted) rows.AddRange(full.Take(First));
            else   // each group drops its smallest, but newer files are only cut short when they're staying anyway
                foreach (var g in full.GroupBy(r => r.Group))
                {
                    int cap = open.Contains(g.Key) ? 300 : g.Key == 0 || g.Key == 3 ? First : g.Key == 1 && Whole && !(cat != null && cat.Sessions) ? 3 : g.Key == 1 && cat != null && cat.Sessions ? 12 : 300;
                    if (g.Count() <= cap + 2) { rows.AddRange(g); continue; }   // never "Show the other 2"
                    rows.AddRange(g.Take(cap)); cut[g.Key] = new KeyValuePair<int, long>(g.Count() - cap, g.Skip(cap).Sum(r => Math.Max(0, r.Size)));
                }
            more = full.Count - rows.Count;
            flatTop = rows.ToList(); rows.Clear(); foreach (var r in flatTop) Put(r);
        }
        bool Heads(int i) { return sorted && rows.Count > 0 && (i == 0 ? (rows[0].Group == 1 && cat != null && cat.Sessions || rows[0].Group == 2) || rows.Any(q => q.Group != rows[0].Group) : rows[i].Group != rows[i - 1].Group); }   // the first row of each group carries its heading
        float TopOf(int n) { float y = Top0; for (int i = 0; i < n; i++) y += RowH + (Heads(i) ? HeadH : 0) + (Tail(i) ? TailH : 0); return y; }
        void Fit() { Height = Theme.D((int)(TopOf(rows.Count) + 30 * ((!sorted && more > 0 ? 1 : 0) + (empties > 0 ? 1 : 0) + (rows.Count == 0 ? 1 : 0)) + 4)); }

        float Top0 { get { return BarH + (Here != null ? 30 : 0); } }
        readonly Dictionary<string, DateTime> tops = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);   // a folder's newest file, once measured

        // What the age choice does to a row in a ticked item: 2 it goes, 1 some of it goes (newer files stay), 0 it stays.
        // Follows the age as you change it. Picks in an unticked item go whatever their age.
        int AgeState(Entry r) { return ByHand(r) ? 2 : AgeOf(r); }
        int AgeOf(Entry r)
        {
            if (Whole && Own(r)) return 0;   // stays, whatever its age
            int age = cat != null && cat.AgeChoice ? cat.AgeMinutes : 0;
            if (age <= 0) return 2;
            var cut = DateTime.Now.AddMinutes(-age);
            if (cat.Kind == Kind.Subfolders)   // a whole subfolder goes only when nothing in it is newer
            {
                string root = RootOf(r.Path); if (root == null) return 2;
                string rel = r.Path.Substring(root.Length).TrimStart('\\'); int cut1 = rel.IndexOf('\\');
                string top = cut1 < 0 ? r.Path : root + "\\" + rel.Substring(0, cut1);
                if (top.Equals(r.Path, StringComparison.OrdinalIgnoreCase))
                    return !r.Dir ? (r.Modified < cut ? 2 : 0) : !r.Timed ? 2 : (r.Newest > r.Own ? r.Newest : r.Own) < cut ? 2 : 0;
                DateTime t; lock (tops) if (!tops.TryGetValue(top, out t)) return 2;
                return t < cut ? 2 : 0;
            }
            if (!r.Dir) return r.Modified < cut ? 2 : 0;
            if (!r.Timed) return 2;   // not measured yet
            if (r.Oldest == DateTime.MaxValue) return r.Own < cut ? 2 : 0;   // no files in it: its own date decides
            return r.Newest < cut ? 2 : r.Oldest >= cut ? 0 : 1;
        }
        bool Whole { get { return cat == null || cat.Checked; } }
        // a folder around it is picked (so it's picked too, and can't be unpicked on its own)
        bool InheritedPick(string p) { return cat != null && cat.Picks.Any(q => p.StartsWith(q + "\\", StringComparison.OrdinalIgnoreCase)); }
        bool Locked(Entry r) { return InUse(r) || InheritedSkip(r.Path) || ByHand(r) && InheritedPick(r.Path) && !Custom.Skip.Contains(r.Path, StringComparer.OrdinalIgnoreCase); }   // one you unticked isn't locked: a click ticks it
        // Its folder is ticked and this one shouldn't go: the folder's tick becomes ticks on everything else that was listed in it.
        // Files that turn up in there later are not ticked.
        bool CanLeave(Entry r)
        {
            return !InheritedSkip(r.Path) && !Custom.IsSkipped(r.Path, Custom.Skip) && Leavable(r);
        }
        bool Leavable(Entry r)
        {
            if (!ByHand(r) || r.Up == null || InUse(r)) return false;
            int n = 0; for (var e = r; e.Up != null; e = e.Up) { n += e.Up.Kids.Count; if (cat.Picks.Contains(e.Up.Path)) return n <= 2000; }
            return false;
        }
        void Leave(Entry r)
        {
            for (var e = r; e.Up != null; e = e.Up)
            {
                foreach (var k in e.Up.Kids) if (k != e) cat.Picks.Add(k.Path);
                if (cat.Picks.Remove(e.Up.Path)) return;
            }
        }
        // only part of this folder: some ticked in it, or some kept in a ticked one
        bool Partly(Entry r)
        {
            if (!r.Dir || cat == null) return false; string at = r.Path + "\\";
            return On(r) ? Custom.Skip.Any(q => q.StartsWith(at, StringComparison.OrdinalIgnoreCase)) : ByHand(r) && cat.Picks.Any(q => q.StartsWith(at, StringComparison.OrdinalIgnoreCase));
        }
        bool On(Entry r) { string p = r.Path; if (InUse(r)) return false; return !ByHand(r) ? !(InheritedSkip(p) || Custom.IsSkipped(p, Custom.Skip)) : (cat.Picks.Contains(p) || InheritedPick(p) && cat.MayPick(p)) && !(InheritedSkip(p) || Custom.IsSkipped(p, Custom.Skip)); }
        int At(float y)
        {
            float t = Top0;
            for (int i = 0; i < rows.Count; i++) { if (Heads(i)) t += HeadH; if (y >= t && y < t + RowH) return i; t += RowH + (Tail(i) ? TailH : 0); }
            return -1;
        }
        bool InheritedSkip(string p)
        {
            string parent = System.IO.Path.GetDirectoryName(p);
            return !roots.Any(r => string.Equals(r, parent, StringComparison.OrdinalIgnoreCase)) && Custom.IsSkipped(parent, Custom.Skip);
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            moved = DateTime.Now;
            float x = X(e), y = Y(e); int h = Here != null && y >= BarH && y < BarH + 30 && !openBox.Contains(x, y) ? -2 : At(y);
            bool link = allBox.Contains(x, y) || clearBox.Contains(x, y) || openBox.Contains(x, y) || recentBox.Contains(x, y) || freeBox.Contains(x, y) || moreBoxes.Values.Any(q => q.Contains(x, y));
            if (h >= 0 && IsFoot(rows[h])) h = FootAt(rows[h], x) == 0 ? -1 : h;
            if (h != hover) tip.SetToolTip(this, h >= 0 ? rows[h].Path : null);   // where it really is
            if (h != hover || link) { hover = h; Cursor = link || h == -2 || (h >= 0 && (x < 30 + Ind(rows[h]) || rows[h].Dir || IsFoot(rows[h]))) ? Cursors.Hand : Cursors.Default; Invalidate(); }
        }
        protected override void OnMouseLeave(EventArgs e) { hover = -1; Invalidate(); }
        protected override void OnMouseClick(MouseEventArgs e)
        {
            float x = X(e), y = Y(e);
            if (cat != null && (allBox.Contains(x, y) || clearBox.Contains(x, y)))
            {
                bool all = allBox.Contains(x, y);
                // what you chose to always keep stays kept
                cat.Checked = all; cat.Picks.Clear(); Regroup();
                Invalidate(); if (TickChanged != null) TickChanged(this, EventArgs.Empty);
                return;
            }
            if (freeBox.Contains(x, y))   // everything you once unticked, ticked again
            {
                var back = every.Where(r => r.Group == 2).ToList(); Custom.Release(back.Select(r => r.Path)); foreach (var r in back) if (!r.Busy && ByHand(r) && !InheritedPick(r.Path)) cat.Picks.Add(r.Path);
                Regroup(); Invalidate(); if (TickChanged != null) TickChanged(this, EventArgs.Empty); if (Changed != null) Changed(this, EventArgs.Empty); return;
            }
            if (recentBox.Contains(x, y))
            {
                var mine = RecentOnes; bool off = mine.All(On);
                foreach (var r in mine) { cat.Picks.RemoveWhere(q => q.StartsWith(r.Path + "\\", StringComparison.OrdinalIgnoreCase)); if (off) cat.Picks.Remove(r.Path); else cat.Picks.Add(r.Path); }
                Invalidate(); if (TickChanged != null) TickChanged(this, EventArgs.Empty); return;
            }
            if (Here != null && openBox.Contains(x, y)) { try { System.Diagnostics.Process.Start("explorer.exe", "\"" + Here + "\""); } catch { } return; }
            if (Here != null && y >= BarH && y < BarH + 30)   // back: up a folder, or to the top from one of the item's own folders
            {
                Go(roots.Any(r => string.Equals(r, Here, StringComparison.OrdinalIgnoreCase)) ? null : System.IO.Path.GetDirectoryName(Here));
                return;
            }
            foreach (var q in moreBoxes) if (q.Value.Contains(x, y)) { open.Add(q.Key); Arrange(); return; }
            int i = At(y); if (i < 0 || (DateTime.Now - shifted).TotalMilliseconds < 500) return;
            var row = rows[i];
            if (IsFoot(row))
            {
                int what = FootAt(row, x);
                if (what == 1) { row.Foot.All = true; Flat(); }
                else if (what == 2) try { System.Diagnostics.Process.Start("explorer.exe", "\"" + row.Path + "\""); } catch { }
                return;
            }
            if (row.Dir && x >= 30 + Ind(row)) { Unfold(row); return; }
            touched = true;
            if (x < 30 + Ind(row))
            {
                if (Custom.Skip.Contains(row.Path, StringComparer.OrdinalIgnoreCase))   // you unticked it once: one click ticks it again
                {
                    if (InUse(row)) return;
                    Custom.SetSkipped(row.Path, false);
                    if (ByHand(row) && !InheritedPick(row.Path)) { cat.Picks.Add(row.Path); if (TickChanged != null) TickChanged(this, EventArgs.Empty); }
                    Regroup(); Invalidate(); if (Changed != null) Changed(this, EventArgs.Empty); return;
                }
                if (CanLeave(row)) { Leave(row); Invalidate(); if (TickChanged != null) TickChanged(this, EventArgs.Empty); return; }
                if (Locked(row)) return;   // the folder around it decides
                if (AgeState(row) == 0 && On(row)) return;   // the age decides: change the age above to include it
                if (!ByHand(row))   // unticking in a ticked item: always keep it
                {
                    Custom.SetSkipped(row.Path, true);
                    Invalidate(); if (Changed != null) Changed(this, EventArgs.Empty);
                    return;
                }
                // ticking in an unticked item, or your own file in a ticked one: clean just this, in the next clean
                if (!cat.Picks.Remove(row.Path))
                {
                    cat.Picks.RemoveWhere(q => q.StartsWith(row.Path + "\\", StringComparison.OrdinalIgnoreCase));   // now covered by the folder
                    cat.Picks.Add(row.Path);
                }
                Invalidate(); if (TickChanged != null) TickChanged(this, EventArgs.Empty);
                return;
            }
        }
        // a group's small ones, waiting under it
        void DrawTail(Graphics g, Entry r, ref float y, float rh)
        {
            var c = cut[r.Group]; float ty = y + rh; y += TailH;
            string size2 = c.Value < 1024 ? "under 1 KB" : Engine.Fmt(c.Value), rest = "  \u00b7  " + size2 + (!Whole ? " together" : r.Group == 0 ? ", also cleaned" : ", also staying");
            if (open.Contains(r.Group)) { using (var b = new SolidBrush(Theme.Soft)) g.DrawString("+ " + c.Key.ToString("N0") + " smaller" + rest, fSize, b, 30, ty + 7); return; }
            string t = "Show the other " + c.Key.ToString("N0"); var ms = g.MeasureString(t, fUp); moreBoxes[r.Group] = new RectangleF(30, ty, ms.Width, TailH);
            using (var b = new SolidBrush(Theme.Ink)) g.DrawString(t, fUp, b, 30, ty + 6);
            using (var pen = new Pen(Theme.Ink)) g.DrawLine(pen, 32, ty + 24, 28 + ms.Width, ty + 24);
            using (var b = new SolidBrush(Theme.Soft)) g.DrawString(rest, fSize, b, 28 + ms.Width, ty + 7);
        }
        // the line under an open folder: 1 show the rest, 2 open in Explorer
        int FootAt(Entry f, float x)
        {
            if (x > LW - 120) return 2;
            return f.Foot.Kids.Count > Shown(f.Foot) && !f.Foot.All && x >= 30 + Ind(f) && x < 190 + Ind(f) ? 1 : 0;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = Begin(e); g.Clear(Theme.Pane);
            float w = LW, y = 0, rh = RowH;
            var nowrap = new StringFormat { Trimming = StringTrimming.EllipsisCharacter, FormatFlags = StringFormatFlags.NoWrap };
            // the bar: what is picked, and Select all / Clear at the right
            {
                string state = cat == null ? "" : Whole && !cat.Plus && !(cat.Yours > 0 && cat.Bytes == 0 && cat.Files == 0) ? "Untick to always keep" : cat.Picks.Count > 0 ? cat.Picks.Count + (Whole ? " of yours ticked" : " ticked") + (cat.PickBytes >= 0 ? "  \u00b7  " + Engine.Fmt(cat.PickBytes) : "") : "Tick what to delete";
                using (var b = new SolidBrush(Theme.Ink)) g.DrawString(state, fDo, b, new RectangleF(3, 3, w - 150, 22), nowrap);
                var cs = g.MeasureString("Untick all", fUp); string allOf = cat != null && cat.Sessions && every.Any(r => r.Group == 1) ? "Tick all older" : "Tick all"; var al = g.MeasureString(allOf, fUp);
                bool some0 = cat != null && (cat.Checked || cat.Partial), all0 = cat != null && !cat.Checked && !(cat.Sessions && cat.Bytes == 0);
                clearBox = some0 ? new RectangleF(w - cs.Width - 2, 4, cs.Width + 2, 22) : RectangleF.Empty; float ax = some0 ? clearBox.X - 16 : w;
                allBox = all0 ? new RectangleF(ax - al.Width - 2, 4, al.Width + 2, 22) : RectangleF.Empty;
                using (var b = new SolidBrush(Theme.Ink)) using (var pen = new Pen(Theme.Ink))
                {
                    if (all0) { g.DrawString(allOf, fUp, b, allBox.X + 1, 6); g.DrawLine(pen, allBox.X + 2, 25, allBox.Right - 2, 25); }
                    if (some0) { g.DrawString("Untick all", fUp, b, clearBox.X + 1, 6); g.DrawLine(pen, clearBox.X + 2, 25, clearBox.Right - 2, 25); }
                }
                if (cat != null && cat.Partial && cat.AgeChoice && cat.AgeMinutes > 0) { float sx = 3 + g.MeasureString(state, fDo).Width + 2; if (sx + g.MeasureString("whatever their age", fSub).Width < allBox.X - 8) using (var b = new SolidBrush(Theme.Soft)) g.DrawString("whatever their age", fSub, b, sx, 7); }
                if (cat != null && !cat.Checked && !cat.Partial && (sorted && rows.Count > 1 && !Heads(0))) using (var b = new SolidBrush(Theme.Soft)) g.DrawString("biggest first", fSub, b, 3 + g.MeasureString(state, fDo).Width + 2, 7);
                using (var pen = new Pen(Theme.Line)) g.DrawLine(pen, 0, BarH - 1, w, BarH - 1);
                y = BarH;
            }
            openBox = RectangleF.Empty;
            if (Here != null)
            {
                var os = g.MeasureString("Open in Explorer", fSize);
                openBox = new RectangleF(w - os.Width - 4, y + 4, os.Width + 4, 22);
                if (hover == -2) using (var b = new SolidBrush(Theme.Hover)) g.FillRectangle(b, 0, y, openBox.X - 6, 29);
                using (var pen = new Pen(Theme.Ink, 1.8f) { StartCap = LineCap.Round, EndCap = LineCap.Round })
                    g.DrawLines(pen, new[] { new PointF(14, y + 9), new PointF(9, y + 14.5f), new PointF(14, y + 20) });
                string root = RootOf(Here) ?? Here;
                string rel = Here.Substring(root.Length).TrimStart('\\').Replace("\\", "  \u203a  ");
                string trail = System.IO.Path.GetFileName(root) + (rel.Length > 0 ? "  \u203a  " + rel : "");
                using (var b = new SolidBrush(Theme.Ink)) g.DrawString("Back  \u00b7  " + trail, fUp, b, new RectangleF(24, y + 6, openBox.X - 34, 20), nowrap);
                using (var b = new SolidBrush(Theme.Ink)) g.DrawString("Open in Explorer", fSize, b, openBox.X + 2, y + 7);
                using (var pen = new Pen(Theme.Soft)) g.DrawLine(pen, openBox.X + 3, y + 24, openBox.Right - 2, y + 24);
                using (var pen = new Pen(Theme.Line)) g.DrawLine(pen, 0, y + 29, w, y + 29);
                y += 30;
            }
            if (rows.Count == 0) using (var b = new SolidBrush(Theme.Soft)) g.DrawString(roots.Count == 0 ? "Nothing to show: its folders aren't on this PC, or Windows only lets an administrator look inside." : "Empty", fName, b, new RectangleF(30, y + 6, w - 30, 20), nowrap);
            moreBoxes.Clear(); recentBox = freeBox = RectangleF.Empty;
            for (int i = 0; i < rows.Count; i++, y += rh)
            {
                var r = rows[i];
                if (Heads(i))
                {
                    string age = cat == null ? "" : Engine.FmtAge(cat.AgeMinutes);
                    bool ages = cat != null && cat.AgeChoice && cat.AgeMinutes > 0;
                    string head = r.Group == 2 ? (rows.Where(q => q.Group == 2).All(q => GroupOf(q) == 2) ? "Unticked by you: these stay" : "Some of these are ticked again") : r.Group == 3 ? (Whole ? (rows.Any(q => q.Group == 3 && Mine(q)) ? "May be yours: these stay unless you tick them" : "May be yours, so these stay") : "May be yours. Check first") : r.Group == 1 ? (Whole ? "Newer than " + age + ", so these stay" : "New, or has files newer than " + age + ". Check first") : (ages ? "Older than " + age + ", biggest first" : "Biggest first");
                    recentBox = r.Group == 1 ? RectangleF.Empty : recentBox; float hw = w - 6;
                    if (r.Group == 2 && cat != null && rows.Where(q => q.Group == 2).All(q => GroupOf(q) == 2))
                    {
                        string t = "Tick these"; var tm = g.MeasureString(t, fUp); freeBox = new RectangleF(w - tm.Width - 2, y + 3, tm.Width + 2, 22); hw = freeBox.X - 8;
                        using (var b = new SolidBrush(Theme.Ink)) g.DrawString(t, fUp, b, freeBox.X + 1, y + 5); using (var pen = new Pen(Theme.Ink)) g.DrawLine(pen, freeBox.X + 2, y + 23, freeBox.Right - 2, y + 23);
                    }
                    if (r.Group == 1 && cat != null && cat.Sessions)
                    {
                        head = "Used in the last " + age + ". Tick only what you\u2019re done with"; var mine = RecentOnes;
                        if (mine.Count > 1)
                        {
                            string few = mine.All(On) ? "Untick these" : "Tick these " + mine.Count, t = few; long sum = mine.Any(r0 => r0.Size < 0) ? 0 : mine.Sum(r0 => r0.Size);
                            // how much those rows hold, when there's room: the warning beside it is never cut for a number
                            string[] heads = { head, "Held back. Only what you\u2019re done with", "Only if you\u2019re done" }; float roomy = w - 14; bool fits = false;
                            foreach (var tt in sum > 0 && !mine.All(On) ? new[] { few + "  \u00b7  " + Engine.Fmt(sum), few } : new[] { few })
                            { foreach (var hh in heads) if (g.MeasureString(hh, fHead).Width + g.MeasureString(tt, fUp).Width < roomy) { head = hh; t = tt; fits = true; break; } if (fits) break; }
                            var tm = g.MeasureString(t, fUp); recentBox = new RectangleF(w - tm.Width - 2, y + 3, tm.Width + 2, 22); hw = recentBox.X - 8;
                            using (var b = new SolidBrush(Theme.Ink)) g.DrawString(t, fUp, b, recentBox.X + 1, y + 5); using (var pen = new Pen(Theme.Ink)) g.DrawLine(pen, recentBox.X + 2, y + 23, recentBox.Right - 2, y + 23);
                        }
                    }
                    using (var b = new SolidBrush((r.Group == 1 && cat != null && cat.Sessions) || (r.Group == 1 || r.Group == 3) && !Whole ? Theme.OrangeDeep : Theme.Muted)) g.DrawString(head, fHead, b, new RectangleF(3, y + 7, hw, 18), nowrap);
                    using (var pen = new Pen(Theme.Line)) g.DrawLine(pen, 0, y + HeadH - 1, w, y + HeadH - 1);
                    y += HeadH;
                }
                float ind = Ind(r), tx = 30 + ind;
                if (IsFoot(r))
                {
                    int left = r.Foot.Kids.Count - Shown(r.Foot); string t1 = left <= 0 ? (r.Foot.Kids.Count == 0 ? "Nothing in it to clean" : "") : (r.Foot.All ? "+ " + left.ToString("N0") + " smaller" : "Show the other " + left.ToString("N0"));
                    using (var b = new SolidBrush(left > 0 && !r.Foot.All ? Theme.Ink : Theme.Soft)) g.DrawString(t1, left > 0 && !r.Foot.All ? fUp : fSize, b, tx, y + 11);
                    var m1 = g.MeasureString(t1, fUp); var m2 = g.MeasureString("Open in Explorer", fSize);
                    using (var pen = new Pen(Theme.Ink)) if (left > 0 && !r.Foot.All) g.DrawLine(pen, tx + 2, y + 29, tx + m1.Width - 2, y + 29);
                    using (var b = new SolidBrush(Theme.Muted)) g.DrawString("Open in Explorer", fSize, b, w - m2.Width - 4, y + 12);
                    using (var pen = new Pen(Theme.Soft)) g.DrawLine(pen, w - m2.Width - 2, y + 29, w - 6, y + 29);
                    using (var pen = new Pen(Theme.Line)) g.DrawLine(pen, 0, y + rh - 1, w, y + rh - 1);
                    if (Tail(i)) DrawTail(g, r, ref y, rh);
                    continue;
                }
                int ast = AgeState(r);
                bool on = On(r), locked = Locked(r) && !CanLeave(r) || on && ast == 0, partly = Partly(r);
                if (on && ast == 0) on = false;   // too new for the age: stays, shown unticked
                if (i == hover) using (var b = new SolidBrush(Theme.Hover)) g.FillRectangle(b, 0, y, w, rh - 1);
                var box = new RectangleF(6 + ind, y + 12, 15, 15);
                if (on || partly && !locked)
                {
                    using (var p = Theme.Round(box, 2)) using (var b = new SolidBrush(locked ? Theme.Line : Theme.Orange)) g.FillPath(b, p);
                    if ((ast == 1 || partly) && !locked) using (var b = new SolidBrush(Theme.OnOrange)) g.FillRectangle(b, box.X + 3.5f, box.Y + 6.5f, 8, 2f);   // some of it
                    else using (var pen = new Pen(Theme.OnOrange, 2f)) g.DrawLines(pen, new[] { new PointF(box.X + 3.5f, box.Y + 7.5f), new PointF(box.X + 6.5f, box.Y + 10.5f), new PointF(box.X + 11.5f, box.Y + 4.5f) });
                }
                else if (!InUse(r)) using (var p = Theme.Round(box, 2)) using (var pen = new Pen(locked ? Theme.Line : Theme.Ink, 1.5f)) g.DrawPath(pen, p);
                bool kept = Custom.IsSkipped(r.Path, Custom.Skip) || InheritedSkip(r.Path);   // unticked by you: the age doesn't matter
                if (kept) ast = 2;
                bool tooNew = ast == 0;
                bool newer = !Whole && !kept && (r.Timed || !r.Dir) && AgeOf(r) == 0;
                bool aged = cat != null && cat.AgeChoice && cat.AgeMinutes > 0 && cat.Kind == Kind.Contents;
                bool some = r.Dir && !(Whole && Mine(r)) && aged && r.Timed && r.OldSize < r.Size && r.OldSize > 0 && !kept;   // part of it is new
                long shown = some && Whole ? r.OldSize : r.Size;   // what this row would free
                long open = r.Dir && cat != null ? cat.BusyIn(r.Path) : 0; shown = Math.Max(0, shown - open);
                string size = r.Size < 0 ? "..." : r.Denied ? "unknown" : r.Size == 0 ? "empty" : r.Size < 1024 ? "under 1 KB" : Engine.Fmt(shown); var sm = g.MeasureString(size, fSize);
                // its name in plain words when it has one, then what it is or holds, and when it last changed
                string known = null, title = r.Title, about = r.Dir ? (r.Where != null ? r.Where + (r.Holds != null ? "  \u00b7  " + r.Holds : "") : r.Holds) : null;
                if (cat != null && cat.Names.TryGetValue(r.Name, out known)) { var k = known.Split('|'); title = k[0]; about = r.Dir ? (k.Length > 1 ? k[1] : about) : r.Name + (k.Length > 1 ? "  \u00b7  " + k[1] : ""); }
                else if (title == null && Here == null && r.Depth == 0 && cat != null && (title = cat.TitleFor(r.Name)) != null) { known = title; about = r.Name + (r.Holds != null && r.Holds.IndexOf("documents", StringComparison.OrdinalIgnoreCase) >= 0 ? "  \u00b7  has documents" : ""); }   // the real name stays, just below
                using (var b = new SolidBrush(kept || tooNew || InUse(r) ? Theme.Soft : Theme.Ink))
                    g.DrawString(title ?? r.Name, fName, b, new RectangleF(tx, y + 5, w - tx - sm.Width - (r.Dir ? 26 : 10), 20), nowrap);
                var last = r.Dir ? r.Newest : r.Modified;
                string when = last == DateTime.MinValue ? null : "changed " + FolderSummary.Ago(last);
                string flag = InUse(r) ? "in use, stays" : open >= 1 << 20 ? Engine.Fmt(open) + " more open in " + (cat.BusyBy.Length > 0 ? cat.BusyBy : "another app") + ", stays" : cat != null && cat.BusyPaths.Contains(r.Path) ? "open in " + (cat.BusyBy.Length > 0 ? cat.BusyBy : "another app") + ", stays" : kept && r.Group != 2 ? "unticked by you" : newer && (r.Group == 0 || r.Depth > 0) ? "Newer than " + Engine.FmtAge(cat.AgeMinutes) : tooNew && (r.Group == 0 || r.Depth > 0) ? (Own(r) ? "may be yours, stays" : "too new, stays") : Whole && !on && r.Group == 0 && Mine(r) ? "may be yours, stays" : null;
                string part = some ? (Whole ? "of " + Engine.Fmt(r.Size) + ", newer files stay" : "includes newer files") : null;
                string sub = string.Join("  \u00b7  ", new[] { flag, about, part, when }.Where(q => !string.IsNullOrEmpty(q)));
                if (r.Opened && r.Kids == null) sub = "looking inside\u2026";
                if (sub.Length > 0) sub = char.ToUpperInvariant(sub[0]) + sub.Substring(1);
                if (cat != null && known != null && (!r.Dir || about != null && about.StartsWith(r.Name))) sub = string.Join("  \u00b7  ", new[] { flag, about, part, when }.Where(q => !string.IsNullOrEmpty(q)));   // a file name keeps its own letters
                // too long: the folder's technical name gives way, never its date
                if (r.Name.Length > 24 && sub.Contains(r.Name) && g.MeasureString(sub, fSub).Width > w - tx - 24) sub = sub.Replace(r.Name, r.Name.Substring(0, 12) + "\u2026" + r.Name.Substring(r.Name.Length - 7));
                // still too long: what it is gives way, so the date can always be read
                if (when != null && !string.IsNullOrEmpty(about) && sub.EndsWith(when) && sub.Length > when.Length + 12)
                    for (string head = sub.Substring(0, sub.Length - when.Length - 5); head.Length > 6 && g.MeasureString(sub, fSub).Width > w - tx - 26; ) { head = head.Substring(0, head.Length - 1).TrimEnd(); sub = head + "\u2026  \u00b7  " + when; }
                using (var b = new SolidBrush(newer && r.Group != 1 ? Theme.OrangeDeep : Theme.Soft)) g.DrawString(sub, fSub, b, new RectangleF(tx, y + 22, w - tx - 24, 16), nowrap);
                using (var b = new SolidBrush(Theme.Soft)) g.DrawString(size, fSize, b, w - sm.Width - (r.Dir ? 20 : 4), y + 6);
                if (r.Dir)
                    using (var pen = new Pen(i == hover ? Theme.Ink : Theme.Soft, 1.6f) { StartCap = LineCap.Round, EndCap = LineCap.Round })
                    { float cx = w - 8, cy = y + 20; g.DrawLines(pen, r.Opened ? new[] { new PointF(cx - 5, cy - 2), new PointF(cx, cy + 3), new PointF(cx + 5, cy - 2) } : new[] { new PointF(cx - 3, cy - 5), new PointF(cx + 2, cy), new PointF(cx - 3, cy + 5) }); }
                using (var pen = new Pen(Theme.Line)) g.DrawLine(pen, tx, y + rh - 1, w, y + rh - 1);
                if (Tail(i)) DrawTail(g, r, ref y, rh);
            }
            if (!sorted && more > 0) { using (var b = new SolidBrush(Theme.Soft)) g.DrawString("+ " + more.ToString("N0") + " more", fSize, b, 30, y + 7); y += 30; }
            if (empties > 0) using (var b = new SolidBrush(Theme.Soft)) g.DrawString("+ " + empties.ToString("N0") + (empties == 1 ? " empty folder" : " empty folders"), fSize, b, 30, y + 7);
        }
    }
}

namespace SpaceHunter
{
    // What's in a folder, in plain words: the kinds of files, how old they are, and what the folder looks like.
    static class FolderSummary
    {
        static readonly KeyValuePair<string, string[]>[] Kinds = {
            new KeyValuePair<string, string[]>("videos", new[] { ".mp4", ".mov", ".mkv", ".avi", ".wmv", ".webm", ".m4v", ".mts" }),
            new KeyValuePair<string, string[]>("photos and images", new[] { ".jpg", ".jpeg", ".png", ".gif", ".heic", ".webp", ".bmp", ".tif", ".tiff", ".raw", ".cr2", ".nef", ".arw", ".dng", ".psd", ".svg" }),
            new KeyValuePair<string, string[]>("music and audio", new[] { ".mp3", ".wav", ".flac", ".aac", ".m4a", ".ogg", ".wma" }),
            new KeyValuePair<string, string[]>("documents", new[] { ".pdf", ".doc", ".docx", ".xls", ".xlsx", ".ppt", ".pptx", ".txt", ".md", ".odt", ".csv", ".rtf", ".pages", ".key", ".numbers" }),
            new KeyValuePair<string, string[]>("3D and CAD files", new[] { ".stl", ".3mf", ".obj", ".fbx", ".blend", ".step", ".stp", ".iges", ".igs", ".sldprt", ".sldasm", ".slddrw", ".dwg", ".dxf", ".f3d", ".ipt", ".iam", ".gcode" }),
            new KeyValuePair<string, string[]>("archives and installers", new[] { ".zip", ".rar", ".7z", ".tar", ".gz", ".iso", ".exe", ".msi", ".dmg", ".pkg", ".appimage", ".deb" }),
            new KeyValuePair<string, string[]>("code", new[] { ".cs", ".js", ".ts", ".tsx", ".jsx", ".py", ".java", ".c", ".cpp", ".h", ".go", ".rs", ".swift", ".kt", ".html", ".css", ".json", ".ipynb", ".m" }),
        };

        static readonly Dictionary<string, string> ShortKind = new Dictionary<string, string> { { "photos and images", "images" }, { "music and audio", "audio" }, { "archives and installers", "installers or zips" } };
        static Dictionary<string, string> kindOfExt;
        // Counts a folder's files by kind while it's being measured, for one short line: "Mostly images and code".
        public class Tally
        {
            readonly Dictionary<string, long> by = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase); long total; bool project;
            public void Add(FileInfo f, long len, bool near)   // near: at most one folder down, so a downloaded package doesn't make it a project
            {
                if (kindOfExt == null) { var d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase); foreach (var k in Kinds) foreach (var e in k.Value) d[e] = k.Key; kindOfExt = d; }
                string n = f.Name; if (near && (n == "package.json" || n == "Cargo.toml" || n == "pyproject.toml" || n.EndsWith(".sln"))) project = true;
                string kind, x = f.Extension; if (!kindOfExt.TryGetValue(x, out kind)) kind = "";
                if (ShortKind.ContainsKey(kind)) kind = ShortKind[kind];
                long v; by.TryGetValue(kind, out v); by[kind] = v + len; total += len;
            }
            public string Say()
            {
                if (total == 0) return null;
                // "mostly" only when it's more than half; what no list knows is an app's own data
                var top = by.Where(k => k.Value * 100 / total >= 15).OrderByDescending(k => k.Value).Take(2).ToList();
                if (top.Count == 2 && top[0].Key.Length == 0) top.Reverse();   // "images and other files", never "other files and images"
                Func<int, string> name = i => top[i].Key.Length > 0 ? top[i].Key : "other files";
                Func<int, long> share = i => i < top.Count ? top[i].Value * 100 / total : 0;
                string what = share(0) >= 85 ? name(0) : share(1) >= 85 ? name(1) : share(0) + share(1) >= 85 ? name(0) + " and " + name(1) : share(0) > 50 ? "mostly " + name(0) : share(1) > 50 ? "mostly " + name(1) : top.Count > 0 && top[0].Key.Length > 0 ? name(0) + " and other files" : "mixed files";
                return project ? "Code project, " + what : char.ToUpperInvariant(what[0]) + what.Substring(1);
            }
        }

        public static string Describe(string root)
        {
            if (File.Exists(root))
            {
                var fi = new FileInfo(root); string e = fi.Extension.TrimStart('.').ToUpperInvariant();
                return "A single file: " + (e.Length > 0 ? "a " + e + " file of " : "") + Engine.Fmt(fi.Length) + ", last changed " + Ago(fi.LastWriteTime) + ".";
            }
            var kindOf = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (var k in Kinds) foreach (var e in k.Value) kindOf[e] = k.Key;
            var bytes = new Dictionary<string, long>(); var files = new Dictionary<string, long>();
            long total = 0, count = 0, old30 = 0, old365 = 0; DateTime newest = DateTime.MinValue;
            var signs = new List<string>(); bool capped = false;
            var skip = Custom.Skip;
            var stack = new Stack<DirectoryInfo>(); stack.Push(new DirectoryInfo(root));
            while (stack.Count > 0)
            {
                var d = stack.Pop();
                FileSystemInfo[] items; try { items = d.GetFileSystemInfos(); } catch { continue; }
                foreach (var i in items)
                {
                    if ((i.Attributes & FileAttributes.ReparsePoint) != 0 || Keep.IsKept(i.FullName) || Custom.IsSkipped(i.FullName, skip)) continue;
                    var sub = i as DirectoryInfo;
                    if (sub != null)
                    {
                        string n = sub.Name.ToLowerInvariant();
                        if (n == ".git" && !signs.Contains("a code project (its history is in a .git folder)")) signs.Add("a code project (its history is in a .git folder)");
                        if (n == "node_modules" && !signs.Contains("JavaScript packages (node_modules) that reinstall with npm install")) signs.Add("JavaScript packages (node_modules) that reinstall with npm install");
                        if ((n == "cache" || n == "caches" || n == ".cache") && !signs.Contains("cache folders that apps rebuild")) signs.Add("cache folders that apps rebuild");
                        if ((n == "venv" || n == ".venv") && !signs.Contains("a Python environment (venv) that can be recreated")) signs.Add("a Python environment (venv) that can be recreated");
                        if ((n == "bin" || n == "obj" || n == "build" || n == "dist" || n == "target") && !signs.Contains("build output that is made again on the next build")) signs.Add("build output that is made again on the next build");
                        stack.Push(sub); continue;
                    }
                    var f = (FileInfo)i; long len; DateTime t;
                    try { len = f.Length; t = Engine.AgeTime(f); } catch { continue; }
                    string kind; if (!kindOf.TryGetValue(f.Extension, out kind)) kind = "other files";
                    long v; bytes.TryGetValue(kind, out v); bytes[kind] = v + len; files.TryGetValue(kind, out v); files[kind] = v + 1;
                    total += len; count++;
                    if (t > newest) newest = t;
                    var age = DateTime.Now - t; if (age.TotalDays > 30) old30 += len; if (age.TotalDays > 365) old365 += len;
                    if (count >= 400000) { capped = true; break; }
                }
                if (capped) break;
            }
            if (count == 0) return "It's empty right now" + (skip.Count > 0 ? ", apart from what you unticked." : ".");
            var sb = new System.Text.StringBuilder();
            sb.Append(Engine.Fmt(total) + " in " + count.ToString("N0") + " files" + (capped ? " (counted the first 400,000)" : "") + ". ");
            var top = bytes.OrderByDescending(x => x.Value).Take(3).ToList();
            sb.Append(top[0].Value * 100 / Math.Max(1, total) >= 60 ? "Mostly " : "Mainly ");
            sb.Append(string.Join(", ", top.Select(x => x.Key + " (" + Engine.Fmt(x.Value) + ", " + files[x.Key].ToString("N0") + ")")) + ". ");
            if (newest > DateTime.MinValue) sb.Append("Last changed " + Ago(newest) + ". ");
            if (old30 > 0) sb.Append(Engine.Fmt(old30) + " hasn't been touched for over a month" + (old365 > 0 ? ", " + Engine.Fmt(old365) + " for over a year" : "") + ". ");
            if (signs.Count > 0) sb.Append("It has " + string.Join("; ", signs) + ".");
            return sb.ToString().Trim();
        }

        public static string Ago(DateTime t)
        {
            var d = DateTime.Now - t;
            if (d.TotalHours < 1) return "within the last hour";
            if (d.TotalDays < 1) return (int)d.TotalHours == 1 ? "an hour ago" : (int)d.TotalHours + " hours ago";
            if (d.TotalDays < 2) return "a day ago";
            if (d.TotalDays < 60) return (int)d.TotalDays + " days ago";
            if (d.TotalDays < 730) return (int)(d.TotalDays / 30) + " months ago";
            return (int)(d.TotalDays / 365) + " years ago";
        }
    }
}
