// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// Video render leftovers: the thousands of numbered pictures a video was put together from, found in any project folder.
// A run of pictures counts only when all of this is true: 100 or more in one unbroken count, all the same size, no camera
// data, and a video made after the last of them beside it or up to two folders above. Other runs are held back: listed, but only a tick of your own takes them.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading.Tasks;

namespace SpaceHunter
{
    class FrameRun
    {
        public string Dir, Stem, Ext, Video, ProjectDir, Why;   // Why: null when it may go, or the reason it stays
        public int Count; public long Bytes; public DateTime Newest;
        public bool Firm;   // protected, or still being made: it can't be ticked at all. Any other Why can, one by one
        public string Key { get { return Dir + "\\" + Stem + "#" + Ext; } }   // what a tick is set on
        public string Project { get { string n = System.IO.Path.GetFileName(ProjectDir.TrimEnd('\\')); return n.Length == 0 ? ProjectDir : n; } }
        public string Inside { get { return Dir.Length > ProjectDir.Length ? Dir.Substring(ProjectDir.TrimEnd('\\').Length + 1) : System.IO.Path.GetFileName(Dir); } }
        public bool Owns(Item f)
        {
            if (!f.DirectoryName.Equals(Dir, StringComparison.OrdinalIgnoreCase)) return false;
            var m = Frames.Pic.Match(f.Name); return m.Success && m.Groups[1].Value.Equals(Stem, StringComparison.OrdinalIgnoreCase) && m.Groups[3].Value.Equals(Ext, StringComparison.OrdinalIgnoreCase);
        }
    }

    static class Frames
    {
        public const int Least = 100; const long Small = 20L << 20;
        internal static readonly Regex Pic = new Regex(@"^(.*?)(\d{1,9})(\.(?:png|jpg|jpeg|bmp))$", RegexOptions.IgnoreCase | RegexOptions.Compiled);
        static readonly Regex Movie = new Regex(@"\.(mp4|mov|webm|mkv|avi|m4v|gif)$", RegexOptions.IgnoreCase | RegexOptions.Compiled);
        static readonly Regex Camera = new Regex(@"^(IMG|DSC|_DSC|PXL|GOPR|G0|GH|MVI|DJI|WP_|P\d|Screenshot|Scan|Photo)", RegexOptions.IgnoreCase | RegexOptions.Compiled);
        // never looked into: programs' own folders and downloaded code
        static readonly HashSet<string> Never = new HashSet<string>(new[] { "AppData", "node_modules", "site-packages", "dist-packages", "venv", "__pycache__", "steamapps", "XboxGames", "Windows", "Windows.old", "Program Files", "Program Files (x86)",
            "ProgramData", "Users", "Recovery", "PerfLogs", "System Volume Information", "Config.Msi", "MSOCache", "OneDriveTemp" }, StringComparer.OrdinalIgnoreCase);
        static readonly string[] Marks = { "package.json", "CLAUDE.md", "AGENTS.md", "README.md", "pyproject.toml", "requirements.txt", "Cargo.toml", "remotion.config.ts" };

        public static bool Early;   // the search ran out of time, so there may be more
        static List<FrameRun> found; static DateTime at; static volatile bool stale; static readonly object gate = new object();
        public static volatile string[] Dirs = new string[0];   // the folders they were last found in
        public static void Forget() { stale = true; }   // after a clean, or when you measure again

        // The whole search takes a while, so ticks reuse it; each run is looked at again before anything is deleted.
        public static List<FrameRun> Find(Func<bool> stop)
        {
            lock (gate)
            {
                bool again = stale; stale = false;
                if (found != null && !again && (DateTime.UtcNow - at).TotalMinutes < 30) return found;
                Early = false; var all = new List<FrameRun>(); var clock = System.Diagnostics.Stopwatch.StartNew();
                Parallel.ForEach(Places(), new ParallelOptions { MaxDegreeOfParallelism = 4 }, top =>
                {
                    var st = new Stack<string>(); st.Push(top);
                    while (st.Count > 0)
                    {
                        if (stop()) return; if (clock.Elapsed.TotalMinutes > 3) { Early = true; return; }   // a very slow disk never holds up the rest
                        string dir = st.Pop(); var files = new List<Item>(); var subs = new List<string>();
                        try { Engine.ListDir(dir, files, subs, Never); } catch { continue; }
                        foreach (var s in subs) if (!Path.GetFileName(s).StartsWith(".") && !Path.GetFileName(s).StartsWith("$")) st.Push(s);
                        if (files.Count >= Least) foreach (var r in Runs(dir, files)) lock (all) all.Add(r);
                    }
                });
                all = all.OrderByDescending(r => r.Bytes).ToList();
                if (stop()) stale = true; else { found = all; at = DateTime.UtcNow; Dirs = all.Select(r => r.Dir.TrimEnd('\\')).Distinct(StringComparer.OrdinalIgnoreCase).ToArray(); }
                return all;
            }
        }

