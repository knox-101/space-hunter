// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// Video render leftovers: the thousands of numbered pictures a video was put together from, found in any project folder.
// A run of pictures counts only when all of this is true: 100 or more in one unbroken count, all the same size, no camera
// data, and a video made after the last of them beside it or up to two folders above. Other runs are held back: listed,
// but only a tick of your own takes them.

import Foundation

struct FrameRun {
    var dir = "", stem = "", ext = "", project = ""
    var video: String? = nil
    var why: String? = nil          // nil when it may go, or the reason it stays
    var firm = false                // protected, or still being made: it can't be ticked at all. Any other reason can, one by one
    var count = 0
    var bytes: Int64 = 0
    var newest = Date.distantPast
    var key: String { dir + "/" + stem + "#" + ext }   // what a tick is set on
    var projectName: String { Paths.name(project) }
    var inside: String { dir.count > project.count + 1 ? String(dir.dropFirst(project.count + 1)) : Paths.name(dir) }
    func owns(_ u: URL) -> Bool {
        guard Paths.plain(u.deletingLastPathComponent().path) == dir, let p = Frames.split(u.lastPathComponent) else { return false }
        return p.stem.lowercased() == stem.lowercased() && p.ext.lowercased() == ext.lowercased()
    }
}

enum Frames {
    static let least = 100
    static let small: Int64 = 20_971_520
    private static let pictures: Set<String> = ["png", "jpg", "jpeg", "bmp"]
    private static let movies: Set<String> = ["mp4", "mov", "webm", "mkv", "avi", "m4v", "gif"]
    private static let camera = "^(IMG|DSC|_DSC|PXL|GOPR|G0|GH|MVI|DJI|WP_|P[0-9]|Screenshot|Scan|Photo)"
    // never looked into: programs' own folders and downloaded code
    private static let never: Set<String> = ["Library", "Applications", "node_modules", "site-packages", "dist-packages", "venv", "__pycache__", "steamapps"]
    private static let packages: Set<String> = ["app", "photoslibrary", "photolibrary", "aplibrary", "musiclibrary", "tvlibrary", "fcpbundle", "imovielibrary", "framework", "bundle", "xcodeproj", "xcassets"]
    private static let marks = ["package.json", "CLAUDE.md", "AGENTS.md", "README.md", "pyproject.toml", "requirements.txt", "Cargo.toml", "remotion.config.ts"]

    private(set) static var early = false        // the search ran out of time, so there may be more
    private(set) static var partly = false       // Desktop, Documents and Downloads were left out: looking there asks you for permission
    private static var found: [FrameRun]? = nil
    private static var at = Date.distantPast
    private static let gate = NSLock()
    private static let quick = NSLock()          // never held for long: the window asks for these two
    private static var stale = false
    private static var dirsNow: [String] = []
    static func forget() { quick.lock(); stale = true; quick.unlock() }   // after a clean, or when you measure again
    static var dirs: [String] { quick.lock(); defer { quick.unlock() }; return dirsNow }   // the folders they were last found in

    // "shot_0001.png": its name, its number and its ending
    static func split(_ name: String) -> (stem: String, number: Int, ext: String)? {
        guard let dot = name.lastIndex(of: "."), pictures.contains(name[name.index(after: dot)...].lowercased()) else { return nil }
        let body: Substring = name[..<dot]
        let digits: String = String(body.reversed().prefix(9).prefix { $0 >= "0" && $0 <= "9" }.reversed())
        guard let n = Int(digits) else { return nil }
        return (String(body.dropLast(digits.count)), n, String(name[dot...]))
    }

