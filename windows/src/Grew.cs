// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// What grew on a drive since the Storage map last measured it. Only said inside the map, never as an alert. The sizes of
// the big folders are kept in Space Hunter's own folder on this PC; "Forget" on the map's line erases them.
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Windows.Forms;

namespace SpaceHunter
{
    class Growth { public FolderNode Node; public long More; }

    static class Grew
    {
        const long Small = 200L << 20, Worth = 1L << 30;   // folders under 200 MB aren't noted; growth under 1 GB isn't said
        static string Dir { get { return Path.Combine(Engine.AppDir, "map"); } }

        // The same drive measured the same way: a scan that couldn't see everything is never compared with one that could.
        static string Key(string root) { return root.Substring(0, 1).ToUpperInvariant() + (BigFolders.UsedIndex ? "-index" : Engine.IsAdmin ? "-admin" : "-user"); }

        class Was { public long Size; public bool Denied; }

        // Compares a finished scan with the last one from an earlier day, then notes this one. Null: nothing to compare with.
        public static List<Growth> Since(FolderNode root, out DateTime when)
        {
            when = DateTime.MinValue; List<Growth> found = null;
            try
            {
                string key = Key(root.Path); Directory.CreateDirectory(Dir);
                var saved = Directory.GetFiles(Dir, key + "_*.txt").OrderByDescending(f => f, StringComparer.OrdinalIgnoreCase).ToList();
                var old = saved.FirstOrDefault(f => Stamp(f) < DateTime.Now.AddHours(-20));
                if (old != null)
                {
                    var was = new Dictionary<string, Was>(StringComparer.OrdinalIgnoreCase);
                    foreach (var line in File.ReadAllLines(old)) { var p = line.Split(new[] { '|' }, 3); long v; if (p.Length == 3 && long.TryParse(p[0], out v)) was[p[2]] = new Was { Size = v, Denied = p[1] == "1" }; }
                    if (was.Count > 0) { when = Stamp(old); found = Compare(root, was); }
                }
                if (saved.Count == 0 || Stamp(saved[0]) < DateTime.Now.AddHours(-20))
                {
                    var lines = new List<string>(); Each(root, n => lines.Add(n.Size + "|" + (n.Denied ? "1" : "0") + "|" + n.Path));
                    File.WriteAllLines(Path.Combine(Dir, key + "_" + DateTime.Now.ToString("yyyyMMddHHmm", CultureInfo.InvariantCulture) + ".txt"), lines.ToArray());
                    foreach (var f in saved.Skip(2)) File.Delete(f);
                }
            }
            catch { }
            return found;
        }
        static DateTime Stamp(string f) { DateTime t; string n = Path.GetFileNameWithoutExtension(f); return DateTime.TryParseExact(n.Substring(n.LastIndexOf('_') + 1), "yyyyMMddHHmm", CultureInfo.InvariantCulture, DateTimeStyles.None, out t) ? t : DateTime.MinValue; }
        static void Each(FolderNode n, Action<FolderNode> what) { if (n.Size < Small) return; what(n); foreach (var k in n.Kids) Each(k, what); }
        public static void Forget() { try { foreach (var f in Directory.GetFiles(Dir, "*.txt")) File.Delete(f); } catch { } }

        static List<Growth> Compare(FolderNode root, Dictionary<string, Was> was)
        {
            // folders that were there and aren't any more: a new one of the same size is that one, moved or renamed
            var here = new HashSet<string>(StringComparer.OrdinalIgnoreCase); Each(root, n => here.Add(n.Path));
            var gone = was.Where(w => !here.Contains(w.Key)).OrderBy(w => w.Key.Length).ToList();
            var moved = new List<KeyValuePair<string, string>>(); var sizes = new List<long>();   // from, to
            Action<FolderNode> match = null;
            match = n =>
            {
                if (!was.ContainsKey(n.Path))
                {
                    int at = gone.FindIndex(w => Math.Abs(w.Value.Size - n.Size) <= Math.Max(n.Size, w.Value.Size) / 50);
                    if (at >= 0) { string from = gone[at].Key; moved.Add(new KeyValuePair<string, string>(from, n.Path)); sizes.Add(n.Size); gone.RemoveAll(w => Under(w.Key, from)); return; }
                }
                foreach (var k in n.Kids) if (k.Size >= Small) match(k);
            };
            match(root);
            var grown = new Dictionary<FolderNode, long>();
            Each(root, n =>
            {
                Was w; was.TryGetValue(n.Path, out w); long g = n.Size - (w == null ? 0 : w.Size);
                for (int i = 0; i < moved.Count; i++) { if (Under(moved[i].Value, n.Path) || Under(n.Path, moved[i].Value)) g -= Math.Min(n.Size, sizes[i]); if (Under(moved[i].Key, n.Path)) g += sizes[i]; }
                grown[n] = w != null && w.Denied != n.Denied ? 0 : g;   // one of the two scans couldn't look inside
            });
            var list = new List<Growth>(); Pick(root, grown, list);
            return list.OrderByDescending(g => g.More).Take(3).ToList();
        }