        // Your own folders on every built-in disk; Windows' and programs' folders are left out.
        static IEnumerable<string> Places()
        {
            if (TestHome.Dir != null) return new[] { TestHome.Dir };
            var l = new List<string>(); Action<string> kids = p => { try { foreach (var d in new DirectoryInfo(p).GetDirectories()) if ((d.Attributes & (FileAttributes.ReparsePoint | FileAttributes.System)) == 0 && !Never.Contains(d.Name) && !d.Name.StartsWith(".") && !d.Name.StartsWith("$")) l.Add(d.FullName); } catch { } };
            kids(Engine.H);
            foreach (var d in DriveInfo.GetDrives()) try { if (d.DriveType == DriveType.Fixed && d.IsReady) kids(d.Name); } catch { }
            foreach (var p in Engine.PersonalFolders()) if (Directory.Exists(p)) l.Add(p);
            l = l.Select(p => p.TrimEnd('\\')).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
            return l.Where(p => !l.Any(q => q != p && p.StartsWith(q + "\\", StringComparison.OrdinalIgnoreCase))).ToList();   // none twice
        }

        // Looked at afresh, for the moment before deleting.
        public static FrameRun Again(FrameRun r)
        {
            var files = new List<Item>(); try { Engine.ListDir(r.Dir, files, new List<string>(), Never); } catch { return null; }
            return Runs(r.Dir, files).FirstOrDefault(q => q.Key.Equals(r.Key, StringComparison.OrdinalIgnoreCase));
        }

        static IEnumerable<FrameRun> Runs(string dir, List<Item> files)
        {
            var groups = files.Select(f => new { f, m = Pic.Match(f.Name) }).Where(x => x.m.Success).GroupBy(x => (x.m.Groups[1].Value + "|" + x.m.Groups[3].Value).ToLowerInvariant()).Where(g => g.Count() >= Least).ToList();
            foreach (var g in groups)
            {
                string stem = g.First().m.Groups[1].Value, ext = g.First().m.Groups[3].Value; if (Camera.IsMatch(stem)) continue;
                var run = g.Select(x => new { x.f, n = int.Parse(x.m.Groups[2].Value) }).OrderBy(x => x.n).ToList();
                long bytes = run.Sum(x => x.f.Length); if (bytes < Small) continue;
                if (run.Select(x => x.n).Distinct().Count() < 0.95 * ((long)run[run.Count - 1].n - run[0].n + 1)) continue;   // gaps: picked stills or a photo folder, not a video's frames
                if (run.Any(x => ((int)x.f.Attr & (0x1000 | 0x400000)) != 0)) continue;   // kept online only (OneDrive): looking inside would download it
                string size = null; bool same = true;
                for (int i = 0; i < 8 && same; i++) { string s = Size(run[(int)((long)i * (run.Count - 1) / 7)].f.Path); if (s == null || size != null && s != size) same = false; size = s; }
                if (!same) continue;
                var r = new FrameRun { Dir = dir, Stem = stem, Ext = ext, Count = run.Count, Bytes = bytes, Newest = run.Max(x => x.f.Write), ProjectDir = ProjectOf(dir) };
                var last = run.Max(x => x.f.Age);
                r.Video = VideoAfter(r);
                r.Why = Keep.IsKept(dir) || Custom.IsSkipped(dir, Custom.Skip) ? "You protect this folder" : last > DateTime.UtcNow.AddHours(-1).ToLocalTime() ? "Changed in the last hour" : null; r.Firm = r.Why != null;
                if (!r.Firm) { string used = UsedIn(r); r.Why = Saved(r, run[0].f.Name) ? "Part of the project: saved in its git history" : used != null ? "May be part of the project: it's in \u201c" + used + "\u201d" : r.Video == null ? "No finished video after these yet" : null; }
                yield return r;
            }
        }

