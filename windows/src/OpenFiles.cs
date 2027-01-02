// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// Files another program has open can't be deleted. They're left out of every figure while measuring, so a clean frees what
// it said it would, and the program that holds them is named: close it, and they're counted.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;

namespace SpaceHunter
{
    static class OpenFiles
    {
        public const long Least = 256 << 10;   // smaller ones don't change a figure, and asking about each would slow the scan
        // files that couldn't be deleted though nothing seemed to hold them (a program running from one, a virus scanner's own)
        static readonly Dictionary<string, KeyValuePair<long, DateTime>> refused = new Dictionary<string, KeyValuePair<long, DateTime>>(StringComparer.OrdinalIgnoreCase);

        public static bool Holds(string path, long size)
        {
            if (size < Least) return false;
            lock (refused) { KeyValuePair<long, DateTime> r; if (refused.TryGetValue(path, out r) && r.Key == size && r.Value > DateTime.UtcNow.AddHours(-12)) return true; }
            return Engine.InUse(path);
        }
        public static void Refused(string path, long size)
        {
            if (size < Least || Engine.InUse(path)) return;   // open now: asked again each time instead
            lock (refused) refused[path] = new KeyValuePair<long, DateTime>(size, DateTime.UtcNow);
        }

        // The programs holding these, by the name Windows shows for them: "Claude", "Claude and Chrome". Empty when it can't say.
        public static string Who(IEnumerable<string> paths)
        {
            uint session; var key = new StringBuilder(64); var files = paths.Take(24).ToArray();
            if (files.Length == 0) return "";
            try
            {
                if (RmStartSession(out session, 0, key) != 0) return "";
                try
                {
                    if (RmRegisterResources(session, (uint)files.Length, files, 0, IntPtr.Zero, 0, null) != 0) return "";
                    uint need, have = 0, why = 0; int r = RmGetList(session, out need, ref have, null, ref why);
                    if (r != 234 || need == 0) return "";
                    var info = new RM_PROCESS_INFO[need + 4]; have = (uint)info.Length;
                    if (RmGetList(session, out need, ref have, info, ref why) != 0) return "";
                    var names = info.Take((int)have).Select(p => { var n = (p.strAppName ?? "").Trim(); return n.EndsWith(".exe", StringComparison.OrdinalIgnoreCase) ? n.Substring(0, n.Length - 4) : n; }).Where(n => n.Length > 0 && n.Length < 40).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
                    return names.Count == 0 ? "" : names.Count == 1 ? names[0] : names.Count == 2 ? names[0] + " and " + names[1] : names[0] + " and other apps";
                }
                finally { RmEndSession(session); }
            }
            catch { return ""; }
        }

        [StructLayout(LayoutKind.Sequential)] struct RM_UNIQUE_PROCESS { public int id; public System.Runtime.InteropServices.ComTypes.FILETIME start; }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct RM_PROCESS_INFO
        {
            public RM_UNIQUE_PROCESS Process;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string strAppName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string strServiceShortName;
            public int ApplicationType; public uint AppStatus; public uint TSSessionId;
            [MarshalAs(UnmanagedType.Bool)] public bool bRestartable;
        }
        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] static extern int RmStartSession(out uint session, int flags, StringBuilder key);
        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] static extern int RmRegisterResources(uint session, uint n, string[] files, uint apps, IntPtr a, uint services, string[] s);
        [DllImport("rstrtmgr.dll")] static extern int RmGetList(uint session, out uint need, ref uint have, [In, Out] RM_PROCESS_INFO[] info, ref uint why);
        [DllImport("rstrtmgr.dll")] static extern int RmEndSession(uint session);
    }
}
