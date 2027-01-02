// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// What the last clean put in the Recycle Bin, item by item, so one click puts it back, or frees the space of just that.
// The record names each item's own entry in the bin. An entry is used only while it's still exactly the one recorded:
// what you restored, emptied or deleted yourself is never touched.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;

namespace SpaceHunter
{
    class Binned { public string Info, From; public long Size, When; public string Data { get { return Path.Combine(Path.GetDirectoryName(Info), "$R" + Path.GetFileName(Info).Substring(2)); } } }

    static class LastClean
    {
        static string FilePath { get { return Path.Combine(Engine.AppDir, "last-clean.txt"); } }
        static readonly object gate = new object();
        static HashSet<string> before, sent; static List<Binned> now; public static volatile bool Noted;   // the running clean's record is written
        public static DateTime At;   // when the recorded clean ran
        public static volatile bool Busy;       // things are being put back, or emptied
        public static volatile bool Cleaning;   // a clean is running: the two never overlap

        // A clean starts: what's in the bins already isn't ours.
        public static void Begin()
        {
            lock (gate) { before = new HashSet<string>(Infos(), StringComparer.OrdinalIgnoreCase); sent = new HashSet<string>(StringComparer.OrdinalIgnoreCase); now = new List<Binned>(); Noted = false; }
        }
        public static void Sent(string path) { lock (gate) if (sent != null) sent.Add(path); }

        static IEnumerable<string> Infos()
        {
            var l = new List<string>(); foreach (var d in Bin.Dirs()) try { l.AddRange(Directory.GetFiles(d, "$I*")); } catch { }
            return l;
        }

        // After each item: the entries that are new and hold something this clean sent there. Written down at once, so a
        // clean that's cut short can be put back too. A clean that puts nothing in the bin leaves the last record as it is.
        public static void Collect()
        {
            lock (gate)
            {
                if (sent == null || sent.Count == 0) return;
                foreach (var info in Infos())
                {
                    if (!before.Add(info)) continue;
                    var b = Look(info); if (b != null && sent.Contains(b.From.TrimEnd('\\'))) now.Add(b);
                }
                if (now.Count == 0) return;
                At = DateTime.Now;
                try
                {
                    Directory.CreateDirectory(Engine.AppDir);
                    File.WriteAllLines(FilePath, new[] { "v1|" + At.ToString("s", CultureInfo.InvariantCulture) }.Concat(now.Select(n => n.Info + "|" + n.Size + "|" + n.When + "|" + n.From)).ToArray()); Noted = true;
                }
                catch { Noted = false; }
            }
        }

        static Binned Look(string info)
        {
            try
            {
                var b = File.ReadAllBytes(info); string was = Engine.BinName(info); if (was == null) return null;
                return new Binned { Info = info, From = was, Size = Math.Max(0, BitConverter.ToInt64(b, 8)), When = BitConverter.ToInt64(b, 16) };
            }
            catch { return null; }
        }

        // Only what is still in the bin, and still the very item recorded.
        public static List<Binned> Still()
        {
            var l = new List<Binned>();
            try
            {
                string f = FilePath; if (!File.Exists(f)) return l;
                var dirs = new HashSet<string>(Bin.Dirs().Select(d => d.TrimEnd('\\')), StringComparer.OrdinalIgnoreCase);
                var lines = File.ReadAllLines(f); DateTime at; if (lines.Length == 0 || !lines[0].StartsWith("v1|") || !DateTime.TryParse(lines[0].Substring(3), CultureInfo.InvariantCulture, DateTimeStyles.None, out at)) return l;
                At = at;
                foreach (var line in lines.Skip(1))
                {
                    var p = line.Split(new[] { '|' }, 4); long size, when; if (p.Length < 4 || !long.TryParse(p[1], out size) || !long.TryParse(p[2], out when)) continue;
                    if (!dirs.Contains(Path.GetDirectoryName(p[0]))) continue;   // only ever your own bins
                    var b = Look(p[0]); if (b == null || b.When != when || b.From != p[3]) continue;
                    if (Directory.Exists(b.Data) || File.Exists(b.Data)) l.Add(b);
                }
            }
            catch { }
            return l;
        }

        // Only what you were shown, as far as it's still there: another clean may have been recorded since.
        static List<Binned> Of(List<Binned> shown) { var l = Still(); return shown == null ? l : l.Where(b => shown.Any(s => s.When == b.When && s.Info.Equals(b.Info, StringComparison.OrdinalIgnoreCase))).ToList(); }