    // what's directly in a folder, links left out; nil when it can't be read
    private static func list(_ dir: String) -> (files: [String], subs: [String])? {
        guard let d = opendir(dir) else { return nil }
        defer { closedir(d) }
        var files: [String] = [], subs: [String] = []
        while let e = readdir(d) {
            let type: Int32 = Int32(e.pointee.d_type)
            let room: Int = Int(e.pointee.d_namlen) + 1
            let name: String = withUnsafePointer(to: &e.pointee.d_name) { p in
                p.withMemoryRebound(to: CChar.self, capacity: room) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            if type == Int32(DT_DIR) { subs.append(name) } else if type == Int32(DT_REG) { files.append(name) }
        }
        return (files, subs)
    }

    // The whole search takes a while, so ticks reuse it; each run is looked at again before anything is deleted.
    static func find(_ stop: @escaping () -> Bool) -> [FrameRun] {
        gate.lock(); defer { gate.unlock() }
        quick.lock(); let again = stale; stale = false; quick.unlock()
        if !again, let f = found, Date().timeIntervalSince(at) < 1800 { return f }
        let start = Date()
        let tops: [String] = places()
        let lock = NSLock()
        var all: [FrameRun] = []
        var late = false
        DispatchQueue.concurrentPerform(iterations: tops.count) { i in
            var next: [String] = [tops[i]]
            while let dir = next.popLast() {
                if stop() { return }
                if Date().timeIntervalSince(start) > 180 { lock.lock(); late = true; lock.unlock(); return }   // a very slow disk never holds up the rest
                guard let l = list(dir) else { continue }
                for s in l.subs where !s.hasPrefix(".") && !never.contains(s) && !packages.contains((s as NSString).pathExtension.lowercased()) { next.append(dir + "/" + s) }
                if l.files.count < least { continue }
                let got: [FrameRun] = runs(dir, l.files)
                if !got.isEmpty { lock.lock(); all += got; lock.unlock() }
            }
        }
        all.sort { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.key < $1.key }
        early = late
        if stop() { forget() } else {
            found = all; at = Date()
            quick.lock(); dirsNow = Array(Set(all.map { $0.dir })); quick.unlock()
        }
        return all
    }

    // Your own folders. Desktop, Documents and Downloads only when macOS already lets the app see everything: looking there
    // otherwise brings up a question you didn't ask for.
    private static func places() -> [String] {
        let home: String = Engine.home.path
        if TestHome.dir != nil { partly = false; return [Paths.plain(home)] }
        let open: Bool = (try? Engine.fm.contentsOfDirectory(atPath: Engine.fm.homeDirectoryForCurrentUser.path + "/.Trash")) != nil
        partly = !open
        let shy: Set<String> = ["Desktop", "Documents", "Downloads", "Pictures", "Music"]
        let subs: [String] = list(home)?.subs ?? []
        return subs.filter { !$0.hasPrefix(".") && !never.contains($0) && (open || !shy.contains($0)) }.map { Paths.plain(home) + "/" + $0 }
    }

    // Looked at afresh, for the moment before deleting.
    static func again(_ r: FrameRun) -> FrameRun? {
        guard let l = list(r.dir) else { return nil }
        return runs(r.dir, l.files).first { $0.key == r.key }
    }

    private struct Pic { let name: String; let number: Int; var size: Int64 = 0; var wrote = Date.distantPast; var age = Date.distantPast }

    private static func runs(_ dir: String, _ names: [String]) -> [FrameRun] {
        var groups: [String: [Pic]] = [:]
        var first: [String: (stem: String, ext: String)] = [:]
        for n in names {
            guard let p = split(n) else { continue }
            let k: String = (p.stem + "|" + p.ext).lowercased()
            groups[k, default: []].append(Pic(name: n, number: p.number))
            if first[k] == nil { first[k] = (p.stem, p.ext) }
        }
        var out: [FrameRun] = []
        for (k, g) in groups where g.count >= least {
            guard let w = first[k], w.stem.range(of: camera, options: [.regularExpression, .caseInsensitive]) == nil else { continue }
            var run: [Pic] = g.sorted { $0.number < $1.number }
            let numbers: Int = Set(run.map { $0.number }).count
            if Double(numbers) < 0.95 * Double(run[run.count - 1].number - run[0].number + 1) { continue }   // gaps: picked stills or a photo folder, not a video's frames
            var bytes: Int64 = 0
            var away = false
            for i in run.indices {
                let u = URL(fileURLWithPath: dir + "/" + run[i].name)
                guard let v = try? u.resourceValues(forKeys: Set(Engine.keys)) else { continue }
                run[i].size = Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0)
                run[i].wrote = v.contentModificationDate ?? Date.distantPast
                run[i].age = Engine.ageDate(v)
                bytes += run[i].size
                if run[i].size == 0 && (v.fileSize ?? 0) > 0 { away = true; break }   // kept online only: looking inside would download it
            }
            if away || bytes < small { continue }
            var shape: String? = nil
            var same = true
            for i in 0..<8 where same {
                let s: String? = size(dir + "/" + run[i * (run.count - 1) / 7].name)
                if s == nil || (shape != nil && s != shape) { same = false }
                shape = s
            }
            if !same { continue }
            var r = FrameRun(dir: dir, stem: w.stem, ext: w.ext, project: projectOf(dir))
            r.count = run.count; r.bytes = bytes
            r.newest = run.map { $0.wrote }.max() ?? Date.distantPast
            r.video = videoAfter(r)
            let last: Date = run.map { $0.age }.max() ?? Date.distantFuture
            if Keep.isKept(dir, Keep.all + Keep.builtIn) || Custom.isSkipped(dir, Custom.skip) { r.why = "You protect this folder"; r.firm = true }
            else if last > Date().addingTimeInterval(-3600) { r.why = "Changed in the last hour"; r.firm = true }
            else if saved(r, run[0].name) { r.why = "Part of the project: saved in its git history" }
            else if let used = usedIn(r) { r.why = "May be part of the project: it's in \u{201C}\(used)\u{201D}" }
            else if r.video == nil { r.why = "No finished video after these yet" }
            out.append(r)
        }
        return out
    }