        // Pictures the project itself is made of, not leftovers: in a folder websites, apps and AI training read from...
        static readonly HashSet<string> Used = new HashSet<string>(new[] { "public", "static", "assets", "asset", "src", "source", "sources", "www", "resources", "res", "data", "dataset", "datasets", "train", "training", "input", "inputs", "raw", "footage", "plates", "originals", "scans" }, StringComparer.OrdinalIgnoreCase);
        static string UsedIn(FrameRun r) { string root = r.ProjectDir.TrimEnd('\\'); return r.Dir.Length <= root.Length ? null : r.Dir.Substring(root.Length + 1).Split('\\').FirstOrDefault(Used.Contains); }
        // ...or saved in its git history (git lists every saved file in .git\index).
        static bool Saved(FrameRun r, string first)
        {
            try
            {
                string git = r.ProjectDir.TrimEnd('\\') + "\\.git"; if (File.Exists(git)) git = Path.Combine(r.ProjectDir, File.ReadAllText(git).Replace("gitdir:", "").Trim());
                if (!File.Exists(git + "\\index")) return false;
                string rel = (r.Dir.Substring(r.ProjectDir.TrimEnd('\\').Length) + "\\" + first).TrimStart('\\').Replace('\\', '/'); var l1 = Encoding.GetEncoding(28591);
                byte[] b; using (var s = new FileStream(git + "\\index", FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) { b = new byte[s.Length]; int n = 0, k; while (n < b.Length && (k = s.Read(b, n, b.Length - n)) > 0) n += k; }
                if (b.Length > 8 && b[7] == 4) return true;   // that version shortens the names
                return l1.GetString(b).IndexOf(l1.GetString(Encoding.UTF8.GetBytes(rel)), StringComparison.OrdinalIgnoreCase) >= 0;
            }
            catch { return true; }   // can't tell: then it isn't offered
        }

        // A video named after something else doesn't show these were used: shot02.mp4 beside the folder shot01, or
        // ceremony.mp4 when there is a folder "ceremony" next to this one.
        // Every folder between the video and the frames counts (shot01\beauty), and a trial render shows nothing either.
        static bool ForAnother(FrameRun r, string video, string at)
        {
            if (Regex.IsMatch(video, "(?<![a-z])(preview|test|draft|wip|sample|playblast)(?![a-z])", RegexOptions.IgnoreCase)) return true;
            var path = new List<string> { r.Dir }; for (var d = Path.GetDirectoryName(r.Dir); d != null && d.Length > at.TrimEnd('\\').Length; d = Path.GetDirectoryName(d)) path.Add(d);
            foreach (string name in path.Select(Path.GetFileName).Concat(new[] { r.Stem }))
                foreach (Match m in Regex.Matches(name, @"([a-z]+)[ _.-]?(\d+)", RegexOptions.IgnoreCase))
                {
                    var n = Regex.Matches(video, "(?<![a-z])" + Regex.Escape(m.Groups[1].Value) + @"[ _.-]?(\d+)", RegexOptions.IgnoreCase).Cast<Match>().Select(x => x.Groups[1].Value.TrimStart('0')).ToList();
                    if (n.Count > 0 && !n.Contains(m.Groups[2].Value.TrimStart('0'))) return true;
                }
            if (path.Any(d => video.IndexOf(Path.GetFileName(d), StringComparison.OrdinalIgnoreCase) >= 0)) return false;
            try { return path.Any(own => Directory.GetDirectories(Path.GetDirectoryName(own)).Any(d => !d.Equals(own, StringComparison.OrdinalIgnoreCase) && Path.GetFileName(d).Length >= 4 && video.IndexOf(Path.GetFileName(d), StringComparison.OrdinalIgnoreCase) >= 0)); } catch { return true; }
        }

        static string VideoAfter(FrameRun r)
        {
            string dir = r.Dir;
            for (int up = 0; up < 3 && dir != null && dir.Length > 3; up++, dir = Path.GetDirectoryName(dir))
            {
                if (up > 0 && (dir.Length < r.ProjectDir.TrimEnd('\\').Length || Engine.PersonalFolders().Any(p => p.Equals(dir, StringComparison.OrdinalIgnoreCase)))) break;   // not just any video on your Desktop
                var files = new List<Item>(); try { Engine.ListDir(dir, files, new List<string>(), Never); } catch { continue; }
                var v = files.Where(f => Movie.IsMatch(f.Name) && f.Length > 100 * 1024 && f.Write >= r.Newest.AddSeconds(-5) && !ForAnother(r, Path.GetFileNameWithoutExtension(f.Name), dir)).OrderByDescending(f => f.Length).FirstOrDefault();
                if (v != null) return v.Path;
            }
            return null;
        }

        // The project a folder belongs to: the nearest one above with git or a project file in it, or else two folders up.
        static string ProjectOf(string dir)
        {
            string at2 = dir, marked = null;
            for (int i = 0; i < 8 && at2 != null && at2.Length > 3; i++, at2 = Path.GetDirectoryName(at2))
            {
                if (at2.Equals(Engine.H, StringComparison.OrdinalIgnoreCase) || Engine.PersonalFolders().Any(p => p.Equals(at2, StringComparison.OrdinalIgnoreCase))) break;
                try { if (Directory.Exists(at2 + "\\.git") || File.Exists(at2 + "\\.git")) return at2; if (marked == null && Marks.Any(m => File.Exists(at2 + "\\" + m))) marked = at2; } catch { }
            }
            if (marked != null) return marked;
            string one = Path.GetDirectoryName(dir), two = one == null ? null : Path.GetDirectoryName(one);
            Func<string, bool> ok = p => p != null && p.Length > 3 && !p.Equals(Engine.H, StringComparison.OrdinalIgnoreCase) && !Engine.PersonalFolders().Any(q => q.Equals(p, StringComparison.OrdinalIgnoreCase));
            return ok(two) && ok(one) ? two : ok(one) ? one : dir;
        }

        // A picture's width and height from its first bytes; null when it isn't one, or when a camera took it.
        static string Size(string path)
        {
            try
            {
                var b = new byte[65536]; int n;
                using (var s = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) n = s.Read(b, 0, b.Length);
                if (n > 24 && b[0] == 0x89 && b[1] == 'P' && b[2] == 'N' && b[3] == 'G') return string.Join(",", b.Skip(16).Take(8));
                if (n > 26 && b[0] == 'B' && b[1] == 'M') return string.Join(",", b.Skip(18).Take(8));
                if (n < 4 || b[0] != 0xFF || b[1] != 0xD8) return null;
                for (int i = 2; i + 9 < n && b[i] == 0xFF; i += 2 + (b[i + 2] << 8 | b[i + 3]))
                {
                    if (b[i + 1] == 0xE1 && Encoding.ASCII.GetString(b, i + 4, 4) == "Exif") return null;
                    if (b[i + 1] >= 0xC0 && b[i + 1] <= 0xC3) return string.Join(",", b.Skip(i + 5).Take(4));
                }
            }
            catch { }
            return null;
        }
    }
}

namespace SpaceHunter
{
    using System.Drawing;
    using System.Drawing.Drawing2D;
    using System.Windows.Forms;