        public class Outcome
        {
            public int Back, Left; public bool Taken; public long Bytes;
            public string Say()
            {
                string a = Back == 0 ? "Nothing could be put back" : "Put back " + Back.ToString("N0") + (Back == 1 ? " item, " : " items, ") + Engine.Fmt(Bytes);
                return Left == 0 ? a : a + ". " + Left.ToString("N0") + (Left == 1 ? " stays" : " stay") + " in the bin: " + (Taken ? "something else is in its place now" : "Windows couldn't move " + (Left == 1 ? "it" : "them"));
            }
        }

        // Each thing back to where it was. Nothing is ever written over: when something has taken its place, it stays in
        // the bin. A folder that exists again gets back what it's missing.
        public static Outcome PutBack(List<Binned> shown = null)
        {
            var o = new Outcome();
            foreach (var b in Of(shown).OrderByDescending(x => x.When))
            {
                bool ok = false;
                try
                {
                    string to = b.From.TrimEnd('\\'), up = Path.GetDirectoryName(to);
                    if (up != null && !OutOfReach(up))
                    {
                        Directory.CreateDirectory(up.Length < 240 ? up : Lp(up));
                        ok = Directory.Exists(b.Data) ? Folder(b.Data, to) : MoveFileExW(Lp(b.Data), Lp(to), 0);
                    }
                    if (ok) { try { File.Delete(b.Info); } catch { } }
                }
                catch { }
                if (ok) { o.Back++; o.Bytes += b.Size; } else { o.Left++; string at = b.From.TrimEnd('\\'); o.Taken |= File.Exists(at) || Directory.Exists(at); }
            }
            try { SHUpdateRecycleBinIcon(); } catch { }
            if (o.Back > 0) Engine.Log("PUT BACK " + o.Back + " items (" + Engine.Fmt(o.Bytes) + ") from the Recycle Bin" + (o.Left > 0 ? "; " + o.Left + " left there" : ""));
            return o;
        }

        static bool Folder(string from, string to)
        {
            if (File.Exists(to)) return false;
            if (!Directory.Exists(to)) return MoveFileExW(Lp(from), Lp(to), 0);
            if ((new DirectoryInfo(to).Attributes & FileAttributes.ReparsePoint) != 0) return false;   // a link now: never through it
            bool all = true;
            foreach (var i in new DirectoryInfo(from).GetFileSystemInfos())
            {
                string t = to + "\\" + i.Name; bool dir = (i.Attributes & FileAttributes.Directory) != 0 && (i.Attributes & FileAttributes.ReparsePoint) == 0;
                all &= dir ? Folder(i.FullName, t) : MoveFileExW(Lp(i.FullName), Lp(t), 0);
            }
            if (all) try { Directory.Delete(from); } catch { all = false; }
            return all;
        }

        // Windows' own folders and installed apps: nothing is put there, whatever the record says.
        static bool OutOfReach(string dir)
        {
            string at = dir; while (at != null && !Directory.Exists(at)) at = Path.GetDirectoryName(at);
            if (at == null) return true;
            string real = Links.Real(at); real = (real ?? at).TrimEnd('\\') + dir.Substring(at.TrimEnd('\\').Length);
            return new[] { Engine.W, Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86) }
                .Any(k => !string.IsNullOrEmpty(k) && (real + "\\").StartsWith(k.TrimEnd('\\') + "\\", StringComparison.OrdinalIgnoreCase));
        }

        // Frees the space of just these. Everything else in the bin stays.
        public static long EmptyThese(List<Binned> shown = null)
        {
            var these = Of(shown); if (these.Count == 0) return 0;
            var cnt = new Counter(); Engine.EmptyBin(cnt, null, new HashSet<string>(these.Select(b => b.Info), StringComparer.OrdinalIgnoreCase));
            Engine.Log("CLEANED " + Engine.Fmt(cnt.Bytes) + ", " + cnt.Files.ToString("N0") + " files; the last clean's own things, emptied from the Recycle Bin");
            return cnt.Bytes;
        }

        static string Lp(string p) { return p.StartsWith(@"\\?\") ? p : @"\\?\" + p; }
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool MoveFileExW(string from, string to, int flags);   // 0: same disk only, never over something
        [DllImport("shell32.dll")] static extern int SHUpdateRecycleBinIcon();
    }
}
