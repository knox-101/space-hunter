// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// What grew on a disk since the Storage map last measured it. Only said inside the map, never as an alert. The sizes of
// the big folders are kept in Space Hunter's own folder on this Mac; "Forget" on the map's line erases them.

import SwiftUI

struct Growth: Identifiable {
    let node: FolderNode
    let more: Int64
    var id: UUID { node.id }
}

enum Grew {
    static let small: Int64 = 209_715_200, worth: Int64 = 1_073_741_824   // folders under 200 MB aren't noted; growth under 1 GB isn't said
    struct Was { let size: Int64; let denied: Bool }

    private static var dir: URL {
        let d: URL = Store2.dir.appendingPathComponent("map")
        try? Engine.fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    // The same place measured the same way: a scan that couldn't see everything is never compared with one that could.
    private static func key(_ root: String) -> String {
        let open: Bool = (try? Engine.fm.contentsOfDirectory(atPath: Engine.fm.homeDirectoryForCurrentUser.path + "/.Trash")) != nil
        let name: String = root.replacingOccurrences(of: "[^A-Za-z0-9]", with: "-", options: .regularExpression)
        return name + (open ? "-full" : "-user")
    }
    private static func stamps() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMddHHmm"
        return f
    }

    // Compares a finished scan with the last one from an earlier day, then notes this one. Nil: nothing to compare with.
    static func since(_ root: FolderNode) -> (list: [Growth], when: Date)? {
        if TestRun.has("--grew") {   // test hook: made-up growth
            let top: [FolderNode] = Array(root.kids.prefix(3))
            return (top.enumerated().map { Growth(node: $0.element, more: Int64(8 - 3 * $0.offset) * worth + worth / 5) }, Date().addingTimeInterval(-12 * 86400))
        }
        let at: URL = dir
        let k: String = key(root.path) + "_"
        let f: DateFormatter = stamps()
        let names: [String] = ((try? Engine.fm.contentsOfDirectory(atPath: at.path)) ?? []).filter { $0.hasPrefix(k) && $0.hasSuffix(".txt") }
        let saved: [(name: String, when: Date)] = names.compactMap { (n: String) -> (name: String, when: Date)? in
            f.date(from: String(n.dropFirst(k.count).dropLast(4))).map { (n, $0) }
        }.sorted { $0.when > $1.when }
        let early: Date = Date().addingTimeInterval(-20 * 3600)
        var found: (list: [Growth], when: Date)? = nil
        if let old = saved.first(where: { $0.when < early }), let t = try? String(contentsOf: at.appendingPathComponent(old.name), encoding: .utf8) {
            var was: [String: Was] = [:]
            for line in t.split(separator: "\n") {
                let p: [Substring] = line.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
                if p.count == 3, let v = Int64(p[0]) { was[String(p[2])] = Was(size: v, denied: p[1] == "1") }
            }
            if !was.isEmpty { found = (compare(root, was), old.when) }
        }
        if saved.isEmpty || saved[0].when < early {
            var lines: [String] = []
            each(root) { lines.append("\($0.size)|" + ($0.denied ? "1" : "0") + "|" + $0.path) }
            try? lines.joined(separator: "\n").write(to: at.appendingPathComponent(k + f.string(from: Date()) + ".txt"), atomically: true, encoding: .utf8)
            for s in saved.dropFirst(2) { try? Engine.fm.removeItem(at: at.appendingPathComponent(s.name)) }
        }
        return found
    }

    static func each(_ n: FolderNode, _ what: (FolderNode) -> Void) {
        if n.size < small { return }
        what(n)
        for k in n.kids { each(k, what) }
    }
    static func forget() {
        let at: URL = dir
        for n in (try? Engine.fm.contentsOfDirectory(atPath: at.path)) ?? [] where n.hasSuffix(".txt") { try? Engine.fm.removeItem(at: at.appendingPathComponent(n)) }
    }

    static func compare(_ root: FolderNode, _ was: [String: Was]) -> [Growth] {
        // folders that were there and aren't any more: a new one of the same size is that one, moved or renamed
        var here = Set<String>()
        each(root) { here.insert($0.path) }
        var gone: [(path: String, size: Int64)] = was.filter { !here.contains($0.key) }.map { ($0.key, $0.value.size) }.sorted { $0.path.count < $1.path.count }
        var moved: [(from: String, to: String, size: Int64)] = []
        func match(_ n: FolderNode) {
            if was[n.path] == nil, let i = gone.firstIndex(where: { abs($0.size - n.size) <= max(n.size, $0.size) / 50 }) {
                let from: String = gone[i].path
                moved.append((from, n.path, n.size))
                gone.removeAll { Paths.under($0.path, from) }
                return
            }
            for k in n.kids where k.size >= small { match(k) }
        }
        match(root)
        var grown: [UUID: Int64] = [:]
        each(root) { n in
            let w: Was? = was[n.path]
            var g: Int64 = n.size - (w?.size ?? 0)
            for m in moved {
                if Paths.under(m.to, n.path) || Paths.under(n.path, m.to) { g -= min(n.size, m.size) }
                if Paths.under(m.from, n.path) { g += m.size }
            }
            if let old = w, old.denied != n.denied { g = 0 }   // one of the two scans couldn't look inside
            grown[n.id] = g
        }
        // The folder that says it best: down to the one that holds most of the growth, never a folder and the one inside it.
        var out: [Growth] = []
        func pick(_ n: FolderNode) {
            let kids: [FolderNode] = n.kids.filter { (grown[$0.id] ?? 0) >= worth }
            let g: Int64 = grown[n.id] ?? 0
            let inKids: Int64 = kids.reduce(Int64(0)) { $0 + (grown[$1.id] ?? 0) }
            if n.parent != nil && g >= worth && Double(inKids) < Double(g) * 0.7 { out.append(Growth(node: n, more: g)); return }
            for k in kids { pick(k) }
        }
        pick(root)
        return Array(out.sorted { $0.more > $1.more }.prefix(3))
    }
}

// One quiet line beside the drive key: what grew most, each a link to that folder.
struct GrewLine: View {
    let list: [Growth]
    let since: Date
    let open: (FolderNode) -> Void
    let forget: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text("Grew most since \(BinList.day(since))").font(Theme.sans(11.5)).foregroundColor(Theme.muted)
                Button(action: forget) { Text("Forget").underline() }.buttonStyle(.plain).font(Theme.sans(11.5)).foregroundColor(Theme.soft)
            }
            HStack(spacing: 16) {
                ForEach(list) { g in
                    Button { open(g.node) } label: {
                        HStack(spacing: 5) {
                            Text(name(g.node)).underline().foregroundColor(Theme.ink)
                            Text("+" + Engine.fmt(g.more)).foregroundColor(Theme.orangeDeep)
                        }
                        .lineLimit(1)
                    }
                    .buttonStyle(.plain).font(Theme.semi(12.5))
                }
            }
        }
    }
    func name(_ n: FolderNode) -> String {
        if n.name == ".Trash" { return "Trash" }
        return n.name.count > 26 ? String(n.name.prefix(24)) + "\u{2026}" : n.name
    }
}