    // Render leftovers by project: tick a whole project, or open it and tick single folders. Runs with no finished video yet
    // are listed last, without a tick box.
    class FrameList : Canvas
    {
        public event EventHandler TickChanged, Resized;
        Category cat; string shown; int hover = -1;
        class Line { public string Project; public FrameRun Run; public string Head; public bool Warn; public float H; }
        List<Line> lines = new List<Line>(); readonly HashSet<string> shut = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        const float BarH = 32, ProjH = 46, RowH = 42, HeadH = 30;
        RectangleF allBox, clearBox; readonly ToolTip tip = new ToolTip { InitialDelay = 600 };
        Font fPile = Theme.CSemi(10.5f), fName = Theme.CSemi(9.75f), fSub = Theme.CSans(8.5f), fBar = Theme.CSemi(9.5f), fDo = Theme.CBold(11f);
        static readonly StringFormat Cut = new StringFormat { Trimming = StringTrimming.EllipsisCharacter, FormatFlags = StringFormatFlags.NoWrap };

        public FrameList() { BackColor = Theme.Pane; Disposed += (s, e) => tip.Dispose(); }

        public void Open(Category c) { if (shown != c.Id) shut.Clear(); cat = c; shown = c.Id; Lay(); }

        List<FrameRun> Ready { get { return cat.Runs.Where(r => r.Why == null).ToList(); } }
        bool On(FrameRun r) { return !r.Firm && (r.Why == null && cat.Checked || cat.Picks.Contains(r.Key)); }

