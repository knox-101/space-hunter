// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// What the last clean put in the Trash, item by item, so one click puts it back, or frees the space of just that.
// Each one is known by its place in the Trash and its own number on the disk, so it's used only while it's still exactly
// the thing recorded: what you put back, emptied or deleted yourself is never touched.

import Foundation

struct Binned {
    let at: String       // its path in the Trash
    let from: String     // where it was
    let size: Int64
    let node: UInt64     // its own number on the disk
}

enum LastClean {
    struct Outcome {
        var back = 0, left = 0
        var bytes: Int64 = 0
        var blocked = false
        var said: String {
            if back == 0 && blocked { return LastClean.blockedLine }
            let a: String = back == 0 ? "Nothing could be put back" : "Put back \(back) item" + (back == 1 ? ", " : "s, ") + Engine.fmt(bytes)
            if left == 0 { return a }
            return a + ". \(left) stay" + (left == 1 ? "s" : "") + " in the Trash: " + (blocked ? "macOS didn't allow it" : "something else is in its place now")
        }
    }
    static let blockedLine = "macOS doesn't let Space Hunter open the Trash. In the Trash itself, right-click a thing and choose Put Back."

    private static let file = "last-clean.txt"
    private static let lock = NSLock()
    private static var now: [Binned] = []
    private static var on = false
    private(set) static var when = Date.distantPast   // when the recorded clean ran

    static func begin() { lock.lock(); now = []; on = true; lock.unlock() }

    static func sent(_ url: URL, _ to: URL, _ size: Int64) {
        lock.lock(); defer { lock.unlock() }
        if !on { return }
        var st = stat()
        let n: UInt64 = lstat(to.path, &st) == 0 ? UInt64(st.st_ino) : 0   // 0: macOS wouldn't say
        now.append(Binned(at: to.path, from: Paths.plain(url.path), size: size, node: n))
    }

    // After each item, so a clean that's cut short can be put back too. A clean that puts nothing in the Trash leaves the
    // last record as it is.
    static func note() {
        lock.lock(); defer { lock.unlock() }
        if !on || now.isEmpty { return }
        when = Date()
        // a name can hold anything but "/" and a line break would split its record: such a thing stays in the Trash only
        let good: [Binned] = now.filter { !$0.at.contains("\n") && !$0.from.contains("\n") }
        let lines: [String] = ["v1|" + ISO8601DateFormatter().string(from: when)] + good.map { "\($0.size)|\($0.node)|\($0.at.utf8.count)|" + $0.at + "|" + $0.from }
        Store2.write(file, lines)
    }
    static func end() { note(); lock.lock(); on = false; now = []; lock.unlock() }

    // Only what is still in the Trash, and still the very thing recorded.
    static func still() -> [Binned] {
        lock.lock(); defer { lock.unlock() }
        guard let lines = Store2.read(file), let first = lines.first, first.hasPrefix("v1|"),
              let d = ISO8601DateFormatter().date(from: String(first.dropFirst(3))) else { return [] }
        when = d
        return lines.dropFirst().compactMap { (line: String) -> Binned? in
            guard let b = parse(line), inTrash(b.at) else { return nil }
            var st = stat()
            if lstat(b.at, &st) == 0 { return b.node != 0 && UInt64(st.st_ino) == b.node ? b : nil }   // not seen back then: can't be told from another with its name
            return errno == EPERM || errno == EACCES ? b : nil   // there as far as we know; macOS won't let us look
        }
    }

    private static func parse(_ line: String) -> Binned? {
        let k: [Substring] = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
        guard k.count == 4, let size = Int64(k[0]), let node = UInt64(k[1]), let n = Int(k[2]) else { return nil }
        let rest: [UInt8] = Array(k[3].utf8)
        guard n > 0, rest.count > n + 1, rest[n] == 0x7C else { return nil }
        let at = String(decoding: rest[0..<n], as: UTF8.self)
        let from = String(decoding: rest[(n + 1)...], as: UTF8.self)
        return from.hasPrefix("/") && at.hasPrefix("/") ? Binned(at: at, from: from, size: size, node: node) : nil
    }

