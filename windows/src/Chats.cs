// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// AI agents' chat files, sorted by what you'd lose, under the names you know the chats by.
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace SpaceHunter
{
    // What a chat file is to you: a helper agent's log, an extra (undo points, tool outputs), or the chat itself.
    enum Pile { Helpers, Extras, Chats }

    class ChatRow
    {
        public Pile Pile;
        public string Id, Path;            // Path: what a tick or an always-keep is set on (null: shown only)
        public string Main;                // the chat's own file, where its name is
        public string Title, Where;
        public long Old, All;              // bytes old enough to go, and in total
        public DateTime Used = DateTime.MinValue;
    }

    static class Chats
    {
        public static string Token(Pile p) { return "group:" + p; }   // a whole pile, as a pick

        static bool IsCodex(string path) { return path.IndexOf("\\.codex\\", StringComparison.OrdinalIgnoreCase) >= 0 || Moved.Holds("CODEX", path); }
        public static Pile Of(string path)
        {
            string p = path.ToLowerInvariant();
            if (IsCodex(path)) return Pile.Chats;
            int i = p.IndexOf("\\.claude\\projects\\"); string rel, own = Moved.Of("CLAUDE");
            if (i >= 0) rel = p.Substring(i + 18);
            else if (own != null && p.StartsWith(own.ToLowerInvariant() + "\\projects\\")) rel = p.Substring(own.Length + 10);
            else return Pile.Extras;   // file-history: undo points
            if (rel.Contains("\\subagents\\")) return Pile.Helpers;
            return rel.Split('\\').Length == 2 && rel.EndsWith(".jsonl") ? Pile.Chats : Pile.Extras;
        }

        // A chat's name file stays for as long as its chat does.
        public static bool IsNameOfLiveChat(Item f)
        {
            return string.Equals(f.Name, "custom-title.json", StringComparison.OrdinalIgnoreCase) && File.Exists(f.DirectoryName + ".jsonl");
        }

        // Is this file covered by what was picked: its whole pile, or the row it belongs to?
        public static bool Picked(string path, List<string> picks)
        {
            string token = Token(Of(path));
            return picks.Any(q => q == token || path.Equals(q, StringComparison.OrdinalIgnoreCase) || path.StartsWith(q + "\\", StringComparison.OrdinalIgnoreCase));
        }

        public static string PickName(Category c)
        {
            var n = new List<string>();
            if (c.Picks.Contains(Token(Pile.Helpers))) n.Add("AI helpers' logs");
            if (c.Picks.Contains(Token(Pile.Extras))) n.Add("undo history and saved results");
            if (c.Picks.Contains(Token(Pile.Chats))) n.Add("old chats");
            int logs = c.Picks.Count(p => p.EndsWith("\\subagents", StringComparison.OrdinalIgnoreCase)), single = c.Picks.Count(p => !p.StartsWith("group:")) - logs;
            if (logs > 0) n.Add("AI helpers' logs from " + logs + (logs == 1 ? " chat" : " chats"));
            if (single > 0) n.Add(single + (single == 1 ? " picked chat" : " picked chats"));
            string s = string.Join(", ", n); return s.Length == 0 ? c.Name : "AI chats: " + s;
        }

        public static string PickShort(Category c) { return c.Picks.All(p => p == Token(Pile.Helpers) || p == Token(Pile.Extras) || p.EndsWith("\\subagents", StringComparison.OrdinalIgnoreCase)) ? "Your chats stay" : c.Short; }

        static readonly Regex Guid36 = new Regex("[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", RegexOptions.IgnoreCase);

        // Every row that has something old enough to go, biggest first. "live": chats used too recently to be touched.
        public static List<ChatRow> Read(Category c, Func<bool> stop, out int live)
        {
            DateTime cutoff = DateTime.Now.AddMinutes(-c.AgeMinutes);
            var rows = new Dictionary<string, ChatRow>(StringComparer.OrdinalIgnoreCase);
            var mains = new Dictionary<string, KeyValuePair<string, DateTime>>(StringComparer.OrdinalIgnoreCase);
            var skip = Custom.Skip;
            var exclude = new HashSet<string>(c.ExcludeDirs, StringComparer.OrdinalIgnoreCase);
            foreach (var root in Engine.ExistingRoots(c).Select(r => r.TrimEnd('\\')))
            {
                var cnt = new Counter();
                Engine.Walk(root, f =>
                {
                    if (stop()) { cnt.Cancel = true; return; }
                    var pile = Of(f.Path);
                    var rel = f.Path.Substring(root.Length + 1).Split('\\');
                    string id, path = null;
                    if (IsCodex(f.Path))
                    { var m = Guid36.Matches(f.Name); id = m.Count > 0 ? m[m.Count - 1].Value : f.Name; path = f.Path; }
                    else if (root.EndsWith("file-history", StringComparison.OrdinalIgnoreCase)) id = rel[0];
                    else
                    {
                        id = rel.Length > 1 ? rel[1] : rel[0];
                        if (id.EndsWith(".jsonl", StringComparison.OrdinalIgnoreCase)) id = id.Substring(0, id.Length - 6);
                        if (pile == Pile.Chats) path = f.Path;
                        if (pile == Pile.Helpers) path = root + "\\" + rel[0] + "\\" + rel[1] + "\\subagents";
                    }
                    if (pile == Pile.Chats) mains[id] = new KeyValuePair<string, DateTime>(f.Path, f.Age);
                    if (Keep.IsKept(f.Path) || IsNameOfLiveChat(f) || pile == Pile.Extras && Custom.IsSkipped(f.Path, skip)) return;
                    string key = pile + "|" + (path ?? id);
                    ChatRow r; if (!rows.TryGetValue(key, out r)) rows[key] = r = new ChatRow { Pile = pile, Id = id, Path = path };
                    r.All += f.Length; if (f.Age < cutoff) r.Old += f.Length; if (f.Age > r.Used) r.Used = f.Age;
                }, cnt, exclude);
            }
            foreach (var r in rows.Values) { KeyValuePair<string, DateTime> m; if (mains.TryGetValue(r.Id, out m)) { r.Main = m.Key; r.Used = m.Value; } }
            live = mains.Values.Count(m => m.Value >= cutoff);
            return rows.Values.Where(r => r.Old > 0).OrderByDescending(r => r.Old).ToList();
        }

        // ---- names, read from the chat's own files on this PC; nothing is sent anywhere ----
        class Named { public DateTime At; public string Title, Folder; }
        static readonly Dictionary<string, Named> cache = new Dictionary<string, Named>(StringComparer.OrdinalIgnoreCase);
        static Dictionary<string, string> codex; static DateTime codexAt;

        public static void Name(ChatRow r)
        {
            if (r.Path != null && IsCodex(r.Path))
            {
                r.Where = "Codex"; string t;
                foreach (Match m in Guid36.Matches(System.IO.Path.GetFileName(r.Path)).Cast<Match>().Reverse())
                    if (CodexNames().TryGetValue(m.Value, out t)) { r.Title = t; break; }
                if (r.Title == null) r.Title = "Unnamed Codex chat";
                return;
            }
            var n = r.Main == null ? null : Of1(r.Main);
            r.Title = n == null ? (r.Pile == Pile.Chats ? "Unnamed chat" : "A chat that's already gone") : n.Title ?? "Unnamed chat";
            r.Where = n == null || n.Folder == null ? "Claude Code" : n.Folder.IndexOf("\\scratch-workspaces\\", StringComparison.OrdinalIgnoreCase) >= 0 ? "No folder" : Theme.MidPath(n.Folder, 34);
        }

        // The chat that worked in a folder (an agent's private workspace), by the newest chat kept for that folder.
        public static string TitleOfFolder(string folder)
        {
            try
            {
                var d = new DirectoryInfo(System.IO.Path.Combine(Moved.Of("CLAUDE") ?? System.IO.Path.Combine(Engine.H, ".claude"), "projects", Regex.Replace(folder, "[^A-Za-z0-9]", "-")));
                if (!d.Exists) return null;
                var f = d.GetFiles("*.jsonl").OrderByDescending(x => x.LastWriteTime).FirstOrDefault();
                var n = f == null ? null : Of1(f.FullName); return n == null ? null : n.Title ?? "Unnamed chat";
            }
            catch { return null; }
        }

        static Named Of1(string file)
        {
            try
            {
                var at = File.GetLastWriteTime(file); Named n;
                lock (cache) if (cache.TryGetValue(file, out n) && n.At == at) return n;
                n = new Named { At = at };
                using (var s = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                {
                    string head = Part(s, 0, 512 * 1024), side = file.Substring(0, file.Length - 6) + "\\custom-title.json";
                    if (File.Exists(side)) n.Title = Last(File.ReadAllText(side), "customTitle");
                    if (n.Title == null) { string tail = Part(s, s.Length - 1024 * 1024, 1024 * 1024); n.Title = Last(tail, "customTitle") ?? Last(head, "customTitle") ?? Last(tail, "aiTitle") ?? Last(head, "aiTitle"); }
                    if (n.Title == null) n.Title = FirstWords(head);
                    var m = Regex.Match(head, "\"cwd\":\"((?:[^\"\\\\]|\\\\.)*)\""); if (m.Success) n.Folder = Unquote(m.Groups[1].Value);
                }
                lock (cache) cache[file] = n;
                return n;
            }
            catch { return null; }
        }
        static string Part(FileStream s, long from, int len)
        {
            s.Position = Math.Max(0, from); var b = new byte[Math.Min(len, s.Length - s.Position)];
            int got = 0, k; while (got < b.Length && (k = s.Read(b, got, b.Length - got)) > 0) got += k;
            return Encoding.UTF8.GetString(b, 0, got);
        }
        static string Last(string text, string field)
        {
            var m = Regex.Matches(text, "\"" + field + "\":\\s*\"((?:[^\"\\\\]|\\\\.)+)\"");
            return m.Count == 0 ? null : Tidy(Unquote(m[m.Count - 1].Groups[1].Value));
        }
        static string Unquote(string s) { try { return new JavaScriptSerializer().Deserialize<string>("\"" + s + "\""); } catch { return s; } }
        static string Tidy(string s) { s = Regex.Replace(s ?? "", "\\s+", " ").Trim(); return s.Length == 0 ? null : s.Length > 90 ? s.Substring(0, 90) + "\u2026" : s; }

        // A chat nobody named: the first thing you asked in it.
        static string FirstWords(string head)
        {
            var js = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
            foreach (var line in head.Split('\n').Take(200))
            {
                if (line.IndexOf("\"type\":\"user\"", StringComparison.Ordinal) < 0) continue;
                try
                {
                    var d = js.DeserializeObject(line) as Dictionary<string, object>; object m, content;
                    if (d == null || !d.TryGetValue("message", out m) || !((Dictionary<string, object>)m).TryGetValue("content", out content)) continue;
                    string t = content as string; var arr = content as object[];
                    if (arr != null) foreach (var p in arr.OfType<Dictionary<string, object>>()) { object v; if (p.TryGetValue("text", out v)) { t = v as string; break; } }
                    if (string.IsNullOrWhiteSpace(t) || t.TrimStart().StartsWith("<")) continue;
                    return Tidy(t);
                }
                catch { }
            }
            return null;
        }

        static Dictionary<string, string> CodexNames()
        {
            string f = System.IO.Path.Combine(Moved.Of("CODEX") ?? System.IO.Path.Combine(Engine.H, ".codex"), "session_index.jsonl");
            DateTime at; try { at = File.GetLastWriteTime(f); } catch { at = DateTime.MinValue; }
            if (codex != null && at == codexAt) return codex;
            var d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            try
            {
                var js = new JavaScriptSerializer();
                foreach (var line in File.ReadAllLines(f))
                    try { var o = (Dictionary<string, object>)js.DeserializeObject(line); string t = Tidy(o["thread_name"] as string); if (t != null) d[(string)o["id"]] = t; } catch { }
            }
            catch { }
            codex = d; codexAt = at; return d;
        }
    }

    // The three piles, each with a tick box, what you'd lose, and its size. A pile opens in place to show its chats by name.
    // Only files older than the item's age are ever listed, counted or cleaned here.
    class PileList : Canvas
    {
        public event EventHandler TickChanged, Changed, Resized;
        Category cat; string shownId;
        List<ChatRow> rows; int live, token, hover = -1;
        readonly HashSet<Pile> open = new HashSet<Pile> { Pile.Chats };   // the names are what needs checking, so they're in view
        const int MaxRows = 300, First = 5; const float BarH = 32, PileH = 46, RowH = 42;
        RectangleF allBox, clearBox;
        class Line { public Pile Pile; public ChatRow Row; public string Note, More; public float H; }
        List<Line> lines = new List<Line>();
        Font fPile = Theme.CSemi(10.5f), fName = Theme.CSemi(9.75f), fSub = Theme.CSans(8.5f), fBar = Theme.CSemi(9.5f), fDo = Theme.CBold(11f);

        public PileList() { BackColor = Theme.Pane; }

        List<Pile> order = new List<Pile>(); readonly HashSet<Pile> all = new HashSet<Pile>(); HashSet<string> keptFirst = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        public void Open(Category c, bool fresh = false)
        {
            if (fresh && shownId == c.Id) order.Clear();   // sorted again each time the panel opens, never while you're in it
            if (shownId != c.Id) { rows = null; order.Clear(); all.Clear(); }
            cat = c; shownId = c.Id;
            var snap = c.Snapshot(); int my = ++token;
            Lay();
            new Thread(() =>
            {
                try
                {
                    int l; var got = Chats.Read(snap, () => my != token, out l);
                    if (my != token) return;
                    // the chats themselves first, since theirs are the names you check; the helpers' follow
                    foreach (var r in got.Where(x => x.Pile == Pile.Chats).Take(MaxRows)) { if (my != token) return; Chats.Name(r); }
                    BeginInvoke((Action)(() => { if (my != token) return; rows = got; live = l;
                        if (order.Count == 0)
                        {
                            keptFirst = new HashSet<string>(got.Where(Kept).Select(r => r.Path), StringComparer.OrdinalIgnoreCase);
                            order = got.GroupBy(r => r.Pile).OrderByDescending(g => g.Sum(r => r.Old)).Select(g => g.Key).ToList();
                        }
                        foreach (var p in got.Select(r => r.Pile).Distinct()) if (!order.Contains(p)) order.Add(p);
                        Lay(); }));
                    foreach (var r in got.Where(x => x.Pile != Pile.Chats).GroupBy(x => x.Pile).SelectMany(g => g.Take(MaxRows))) { if (my != token) return; Chats.Name(r); }
                    BeginInvoke((Action)Invalidate);
                }
                catch { }   // the window closed, or a folder went away: the list simply isn't shown
            }) { IsBackground = true }.Start();
        }

        static bool Kept(ChatRow r) { return r.Path != null && Custom.IsSkipped(r.Path, Custom.Skip); }
        IEnumerable<ChatRow> In(Pile p) { return rows == null ? new ChatRow[0] : rows.Where(r => r.Pile == p); }
        bool PileOn(Pile p) { return cat.Checked || cat.Picks.Contains(Chats.Token(p)); }
        bool RowOn(ChatRow r) { return !Kept(r) && (PileOn(r.Pile) || r.Path != null && cat.Picks.Contains(r.Path)); }

        void Lay()
        {
            var l = new List<Line>();
            if (rows == null) l.Add(new Line { Note = "Reading your chats' names\u2026", H = 32 });
            else
            {
                foreach (Pile p in order)
                {
                    // biggest first; the ones you had kept come after the rest
                    var mine = In(p).OrderBy(r => r.Path != null && keptFirst.Contains(r.Path) ? 1 : 0).ToList(); if (mine.Count == 0) continue;
                    l.Add(new Line { Pile = p, H = PileH });
                    if (!open.Contains(p)) continue;
                    var show = all.Contains(p) ? mine.Take(MaxRows).ToList() : mine.Take(First).ToList();
                    foreach (var r in show) l.Add(new Line { Pile = p, Row = r, H = RowH });
                    int held = mine.Skip(show.Count).Count(Kept); string keeps = held > 0 && !all.Contains(p) ? ", with " + held + " you chose to keep" : "";   // said where you can see them, not on the closed row
                    if (mine.Count > show.Count) l.Add(all.Contains(p) ? new Line { Note = "+ " + (mine.Count - show.Count) + " smaller ones", H = 28 } : new Line { Pile = p, More = mine.Count > MaxRows ? "Show the biggest " + MaxRows : "Show all " + mine.Count + keeps, H = 32 });
                }
                if (l.Count == 0) l.Add(new Line { Note = "Nothing here is old enough to clean.", H = 32 });
                if (live > 0 && cat.AgeMinutes > 0) l.Add(new Line { Note = live + (live == 1 ? " chat" : " chats") + " used in the last " + Engine.FmtAge(cat.AgeMinutes) + (live == 1 ? " stays." : " stay."), H = 32 });
            }
            lines = l; hover = -1;
            Height = Theme.D((int)(BarH + l.Sum(x => x.H) + 4));
            Invalidate(); if (Resized != null) Resized(this, EventArgs.Empty);
        }

        int At(float y) { float t = BarH; for (int i = 0; i < lines.Count; i++) { if (y >= t && y < t + lines[i].H) return i; t += lines[i].H; } return -1; }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            float x = X(e), y = Y(e); int h = At(y); bool link = allBox.Contains(x, y) || clearBox.Contains(x, y);
            if (h >= 0 && (lines[h].Note != null || lines[h].Row != null && lines[h].Row.Path == null)) h = -1;
            if (h != hover || link) { hover = h; Invalidate(); }
            Cursor = link || h >= 0 ? Cursors.Hand : Cursors.Default;
        }
        protected override void OnMouseLeave(EventArgs e) { hover = -1; Invalidate(); }

        protected override void OnMouseClick(MouseEventArgs e)
        {
            if (cat == null) return;
            float x = X(e), y = Y(e);
            if (allBox.Contains(x, y) || clearBox.Contains(x, y)) { cat.Checked = allBox.Contains(x, y); cat.Picks.Clear(); Tick(); return; }   // what you chose to always keep stays kept
            int i = At(y); if (i < 0 || lines[i].Note != null) return;
            var l = lines[i];
            if (l.More != null) { all.Add(l.Pile); Lay(); return; }
            if (l.Row == null)
            {
                if (x >= 32) { if (!open.Remove(l.Pile)) open.Add(l.Pile); Lay(); return; }
                string t = Chats.Token(l.Pile);
                if (cat.Checked)   // the whole item was ticked: leave this pile out, keep the others
                {
                    cat.Checked = false; cat.Picks.Clear();
                    foreach (var p in rows.Select(r => r.Pile).Distinct()) if (p != l.Pile) cat.Picks.Add(Chats.Token(p));
                }
                else if (!cat.Picks.Remove(t)) { foreach (var r in In(l.Pile)) if (r.Path != null) cat.Picks.Remove(r.Path); cat.Picks.Add(t); }
                Tick(); return;
            }
            if (l.Row.Path == null) return;
            if (Kept(l.Row) && !Custom.Skip.Contains(l.Row.Path)) return;   // a folder around it is kept: that decides
            if (Kept(l.Row) || PileOn(l.Pile))   // in a ticked pile, unticking one keeps it for good; ticking it again undoes that
            {
                Custom.SetSkipped(l.Row.Path, !Kept(l.Row)); Invalidate(); if (Changed != null) Changed(this, EventArgs.Empty); return;
            }
            if (!cat.Picks.Remove(l.Row.Path)) cat.Picks.Add(l.Row.Path);
            Tick();
        }
        void Tick() { Invalidate(); if (TickChanged != null) TickChanged(this, EventArgs.Empty); }

        static void Box(Graphics g, float x, float y, int state)   // 0 off, 1 some, 2 on
        {
            var box = new RectangleF(x, y, 15, 15);
            using (var p = Theme.Round(box, 2))
            {
                if (state == 0) { using (var pen = new Pen(Theme.Ink, 1.5f)) g.DrawPath(pen, p); return; }
                using (var b = new SolidBrush(Theme.Orange)) g.FillPath(b, p);
            }
            if (state == 1) using (var b = new SolidBrush(Theme.OnOrange)) g.FillRectangle(b, x + 3.5f, y + 6.5f, 8, 2f);
            else using (var pen = new Pen(Theme.OnOrange, 2f)) g.DrawLines(pen, new[] { new PointF(x + 3.5f, y + 7.5f), new PointF(x + 6.5f, y + 10.5f), new PointF(x + 11.5f, y + 4.5f) });
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = Begin(e); g.Clear(Theme.Pane); if (cat == null) return;
            float w = LW, y = BarH;
            var nowrap = new StringFormat { Trimming = StringTrimming.EllipsisCharacter, FormatFlags = StringFormatFlags.NoWrap };
            string state = cat.Checked ? "Untick what should always stay" : cat.Partial ? (cat.PickBytes < 0 ? "Measuring\u2026" : Engine.Fmt(cat.PickBytes) + " ticked") : "Tick what to delete";
            using (var b = new SolidBrush(Theme.Ink)) g.DrawString(state, fDo, b, new RectangleF(3, 3, w - 150, 22), nowrap);
            var cs = g.MeasureString("Untick all", fBar); var al = g.MeasureString("Tick all", fBar);
            bool some0 = cat != null && (cat.Checked || cat.Partial), all0 = cat != null && !cat.Checked;
            clearBox = some0 ? new RectangleF(w - cs.Width - 2, 4, cs.Width + 2, 22) : RectangleF.Empty; float ax = some0 ? clearBox.X - 16 : w;
            allBox = all0 ? new RectangleF(ax - al.Width - 2, 4, al.Width + 2, 22) : RectangleF.Empty;
            using (var b = new SolidBrush(Theme.Ink)) using (var pen = new Pen(Theme.Ink))
            {
                if (all0) { g.DrawString("Tick all", fBar, b, allBox.X + 1, 6); g.DrawLine(pen, allBox.X + 2, 25, allBox.Right - 2, 25); }
                if (some0) { g.DrawString("Untick all", fBar, b, clearBox.X + 1, 6); g.DrawLine(pen, clearBox.X + 2, 25, clearBox.Right - 2, 25); }
            }
            if (cat != null && !cat.Checked && !cat.Partial && (rows != null && order.Count > 1)) using (var b = new SolidBrush(Theme.Soft)) g.DrawString("biggest first", fSub, b, 3 + g.MeasureString(state, fDo).Width + 2, 7);
            using (var pen = new Pen(Theme.Line)) g.DrawLine(pen, 0, BarH - 1, w, BarH - 1);
            for (int i = 0; i < lines.Count; y += lines[i].H, i++)
            {
                var l = lines[i];
                if (l.Note != null) { using (var b = new SolidBrush(Theme.Soft)) g.DrawString(l.Note, fSub, b, new RectangleF(4, y + 9, w - 8, 18), nowrap); continue; }
                if (l.More != null)
                {
                    var ms = g.MeasureString(l.More, fBar); using (var b = new SolidBrush(Theme.Ink)) g.DrawString(l.More, fBar, b, 53, y + 7);
                    using (var pen = new Pen(Theme.Ink)) g.DrawLine(pen, 55, y + 25, 52 + ms.Width, y + 25);
                    using (var pen = new Pen(Theme.Line)) g.DrawLine(pen, 0, y + l.H - 1, w, y + l.H - 1);
                    continue;
                }
                if (i == hover) using (var b = new SolidBrush(Theme.Hover)) g.FillRectangle(b, 0, y, w, l.H - 1);
                using (var pen = new Pen(Theme.Line)) g.DrawLine(pen, l.Row == null ? 0 : 30, y + l.H - 1, w, y + l.H - 1);
                if (l.Row == null)
                {
                    var mine = In(l.Pile).ToList(); long old = mine.Where(r => !Kept(r)).Sum(r => r.Old); int n = mine.Count(r => !Kept(r));
                    bool on = PileOn(l.Pile), some = on ? mine.Any(Kept) : mine.Any(RowOn);
                    Box(g, 6, y + 15, n == 0 ? 0 : on && !some ? 2 : some ? 1 : 0);
                    string name = l.Pile == Pile.Helpers ? "Logs AI helpers made while working" : l.Pile == Pile.Extras ? "Undo history and saved results" : n + (n == 1 ? " old chat" : " old chats");
                    string sub = l.Pile == Pile.Helpers ? "Your chats stay. You'll hardly ever need these." : l.Pile == Pile.Extras ? "Your chats stay. You lose undo for old AI edits." : "They go to the Recycle Bin until you empty it.";
                    string size = Engine.Fmt(old); var sm = g.MeasureString(size, fPile);
                    using (var b = new SolidBrush(Theme.Ink)) { g.DrawString(name, fPile, b, new RectangleF(30, y + 4, w - 58 - sm.Width, 21), nowrap); g.DrawString(size, fPile, b, w - sm.Width - 22, y + 12); }
                    using (var b = new SolidBrush(l.Pile == Pile.Chats ? Theme.OrangeDeep : Theme.Soft)) g.DrawString(sub, fSub, b, new RectangleF(30, y + 23, w - 58 - sm.Width, 18), nowrap);
                    using (var pen = new Pen(i == hover ? Theme.Ink : Theme.Soft, 1.6f) { StartCap = LineCap.Round, EndCap = LineCap.Round })
                    {
                        float cx = w - 9, cy = y + 22;   // pointing down when open
                        g.DrawLines(pen, open.Contains(l.Pile) ? new[] { new PointF(cx - 5, cy - 2), new PointF(cx, cy + 3), new PointF(cx + 5, cy - 2) } : new[] { new PointF(cx - 2, cy - 5), new PointF(cx + 3, cy), new PointF(cx - 2, cy + 5) });
                    }
                }
                else
                {
                    var r = l.Row; bool kept = Kept(r);
                    bool fixedKeep = kept && !Custom.Skip.Contains(r.Path, StringComparer.OrdinalIgnoreCase);   // a folder around it is kept
                    if (r.Path != null && !fixedKeep) Box(g, 30, y + 13, RowOn(r) ? 2 : 0);
                    string size = Engine.Fmt(r.Old); var sm = g.MeasureString(size, fName);
                    using (var b = new SolidBrush(kept ? Theme.Soft : Theme.Ink)) { g.DrawString(r.Title ?? "\u2026", fName, b, new RectangleF(54, y + 4, w - 64 - sm.Width, 20), nowrap); g.DrawString(size, fName, b, w - sm.Width, y + 4); }
                    string sub = (fixedKeep ? "You kept its whole folder  \u00b7  " : kept ? "Kept by you  \u00b7  " : "") + (r.Where ?? "Claude Code") + "  \u00b7  used " + FolderSummary.Ago(r.Used);
                    using (var b = new SolidBrush(Theme.Soft)) g.DrawString(sub, fSub, b, new RectangleF(54, y + 21, w - 58, 18), nowrap);
                }
            }
        }
    }
}