        void Lay()
        {
            var l = new List<Line>();
            if (!cat.Scanned && cat.Runs.Count == 0) l.Add(new Line { Head = "Looking through your project folders\u2026", H = HeadH });
            else if (cat.Runs.Count == 0) l.Add(new Line { Head = "No finished video has left its pictures behind.", H = HeadH });
            foreach (var g in Ready.GroupBy(r => r.ProjectDir, StringComparer.OrdinalIgnoreCase).OrderByDescending(g => g.Sum(r => r.Bytes)))
            {
                l.Add(new Line { Project = g.Key, H = ProjH });
                if (!shut.Contains(g.Key)) foreach (var r in g.OrderByDescending(r => r.Bytes)) l.Add(new Line { Project = g.Key, Run = r, H = RowH });
            }
            foreach (bool firm in new[] { false, true })
            {
                var stay = cat.Runs.Where(r => r.Why != null && r.Firm == firm).ToList(); if (stay.Count == 0) continue;
                l.Add(new Line { Head = firm ? "These stay" : "Held back. Tick only what you\u2019re done with", Warn = !firm, H = HeadH }); foreach (var r in stay) l.Add(new Line { Project = r.ProjectDir, Run = r, H = RowH });
            }
            if (Frames.Early) l.Add(new Line { Head = "The search stopped early on a slow disk: there may be more.", H = HeadH });
            lines = l; hover = -1; Height = Theme.D((int)(BarH + l.Sum(x => x.H) + 4)); Invalidate(); if (Resized != null) Resized(this, EventArgs.Empty);
        }