        static bool Under(string p, string dir) { dir = dir.TrimEnd('\\'); return p.StartsWith(dir, StringComparison.OrdinalIgnoreCase) && (p.Length == dir.Length || p[dir.Length] == '\\'); }

        // The folder that says it best: down to the one that holds most of the growth, never a folder and the one inside it.
        static void Pick(FolderNode n, Dictionary<FolderNode, long> grown, List<Growth> into)
        {
            var kids = n.Kids.Where(k => grown.ContainsKey(k) && grown[k] >= Worth).ToList(); long g; grown.TryGetValue(n, out g);
            long inKids = kids.Sum(k => grown[k]);
            if (n.Parent != null && g >= Worth && inKids < g * 0.7) { into.Add(new Growth { Node = n, More = g }); return; }
            foreach (var k in kids) Pick(k, grown, into);
        }
    }

    // One quiet line beside the drive key: what grew most, each a link to that folder.
    class GrewLine : Canvas
    {
        List<Growth> list; DateTime since; string hot;
        readonly List<KeyValuePair<RectangleF, FolderNode>> hits = new List<KeyValuePair<RectangleF, FolderNode>>(); RectangleF forget;
        readonly Font fHead = Theme.CSans(9f), fName = Theme.CSemi(9.75f);
        public event EventHandler Open;
        public GrewLine() { BackColor = Theme.Chassis; }
        public void Put(List<Growth> l, DateTime when) { list = l; since = when; Visible = l != null && l.Count > 0; Invalidate(); }
        protected override void OnMouseMove(MouseEventArgs e)
        {
            var p = new PointF(X(e), Y(e)); string h = forget.Contains(p) ? "forget" : hits.Where(k => k.Key.Contains(p)).Select(k => k.Value.Path).FirstOrDefault();
            if (h != hot) { hot = h; Cursor = h != null ? Cursors.Hand : Cursors.Default; Invalidate(); }
        }
        protected override void OnMouseLeave(EventArgs e) { hot = null; Invalidate(); }
        protected override void OnMouseClick(MouseEventArgs e)
        {
            var p = new PointF(X(e), Y(e));
            if (forget.Contains(p)) { Grew.Forget(); Put(null, since); return; }
            foreach (var k in hits) if (k.Key.Contains(p)) { if (Open != null) Open(k.Value, EventArgs.Empty); return; }
        }
        static string Name(FolderNode n) { return n.Path.IndexOf("$Recycle.Bin", StringComparison.OrdinalIgnoreCase) > 0 ? "Recycle Bin" : n.Name.Length > 26 ? n.Name.Substring(0, 24) + "\u2026" : n.Name; }
        protected override void OnPaint(PaintEventArgs e)
        {
            var g = Begin(e); g.Clear(Theme.Chassis); hits.Clear(); forget = RectangleF.Empty; if (list == null || list.Count == 0) return;
            using (var ink = new SolidBrush(Theme.Ink)) using (var mut = new SolidBrush(Theme.Muted))
            {
                string head = "Grew most since " + since.ToString("d MMM") + (since.Year != DateTime.Now.Year ? " " + since.Year : ""); g.DrawString(head, fHead, mut, 0, 1);
                float hx = g.MeasureString(head, fHead).Width + 8; var fs = g.MeasureString("Forget", fHead); forget = new RectangleF(hx, 1, fs.Width, fs.Height);
                using (var b = new SolidBrush(hot == "forget" ? Theme.Ink : Theme.Soft)) g.DrawString("Forget", fHead, b, hx, 1);
                using (var pen = new Pen(Theme.Soft)) g.DrawLine(pen, hx + 2, fs.Height, hx + fs.Width - 3, fs.Height);
                float x = 0;
                foreach (var i in list)
                {
                    string size = "+" + Engine.Fmt(i.More); var ns = g.MeasureString(Name(i.Node), fName); var ss = g.MeasureString(size, fName); if (x + ns.Width + ss.Width > LW) break;
                    var r = new RectangleF(x, 19, ns.Width + ss.Width - 2, ns.Height); hits.Add(new KeyValuePair<RectangleF, FolderNode>(r, i.Node));
                    g.DrawString(Name(i.Node), fName, ink, x, 19); using (var b = new SolidBrush(Theme.OrangeDeep)) g.DrawString(size, fName, b, x + ns.Width - 2, 19);
                    using (var pen = new Pen(hot == i.Node.Path ? Theme.Ink : Theme.Soft)) g.DrawLine(pen, x + 3, 19 + ns.Height, x + ns.Width - 3, 19 + ns.Height);
                    x += r.Width + 16;
                }
            }
        }
    }
}