    // Pictures the project itself is made of, not leftovers: in a folder websites, apps and AI training read from...
    private static let used: Set<String> = ["public", "static", "assets", "asset", "src", "source", "sources", "www", "resources", "res", "data", "dataset", "datasets", "train", "training", "input", "inputs", "raw", "footage", "plates", "originals", "scans"]
    private static func usedIn(_ r: FrameRun) -> String? {
        if r.dir.count <= r.project.count { return nil }
        return r.dir.dropFirst(r.project.count + 1).split(separator: "/").map { String($0) }.first { used.contains($0.lowercased()) }
    }
    // ...or saved in its git history (git lists every saved file in .git/index).
    private static func saved(_ r: FrameRun, _ first: String) -> Bool {
        var git: String = r.project + "/.git"
        var isDir: ObjCBool = false
        if !Engine.fm.fileExists(atPath: git, isDirectory: &isDir) { return false }
        if !isDir.boolValue {
            guard let t = try? String(contentsOfFile: git, encoding: .utf8) else { return true }
            let to: String = t.replacingOccurrences(of: "gitdir:", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            git = to.hasPrefix("/") ? to : r.project + "/" + to
        }
        if !Engine.fm.fileExists(atPath: git + "/index") { return false }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: git + "/index")) else { return true }   // can't tell: then it isn't offered
        if data.count > 8 && data[7] == 4 { return true }   // that version shortens the names
        let inner: String = String(r.dir.dropFirst(r.project.count)) + "/" + first
        let rel = String(inner.dropFirst())
        return [rel, rel.precomposedStringWithCanonicalMapping].contains { data.range(of: Data($0.utf8)) != nil }
    }

    private static func hits(_ pattern: String, _ s: String) -> [[String]] {
        guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = s as NSString
        return rx.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
            (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
        }
    }
    private static func bare(_ n: String) -> String { String(n.drop { $0 == "0" }) }

    // A video named after something else doesn't show these were used: shot02.mp4 beside the folder shot01, or ceremony.mp4
    // when there is a folder "ceremony" next to this one. Every folder between the video and the frames counts
    // (shot01/beauty), and a trial render shows nothing either.
    private static func forAnother(_ r: FrameRun, _ video: String, _ at: String) -> Bool {
        if !hits("(?<![a-z])(preview|test|draft|wip|sample|playblast)(?![a-z])", video).isEmpty { return true }
        var path: [String] = [r.dir]
        var d: String = Paths.parent(r.dir)
        while d.count > at.count { path.append(d); d = Paths.parent(d) }
        for name in path.map({ Paths.name($0) }) + [r.stem] {
            for m in hits("([a-z]+)[ _.-]?([0-9]+)", name) {
                let n: [String] = hits("(?<![a-z])" + NSRegularExpression.escapedPattern(for: m[1]) + "[ _.-]?([0-9]+)", video).map { bare($0[1]) }
                if !n.isEmpty && !n.contains(bare(m[2])) { return true }
            }
        }
        let low: String = video.lowercased()
        if path.contains(where: { low.contains(Paths.name($0).lowercased()) }) { return false }
        for own in path {
            guard let l = list(Paths.parent(own)) else { return true }
            if l.subs.contains(where: { $0 != Paths.name(own) && $0.count >= 4 && low.contains($0.lowercased()) }) { return true }
        }
        return false
    }

    private static func isHomeOrPersonal(_ p: String) -> Bool { p == Paths.plain(Engine.home.path) || Engine.personal.contains { Paths.plain($0) == p } }

    private static func videoAfter(_ r: FrameRun) -> String? {
        var dir: String = r.dir
        for up in 0..<3 {
            if dir.count <= 1 { return nil }
            if up > 0 && (dir.count < r.project.count || isHomeOrPersonal(dir)) { return nil }   // not just any video on your Desktop
            var best: (path: String, size: Int64)? = nil
            for n in list(dir)?.files ?? [] where movies.contains((n as NSString).pathExtension.lowercased()) {
                var st = stat()
                guard lstat(dir + "/" + n, &st) == 0, st.st_size > 102_400 else { continue }
                let wrote = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec))
                if wrote < r.newest.addingTimeInterval(-5) || forAnother(r, (n as NSString).deletingPathExtension, dir) { continue }
                if Int64(st.st_size) > (best?.size ?? 0) { best = (dir + "/" + n, Int64(st.st_size)) }
            }
            if let b = best { return b.path }
            dir = Paths.parent(dir)
        }
        return nil
    }

    // The project a folder belongs to: the nearest one above with git or a project file in it, or else two folders up.
    private static func projectOf(_ dir: String) -> String {
        var at2: String = dir
        var marked: String? = nil
        for _ in 0..<8 {
            if at2.count <= 1 || isHomeOrPersonal(at2) { break }
            if Engine.fm.fileExists(atPath: at2 + "/.git") { return at2 }
            if marked == nil && marks.contains(where: { Engine.fm.fileExists(atPath: at2 + "/" + $0) }) { marked = at2 }
            at2 = Paths.parent(at2)
        }
        if let m = marked { return m }
        func ok(_ p: String) -> Bool { p.count > 1 && !isHomeOrPersonal(p) && Paths.under(p, Paths.plain(Engine.home.path)) }
        let one: String = Paths.parent(dir), two: String = Paths.parent(one)
        return ok(two) && ok(one) ? two : ok(one) ? one : dir
    }

    // A picture's width and height from its first bytes; nil when it isn't one, or when a camera took it.
    private static func size(_ path: String) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        let b: [UInt8] = [UInt8]((try? h.read(upToCount: 65536)) ?? Data())
        let n: Int = b.count
        func said(_ from: Int, _ many: Int) -> String { b[from..<(from + many)].map { String($0) }.joined(separator: ",") }
        if n > 24 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 { return said(16, 8) }
        if n > 26 && b[0] == 0x42 && b[1] == 0x4D { return said(18, 8) }
        if n < 4 || b[0] != 0xFF || b[1] != 0xD8 { return nil }
        var i = 2
        while i + 9 < n && b[i] == 0xFF {
            if b[i + 1] == 0xE1 && b[i + 4] == 0x45 && b[i + 5] == 0x78 && b[i + 6] == 0x69 && b[i + 7] == 0x66 { return nil }   // Exif
            if b[i + 1] >= 0xC0 && b[i + 1] <= 0xC3 { return said(i + 5, 4) }
            i += 2 + (Int(b[i + 2]) << 8 | Int(b[i + 3]))
        }
        return nil
    }
}