        int At(float y) { float t = BarH; for (int i = 0; i < lines.Count; i++) { if (y >= t && y < t + lines[i].H) return i; t += lines[i].H; } return -1; }
        protected override void OnMouseMove(MouseEventArgs e)
        {
            float x = X(e), y = Y(e); int h = At(y); if (h >= 0 && lines[h].Head != null) h = -1;
            if (h != hover) { hover = h; tip.SetToolTip(this, h < 0 ? null : lines[h].Run != null ? lines[h].Run.Dir : lines[h].Project); Invalidate(); }
            Cursor = h >= 0 || allBox.Contains(x, y) || clearBox.Contains(x, y) ? Cursors.Hand : Cursors.Default;
        }
        protected override void OnMouseLeave(EventArgs e) { hover = -1; Invalidate(); }
        protected override void OnMouseClick(MouseEventArgs e)
        {
            if (cat == null) return; float x = X(e), y = Y(e);
            if (allBox.Contains(x, y) || clearBox.Contains(x, y)) { bool on = allBox.Contains(x, y); cat.Checked = on; cat.Picks.RemoveWhere(k => !on || Ready.Any(r => r.Key == k)); Tick(); return; }
            int i = At(y); if (i < 0 || lines[i].Head != null) return; var l = lines[i];
            if (l.Run == null && x >= 32) { if (!shut.Remove(l.Project)) shut.Add(l.Project); Lay(); return; }
            if (l.Run != null && (l.Run.Firm || x >= 54)) { try { System.Diagnostics.Process.Start("explorer.exe", "\"" + l.Run.Dir + "\""); } catch { } return; }   // look before you tick
            var these = l.Run != null ? new List<FrameRun> { l.Run } : Ready.Where(r => r.ProjectDir.Equals(l.Project, StringComparison.OrdinalIgnoreCase)).ToList();
            bool off = these.All(On);
            if (cat.Checked && these[0].Why == null) { cat.Checked = false; foreach (var r in Ready) cat.Picks.Add(r.Key); }   // everything was ticked: from here on, one by one
            foreach (var r in these) if (off) cat.Picks.Remove(r.Key); else cat.Picks.Add(r.Key);
            Tick();
        }
        void Tick() { Invalidate(); if (TickChanged != null) TickChanged(this, EventArgs.Empty); }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = Begin(e); g.Clear(Theme.Pane); if (cat == null) return; float w = LW, y = BarH;
            var ready = Ready; long ticked = cat.Runs.Where(On).Sum(r => r.Bytes); bool some = cat.Checked || cat.Picks.Count > 0, all = ready.Count > 0 && !cat.Checked;
            using (var ink = new SolidBrush(Theme.Ink)) using (var soft = new SolidBrush(Theme.Soft)) using (var line = new Pen(Theme.Line)) using (var pen = new Pen(Theme.Ink))
            {
                g.DrawString(some ? Engine.Fmt(ticked) + " ticked" : "Tick what to delete", fDo, ink, new RectangleF(3, 3, w - 150, 22), Cut);
                var cs = g.MeasureString("Untick all", fBar); var al = g.MeasureString("Tick all", fBar);
                clearBox = some ? new RectangleF(w - cs.Width - 2, 4, cs.Width + 2, 22) : RectangleF.Empty; float ax = some ? clearBox.X - 16 : w;
                allBox = all ? new RectangleF(ax - al.Width - 2, 4, al.Width + 2, 22) : RectangleF.Empty;
                if (all) { g.DrawString("Tick all", fBar, ink, allBox.X + 1, 6); g.DrawLine(pen, allBox.X + 2, 25, allBox.Right - 2, 25); }
                if (some) { g.DrawString("Untick all", fBar, ink, clearBox.X + 1, 6); g.DrawLine(pen, clearBox.X + 2, 25, clearBox.Right - 2, 25); }
                g.DrawLine(line, 0, BarH - 1, w, BarH - 1);
                for (int i = 0; i < lines.Count; y += lines[i].H, i++)
                {
                    var l = lines[i];
                    if (l.Head != null) { using (var b = new SolidBrush(l.Warn ? Theme.OrangeDeep : Theme.Muted)) g.DrawString(l.Head, fBar, b, new RectangleF(3, y + 8, w - 6, 18), Cut); g.DrawLine(line, 0, y + l.H - 1, w, y + l.H - 1); continue; }
                    if (i == hover) using (var b = new SolidBrush(Theme.Hover)) g.FillRectangle(b, 0, y, w, l.H - 1);
                    g.DrawLine(line, l.Run == null ? 0 : 30, y + l.H - 1, w, y + l.H - 1);
                    if (l.Run == null)
                    {
                        var mine = ready.Where(r => r.ProjectDir.Equals(l.Project, StringComparison.OrdinalIgnoreCase)).ToList(); int on = mine.Count(On);
                        PileList.Box(g, 6, y + 15, on == 0 ? 0 : on == mine.Count ? 2 : 1);
                        string size = Engine.Fmt(mine.Sum(r => r.Bytes)); var sm = g.MeasureString(size, fPile);
                        g.DrawString(mine[0].Project, fPile, ink, new RectangleF(30, y + 4, w - 58 - sm.Width, 21), Cut); g.DrawString(size, fPile, ink, w - sm.Width - 22, y + 12);
                        g.DrawString(mine.Sum(r => r.Count).ToString("N0") + " pictures in " + mine.Count + (mine.Count == 1 ? " folder" : " folders") + "  \u00b7  " + Theme.MidPath(l.Project, 34), fSub, soft, new RectangleF(30, y + 23, w - 58 - sm.Width, 18), Cut);
                        using (var p2 = new Pen(i == hover ? Theme.Ink : Theme.Soft, 1.6f) { StartCap = LineCap.Round, EndCap = LineCap.Round })
                        { float cx = w - 9, cy = y + 22; g.DrawLines(p2, shut.Contains(l.Project) ? new[] { new PointF(cx - 2, cy - 5), new PointF(cx + 3, cy), new PointF(cx - 2, cy + 5) } : new[] { new PointF(cx - 5, cy - 2), new PointF(cx, cy + 3), new PointF(cx + 5, cy - 2) }); }
                    }
                    else
                    {
                        var r = l.Run; if (!r.Firm) PileList.Box(g, 30, y + 13, On(r) ? 2 : 0);
                        string size = Engine.Fmt(r.Bytes); var sm = g.MeasureString(size, fName);
                        using (var b = new SolidBrush(r.Firm ? Theme.Soft : Theme.Ink)) { g.DrawString((r.Why != null ? r.Project + "\\" : "") + r.Inside + (cat.Runs.Count(q => q.Dir == r.Dir) > 1 ? "  (" + r.Stem + "\u2026)" : ""), fName, b, new RectangleF(54, y + 4, w - 64 - sm.Width, 20), Cut); g.DrawString(size, fName, b, w - sm.Width, y + 4); }
                        g.DrawString(r.Why ?? r.Count.ToString("N0") + " pictures, " + FolderSummary.Ago(r.Newest) + "  \u00b7  newer video: " + System.IO.Path.GetFileName(r.Video), fSub, soft, new RectangleF(54, y + 21, w - 58, 18), Cut);
                    }
                }
            }
        }
    }
}