    // only ever your own Trash folders
    private static func inTrash(_ p: String) -> Bool {
        if p.contains("/../") { return false }
        return p.hasPrefix(Engine.fm.homeDirectoryForCurrentUser.path + "/.Trash/") || p.contains("/.Trashes/\(getuid())/")
    }

    // Each thing back to where it was. Nothing is ever written over: when something has taken its place, it stays in the
    // Trash. A folder that exists again gets back what it's missing.
    static func putBack() -> Outcome {
        var o = Outcome()
        for b in still().reversed() {
            var ok = false
            let up: String = Paths.parent(b.from)
            if !outOfReach(up) {
                try? Engine.fm.createDirectory(atPath: up, withIntermediateDirectories: true)
                ok = isFolder(b.at) ? folder(b.at, b.from) : move(b.at, b.from)
                if !ok && (errno == EPERM || errno == EACCES) { o.blocked = true }
            }
            if ok { o.back += 1; o.bytes += b.size } else { o.left += 1 }
        }
        if o.back > 0 { Engine.log("PUT BACK \(o.back) items (\(Engine.fmt(o.bytes))) from the Trash" + (o.left > 0 ? "; \(o.left) left there" : "")) }
        return o
    }

    private static func isFolder(_ p: String) -> Bool {
        var st = stat()
        return lstat(p, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }
    private static func isThere(_ p: String) -> Bool { var st = stat(); return lstat(p, &st) == 0 }

    // never over something: macOS itself refuses, and where a disk can't promise that, it's checked first
    private static func move(_ from: String, _ to: String) -> Bool {
        if isThere(to) { errno = EEXIST; return false }
        if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return true }
        if errno == ENOTSUP && !isThere(to) { return rename(from, to) == 0 }
        return false
    }

    private static func folder(_ from: String, _ to: String) -> Bool {
        if !isThere(to) { return move(from, to) }
        if !isFolder(to) { errno = EEXIST; return false }   // a file, or a link: never through it
        guard let items = try? Engine.fm.contentsOfDirectory(atPath: from) else { errno = EPERM; return false }
        var all = true
        for n in items where n != ".DS_Store" {
            let a: String = from + "/" + n, b: String = to + "/" + n
            let ok: Bool = isFolder(a) ? folder(a, b) : move(a, b)
            if !ok { all = false }
        }
        if !all { errno = EEXIST; return false }
        unlink(from + "/.DS_Store")
        return rmdir(from) == 0
    }

    // macOS's own folders and installed apps: nothing is put there, whatever the record says
    private static func outOfReach(_ dir: String) -> Bool {
        if dir.contains("/../") { return true }
        var at: String = dir
        while at.count > 1 && !isThere(at) { at = Paths.parent(at) }
        let real: String = (Engine.realPath(at) ?? at) + String(dir.dropFirst(at.count))
        return real == "/" || ["/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/opt", "/etc", "/cores"].contains { Paths.under(real, $0) }
    }

    // Frees the space of just these. Everything else in the Trash stays.
    static func emptyThese() -> Int64 {
        var bytes: Int64 = 0, files: Int64 = 0
        for b in still() where b.node != 0 {   // only what is surely the thing recorded: there's no way back from this
            var size: Int64 = b.size, n: Int64 = 1
            if isFolder(b.at) {
                size = 0; n = 0
                Engine.walk(URL(fileURLWithPath: b.at), exclude: [], kept: [], cnt: Counter()) { (_: URL, s: Int64, _: Date) in size += s; n += 1 }
            }
            do { try Engine.fm.removeItem(atPath: b.at); bytes += size; files += n } catch { continue }
        }
        if files > 0 { Engine.log("CLEANED \(Engine.fmt(bytes)), \(files) files; the last clean's own things, emptied from the Trash") }
        return bytes
    }
}