// Package stores (uv, pnpm, conda) give one file several names: in the store and in each project. Its space comes back only
// when the last name goes, so it counts only when every one of them is in this item.
final class LinkSet {
    private final class One {
        let names: UInt64, size: Int64, path: String
        var here: UInt64 = 0
        init(_ names: UInt64, _ size: Int64, _ path: String) { self.names = names; self.size = size; self.path = path }
    }
    private let least: Int64
    private var all: [String: One] = [:]
    init(_ least: Int64) { self.least = least }
    static func of(_ c: Cat) -> LinkSet? { c.linked ? LinkSet(16_384) : c.isCustom ? LinkSet(1_048_576) : nil }

    func holds(_ u: URL, _ size: Int64) -> Bool {
        if size < least { return false }
        var st = stat()
        guard lstat(u.path, &st) == 0, st.st_nlink > 1 else { return false }
        let id: String = "\(st.st_dev):\(st.st_ino)"
        let o: One = all[id] ?? One(UInt64(st.st_nlink), size, u.path)
        all[id] = o
        o.here += 1
        return true
    }
    func settle(_ cnt: Counter) {
        for o in all.values where o.here >= o.names { cnt.put(o.path, o.size) }
        all = [:]
    }
}

// A project's version history is one thing: taking only its old parts breaks it. So in a folder you added, all of it stays
// while anything in that project is newer than the age.
final class LiveHistory {
    private let cutoff: Date
    private var known: [String: Bool] = [:]
    private let lock = NSLock()
    init(_ cutoff: Date) { self.cutoff = cutoff }

    func holds(_ path: String) -> Bool {
        let p: String = path + "/"
        var first: String.Index? = nil
        for n in ["/.git/", "/.hg/", "/.svn/"] {
            if let r = p.range(of: n), r.lowerBound < (first ?? p.endIndex) { first = r.lowerBound }
        }
        guard let at = first else { return false }
        let project = String(p[..<at])
        lock.lock(); defer { lock.unlock() }
        if let k = known[project] { return k }
        var any = false
        let cnt = Counter()
        let cut: Date = cutoff
        Engine.walk(URL(fileURLWithPath: project), exclude: [], kept: [], cnt: cnt) { (_: URL, _: Int64, d: Date) in
            if d >= cut { any = true; cnt.cancel = true }
        }
        known[project] = any
        return any
    }
}
