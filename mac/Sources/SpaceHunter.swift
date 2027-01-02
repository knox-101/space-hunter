// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// Space Hunter (macOS) - finds the folders that silently fill your disk, explains each one, and cleans the
// ticked ones. Same design and features as the Windows version ("Instrument + Strata": warm-grey chassis,
// one dark display, orange as the only accent, square hardware keys, three safety sections).
// Build with ./build.sh (Xcode or Command Line Tools). macOS 11 Big Sur and newer: only SwiftUI that macOS 11 has is
// used, so the same code runs everywhere (no Window scenes, TimelineView or Canvas; see AppWindows, Ticker, Sketch).

import SwiftUI
import AppKit
import CoreText
import Security
import DiskArbitration
import Metal

// MARK: - Model

enum Kind { case contents, subfolders, trash, frames }
enum Level: Int, CaseIterable { case safe, review, caution }

struct Cat: Identifiable {
    var id: String
    var name: String
    let level: Level
    let kind: Kind
    var roots: [URL]
    var exclude: Set<String> = []
    var extensions: Set<String>? = nil      // only files with these extensions (Downloads)
    var topLevelOnly = false                 // only files directly in the folder
    var isCustom = false
    var refused: String? = nil               // something you added that the safety rules now refuse: never cleaned
    let defaultAge: Int
    var ageMinutes: Int
    var lastAge: Int
    var checked: Bool
    var files: Int64 = 0
    var bytes: Int64 = 0
    var scanned = false
    var short = "", what = "", deletes = "", safeText = "", after = ""
    // Files and folders picked by hand inside an unticked item: cleaned exactly as picked (whatever their age), in the
    // next clean only. Never saved, so nothing new is ever cleaned by surprise later.
    var picks: Set<String> = []
    var pickFiles: Int64 = 0
    var pickBytes: Int64 = -1                // -1: not measured yet
    var on: [Int32: Int64] = [:]             // bytes and pickBytes, disk by disk (see Disks)
    var pickOn: [Int32: Int64] = [:]
    var yours: Int64 = 0, keptBytes: Int64 = 0   // what stays in its folders: maybe your work, or unticked by you
    // Too new for the age rule, in an item you choose from by hand: said out loud, with a way to tick it.
    var held: Int64 = 0
    var heldBack: Int64 {
        guard level == .caution, held >= 1_048_576, kind == .frames || (ageChoice && ageMinutes >= Engine.day) else { return 0 }
        return held
    }
    var onlyHeld: Bool { bytes == 0 && files == 0 && heldBack > 0 }
    var heldLine: String {
        if heldBack == 0 { return "" }
        var s: String
        if kind == .frames { s = onlyHeld ? "Held back. Open to see why, and to choose" : Engine.fmt(held) + " more is held back, open to choose" }
        else if onlyHeld { s = "Used in the last " + Engine.fmtAge(ageMinutes) + ", so it's held back. Open to choose" }
        else { s = Engine.fmt(held) + " newer is held back, open to choose" }
        if keptBytes >= 1_048_576 { s += "  \u{00B7}  " + Engine.fmt(keptBytes) + " unticked by you" }
        return s
    }
    var sessions = false                     // one folder for each AI chat: named by its chat, and newer ones can be ticked by hand
    var runs: [FrameRun] = []                // video render leftovers, once found
    var keptThen: [String] = []              // kept when you confirmed: stays kept for that whole clean, even if you untick it meanwhile
    var byChat = false                       // AI chats: shown by name, sorted by what you'd lose; picks follow the age too
    var leftovers: [(folder: Bool, rule: TitleRule)] = []   // temporary files: the only things cleaned there
    var ownFilesStay: Bool { !leftovers.isEmpty }
    var denied = false                       // macOS won't let the app look inside (the Trash)
    var plain: String? = nil                 // what it is, in one everyday sentence
    var keepText: String? = nil              // does it come back, and when to keep it
    var used: String? = nil                  // "file|words": the file's date says when the app last ran
    var titles: [TitleRule] = []             // plain titles for folders whose own names are codes
    var names: [String: String] = [:]        // what a known file is: "title|about", by its lowercase name
    var isSafe: Bool { level == .safe }
    var partial: Bool { !checked && !picks.isEmpty }
    // Ticked, and so are some of your own files that would stay: those go as an entry of their own, to the Trash.
    var plus: Bool { checked && !picks.isEmpty }
    var picksGo: Bool { !picks.isEmpty && pickBytes > 0 }
    var stay: Int64 { max(0, yours - (plus && pickBytes > 0 ? pickBytes : 0)) + keptBytes }
    var stayLine: String {
        if stay < 1_048_576 { return "" }
        return yours == 0 ? Engine.fmt(keptBytes) + " unticked by you" : Engine.fmt(stay) + " stays"
    }
    var included: Bool { checked || partial }
    var cleanBytes: Int64 { (checked ? bytes : 0) + (picksGo ? pickBytes : 0) }
    // Only items that fill up over time offer "older than"; caches and the like are cleaned all at once.
    var ageChoice: Bool { (kind == .contents || kind == .subfolders) && (defaultAge > 0 || isCustom) }
    func cleanOn(_ disk: Int32) -> Int64 {
        let whole: Int64 = checked ? on[disk] ?? 0 : 0
        let picked: Int64 = picksGo ? pickOn[disk] ?? 0 : 0
        return whole + picked
    }
    // what of that only frees space once the Trash is emptied: work, never a tool's own files
    func binOn(_ disk: Int32) -> Int64 {
        if kind == .trash { return 0 }
        let whole: Int64 = checked && !comesBack ? on[disk] ?? 0 : 0
        let picked: Int64 = picksGo && work ? pickOn[disk] ?? 0 : 0
        return whole + picked
    }
    var elsewhere: [String] = []             // another item's folders inside this one: only that item offers and cleans them
    var linked = false                       // its files can have a second name in your projects
    // What is never entered: folder names, and the full paths of the folders that belong to another item.
    func leave() -> Set<String> {
        var x: Set<String> = exclude
        for p in elsewhere { for root in Cleaners.expand(p) { for d in Engine.dirs(root) { x.insert(Paths.plain(d.path)) } } }
        x.formUnion(within())
        return x
    }
    // A folder you added around another item's folders: that item has its own row, so it's counted and cleaned there only.
    func within() -> [String] {
        if !isCustom { return [] }
        let mine: [String] = roots.map { Paths.plain($0.path) + "/" }
        let rows: [String] = Engine.ownRows + Frames.dirs   // render leftovers too: each run is listed, or held back, there
        return rows.filter { (r: String) -> Bool in mine.contains { r.hasPrefix($0) } }
    }

    static let ownKinds: Set<String> = Set(("pdf txt doc docx docm xls xlsx xlsm xlsb ppt pptx pptm msg eml odt ods odp rtf csv md html htm epub pages numbers "
        + "jpg jpeg png gif webp tif tiff bmp svg heic raw cr2 cr3 nef arw dng psd ai indd jfif avif mp4 mov mkv avi m4v webm wmv mpg mpeg 3gp flv mts mp3 wav flac m4a aac ogg opus wma ppsx key xps "
        + "stl 3mf step stp blend sldprt sldasm slddrw dwg dxf f3d fcstd xcf kra").components(separatedBy: " "))
    static func isOwnKind(_ name: String) -> Bool { ownKinds.contains((name as NSString).pathExtension.lowercased()) }
    // Work, or a tool's own files? Tools' files come back by themselves and may be deleted for good. Everything else could be
    // someone's only copy: it is never ticked for you or remembered, and goes to the Trash unless you say otherwise.
    // An item is work until cleaners.json says "comesBack", so a new item or a folder you added is safe by default.
    var comesBack = false
    var backWith: [String] = []              // files an app writes each time it opens: used in the last 30 days, it would only download this again, so it isn't offered
    var keepInside: [String] = []            // names inside a tool's folders that hold work: "LocalHistory", "mcp-*"
    var keepLike: NSRegularExpression? = nil // the same by pattern: a model you trained among the downloaded ones
    var someStay: Bool { ownFilesStay || !keepInside.isEmpty || keepLike != nil }
    var work: Bool { !comesBack || (!picks.isEmpty && (ownFilesStay || picks.contains { stays($0, dir: true) })) }
    var remembered: Bool { comesBack && level != .caution && kind != .trash }
    // the Clean window's choice, for this item: with work in the clean the choice is about the work only
    func goesToTrash(_ choice: Bool, anyWork: Bool) -> Bool { choice && kind != .trash && (!anyWork || work) }

    // Something in this tool's folder that could be work: it is left where it is.
    func stays(_ path: String, dir: Bool = false) -> Bool {
        if isCustom { return Engine.ownFiles.contains(Paths.plain(path)) }   // a file you added by itself has its own tick
        guard someStay else { return false }
        let p: String = Paths.plain(path)
        if let k = keepLike, k.firstMatch(in: p, options: [], range: NSRange(location: 0, length: (p as NSString).length)) != nil { return true }
        guard let root = roots.map({ Paths.plain($0.path) }).first(where: { p.hasPrefix($0 + "/") }) else { return false }
        let parts: [String] = p.dropFirst(root.count + 1).split(separator: "/").map { String($0) }
        guard let top = parts.first else { return false }
        for k in keepInside {
            if k.hasSuffix("*") { if parts.contains(where: { $0.hasPrefix(String(k.dropLast())) }) { return true } }
            else if parts.contains(k) { return true }
        }
        guard ownFilesStay else { return false }
        // Temp: what the app knows as a leftover goes. Anything else may be yours, so it stays whole until you pick it by hand.
        let folder: Bool = dir || parts.count > 1
        return !leftovers.contains { $0.folder == folder && $0.rule.fits(top) }
    }
    // Picked by hand: what must stay in a tool's folder goes only when you picked that very thing, not the folder around it.
    func mayPick(_ path: String) -> Bool {
        if ownFilesStay || !stays(path, dir: true) { return true }
        let p: String = Paths.plain(path)
        return picks.contains { Paths.under(p, Paths.plain($0)) && stays($0, dir: true) }
    }
    func titleFor(_ name: String) -> String? {
        Cat.isOwnKind(name) ? nil : titles.first { $0.fits(name) }?.title
    }

    // the name without its examples in brackets
    var shortName: String {
        guard !isCustom, let r = name.range(of: " (") else { return name }
        return String(name[..<r.lowerBound])
    }
    // the first sentence of a note
    static func firstOf(_ t: String) -> String {
        guard let r = t.range(of: ". ") else { return t }
        let i = t.distance(from: t.startIndex, to: r.lowerBound)
        return i > 0 && i < 160 ? String(t[..<r.lowerBound]) + "." : t
    }
    // its open row: what it is, then whether you'd miss it
    var plainLine: String {
        if isCustom { return "A folder you added." + (within().contains { Engine.fm.fileExists(atPath: $0) } ? " Part of it has a row of its own, so it isn't counted here." : "") }
        let it: String = plain ?? (refused == nil ? Cat.firstOf(what) : "")
        var said: [String] = [it, lastRan() ?? ""]
        if stay - keptBytes >= 1_048_576 { said.append(Engine.fmt(stay - keptBytes) + " in here may be yours, so it stays until you tick it.") }
        if keptBytes >= 1_048_576 { said.append(Engine.fmt(keptBytes) + " stays: you unticked it.") }
        return said.filter { !$0.isEmpty }.joined(separator: " ")
    }
    var keepLine: String {
        if refused != nil { return "" }
        return isCustom ? Cat.firstOf(safeText) + " Check before ticking." : keepText ?? Cat.firstOf(after)
    }
    private func lastRan() -> String? {
        guard let k = used?.components(separatedBy: "|"), k.count == 2 else { return nil }
        var at: Date? = nil
        for r in roots {
            let a = try? FileManager.default.attributesOfItem(atPath: r.path + "/" + k[0])
            if let d = a?[.modificationDate] as? Date, d > (at ?? Date.distantPast) { at = d }
        }
        return at.map { k[1] + " " + FolderSummary.ago($0) + "." }
    }
}

// "npm-#-*|npm leftovers": * is anything, # a number, ? one letter or digit
struct TitleRule {
    let title: String
    private let rx: NSRegularExpression
    init?(_ rule: String) {
        let k: [String] = rule.components(separatedBy: "|")
        guard k.count == 2 else { return nil }
        var p = "^"
        for ch in k[0] {
            switch ch {
            case "*": p += ".*"
            case "#": p += "[0-9]+"
            case "?": p += "[A-Za-z0-9_]"
            default: p += NSRegularExpression.escapedPattern(for: String(ch))
            }
        }
        guard let made = try? NSRegularExpression(pattern: p + "$", options: [.caseInsensitive]) else { return nil }
        title = k[1]; rx = made
    }
    // "*.tmp" is a loose file, "npm-#-*/" a folder
    static func leftovers(_ list: [String]) -> [(folder: Bool, rule: TitleRule)] {
        list.compactMap { (t: String) -> (folder: Bool, rule: TitleRule)? in
            let folder: Bool = t.hasSuffix("/")
            guard let r = TitleRule((folder ? String(t.dropLast()) : t) + "|") else { return nil }
            return (folder: folder, rule: r)
        }
    }
    func fits(_ name: String) -> Bool {
        rx.firstMatch(in: name, options: [], range: NSRange(location: 0, length: (name as NSString).length)) != nil
    }
}

final class Counter {
    var files: Int64 = 0, bytes: Int64 = 0, skipped: Int64 = 0, trashedBytes: Int64 = 0
    var cancel = false
    var onItem: ((String, Int64, Bool, Bool) -> Void)?   // path, size, ok, toTrash
    var denied = false
    var yours: Int64 = 0, kept: Int64 = 0   // while measuring: what stays
    var held: Int64 = 0                     // while measuring: too new for the age rule
    var runs: [FrameRun] = []               // and the render leftovers found
    let lock = NSLock()   // while cleaning, several threads count here
    func skip() { lock.lock(); skipped += 1; lock.unlock() }
    // while measuring: how much of bytes is on each disk
    private(set) var on: [Int32: Int64] = [:]
    private var lastDir = "", lastDisk = Disks.system
    func put(_ path: String, _ size: Int64) {
        bytes += size
        let dir: String = Paths.parent(path)   // files in one folder share its disk
        if dir != lastDir { lastDir = dir; lastDisk = Disks.at(path) }
        on[lastDisk, default: 0] += size
    }
    func add(_ part: Counter) {
        files += part.files; bytes += part.bytes; yours += part.yours; kept += part.kept; held += part.held
        for (d, n) in part.on { on[d, default: 0] += n }
    }
}

// What one item freed in a clean (for the list at the end of the cleaning window)
struct FreedItem { let name: String; let bytes: Int64; let trashed: Int64 }

enum Store2 {   // small text files in ~/Library/Application Support/SpaceHunter
    static var dir: URL {
        let d = Engine.u("Library/Application Support/SpaceHunter")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    // nil: the list is there but can't be read
    static func read(_ name: String) -> [String]? {
        let at: URL = dir.appendingPathComponent(name)
        for i in 0..<2 {
            if let t = try? String(contentsOf: at, encoding: .utf8) { return t.split(separator: "\n").map { String($0) } }
            if !FileManager.default.fileExists(atPath: at.path) { return [] }
            if i == 0 { usleep(20_000) }
        }
        return nil
    }
    // Changes made while a list couldn't be read: they join it once it can be, and it's never written over meanwhile.
    private static var held: [String: [String]] = [:]
    private static let heldLock = NSLock()
    static func lines(_ name: String) -> [String] {
        heldLock.lock(); defer { heldLock.unlock() }
        let more: [String] = held[name] ?? []
        guard var got = read(name) else { return more }
        if more.isEmpty { return got }
        got += more.filter { !got.contains($0) }
        put(name, got)
        return got
    }
    static func write(_ name: String, _ lines: [String]) {
        heldLock.lock(); defer { heldLock.unlock() }
        if read(name) == nil { held[name] = lines } else { put(name, lines) }
    }
    private static func put(_ name: String, _ lines: [String]) {
        do {
            try lines.joined(separator: "\n").write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
            held[name] = nil
        } catch { held[name] = lines }
    }
}

enum Keep {   // protected folders: never shown, counted or cleaned
    static var all: [String] { Store2.lines("keep.txt").map { Paths.plain($0) } }
    // One of your lists of what must stay is there but can't be read: then nothing is cleaned.
    static var unread: Bool { Store2.read("keep.txt") == nil || Store2.read("your-folders-skip.txt") == nil }
    static let unreadLine = "Your protected folders list can't be read right now, so nothing will be cleaned. Close other apps and open Space Hunter again."
    static func add(_ path: String) { let p = Paths.plain(path); var a = all; if !a.contains(p) { a.append(p) }; Store2.write("keep.txt", a) }
    static func remove(_ path: String) { let p = Paths.plain(path); Store2.write("keep.txt", all.filter { $0 != p }) }
    static func isKept(_ path: String, _ list: [String]) -> Bool { let p = Paths.plain(path); return list.contains { Paths.under(p, $0) } }
    // Space Hunter itself (the app and its settings folder): always protected, and can't be taken off the list
    static var builtIn: [String] { [Bundle.main.bundlePath, Store2.dir.path, Engine.u("Library/Logs/SpaceHunter").path].map { Paths.plain($0) } }   // incl. its log, which holds "Freed so far"
}

enum Custom {   // folders added to the cleanup list from the Storage map
    static var all: [String] { Store2.lines("your-folders.txt") }
    static func add(_ p: String) { var a = all; if !a.contains(p) { a.append(p) }; Store2.write("your-folders.txt", a) }
    static func remove(_ p: String) { Store2.write("your-folders.txt", all.filter { $0 != p }) }
    // inside a folder you added: the files and sub-folders you unticked, which that item never cleans
    static var skip: [String] { Store2.lines("your-folders-skip.txt").map { Paths.plain($0) } }
    static func isSkipped(_ path: String, _ list: [String]) -> Bool { Keep.isKept(path, list) }
    static func setSkipped(_ path: String, _ on: Bool) { let p = Paths.plain(path); var a = skip.filter { $0 != p }; if on { a.append(p) }; Store2.write("your-folders-skip.txt", a) }
    // stop keeping whatever covers these: the things themselves, or a folder around them that was kept whole
    static func release(_ paths: [String]) {
        let l: [String] = paths.map { Paths.plain($0) }
        for k in skip where l.contains(where: { Paths.under($0, k) }) { setSkipped(k, false) }
    }
}

// MARK: - Paths, disks and moved folders

enum Paths {
    // /var and /tmp are links into /private, and macOS answers with either form: always compare the short one
    static func plain(_ p: String) -> String {
        p.hasPrefix("/private/var/") || p.hasPrefix("/private/tmp/") ? String(p.dropFirst(8)) : p
    }
    static func under(_ p: String, _ root: String) -> Bool { p == root || p.hasPrefix(root + "/") }
    static func name(_ p: String) -> String { (p as NSString).lastPathComponent }
    static func parent(_ p: String) -> String { (p as NSString).deletingLastPathComponent }
    // the home folder as ~, and a long path with its middle left out
    static func mid(_ path: String, _ most: Int) -> String {
        let home: String = Engine.home.path
        let p: String = under(path, home) ? "~" + String(path.dropFirst(home.count)) : path
        if p.count <= most { return p }
        let last: String = name(p)
        if last.count + 4 >= most { return ".../" + (last.count > most - 4 ? String(last.prefix(max(1, most - 7))) + "..." : last) }
        let head: Int = min(20, max(4, most - last.count - 3))
        return String(p.prefix(head)) + "..." + String(p.suffix(max(1, most - head - 3)))
    }
}

// Test hook: act as if the made-up user in this folder were you. Set only by the test hooks; the Clean key does nothing then.
enum TestHome {
    static var dir: String?
    // the date a file was added to its folder can't be made up, so made-up files go by their changed date alone
    static var changedDatesOnly = false
}

// Which disk a file is on. macOS keeps itself and your files on two volumes (the system one and its Data volume) that
// share one space and one name in Finder: here they're one disk.
enum Disks {
    static let system: Int32 = 0
    private static let systemDevices: Set<Int32> = {
        var s = Set<Int32>()
        for p in ["/", "/System/Volumes/Data"] { if let d = device(p) { s.insert(d) } }
        return s
    }()
    static func device(_ path: String) -> Int32? {
        var st = stat()
        return lstat(path, &st) == 0 ? Int32(st.st_dev) : nil
    }
    // by the file itself, so a folder reached through a link counts on the disk it's really on
    static func at(_ path: String) -> Int32 {
        guard let d = device(path) else { return system }
        return systemDevices.contains(d) ? system : d
    }
    // On a network folder? Asked from the list of mounts, without touching the folder: that could hang while it's offline.
    static func onNetwork(_ path: String) -> Bool {
        var mounts: UnsafeMutablePointer<statfs>? = nil
        let n: Int32 = getmntinfo_r_np(&mounts, MNT_NOWAIT)
        guard n > 0, let list = mounts else { return false }
        defer { free(list) }
        var best: Int = -1
        var local = true
        for i in 0..<Int(n) {
            let m: statfs = list[i]
            let at: String = withUnsafeBytes(of: m.f_mntonname) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
            if at != "/" && !Paths.under(path, at) { continue }
            if at.count > best { best = at.count; local = (m.f_flags & UInt32(MNT_LOCAL)) != 0 }
        }
        return !local
    }
}

// A disk the top panel can show.
struct DriveInfo {
    let id: Int32
    let name: String
    let free: Int64
    let total: Int64
    let removable: Bool

    // Called off the main thread: a disk that's asleep takes seconds to wake.
    static func all() -> [DriveInfo] {
        let own = Engine.disk()   // the same free space the rest of the app shows
        var out: [DriveInfo] = [DriveInfo(id: Disks.system, name: Engine.diskName(), free: own.free, total: own.total, removable: false)]
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
                                      .volumeIsLocalKey, .volumeIsInternalKey, .volumeIsBrowsableKey, .volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsReadOnlyKey]
        let urls: [URL] = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        for u in urls where !Disks.onNetwork(u.path) {
            guard let v = try? u.resourceValues(forKeys: Set(keys)) else { continue }
            // no network folders, nothing hidden, nothing that can't be cleaned anyway
            if v.volumeIsLocal != true || v.volumeIsBrowsable == false || v.volumeIsReadOnly == true { continue }
            let total: Int64 = Int64(v.volumeTotalCapacity ?? 0)
            let id: Int32 = Disks.at(u.path)
            if total <= 0 || id == Disks.system || out.contains(where: { $0.id == id }) || isDiskImage(u) { continue }
            let important: Int64 = v.volumeAvailableCapacityForImportantUsage ?? 0   // 0 on disks that aren't a Mac's own format
            let free: Int64 = important > 0 ? important : Int64(v.volumeAvailableCapacity ?? 0)
            let outside: Bool = v.volumeIsInternal == false || v.volumeIsEjectable == true || v.volumeIsRemovable == true
            out.append(DriveInfo(id: id, name: v.volumeName ?? u.lastPathComponent, free: free, total: total, removable: outside))
        }
        return out
    }

    // an opened .dmg looks like a disk; its device says what it is
    static func isDiskImage(_ volume: URL) -> Bool {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, volume as CFURL),
              let raw = DADiskCopyDescription(disk) else { return false }
        let about = raw as NSDictionary
        let model: String = (about[kDADiskDescriptionDeviceModelKey as String] as? String) ?? ""
        let link: String = (about[kDADiskDescriptionDeviceProtocolKey as String] as? String) ?? ""
        return model == "Disk Image" || link == "Virtual Interface"
    }
}

// One line of the top panel: a disk, or the ones past the sixth together.
struct DiskLine: Identifiable {
    let id: Int32
    var name: String = ""
    var free: Int64 = 0
    var total: Int64 = 0
    var ticked: Int64 = 0
    var unticked: Int64 = 0
    var bin: Int64 = 0      // the part of ticked that only frees space once the Trash is emptied
    var more: Int = 0

    // The system's disk first, then by name. Past six, the ones with most to clean and the rest together.
    static func arrange(_ drives: [DriveInfo], _ cats: [Cat], busy: Bool, most: Int = 6) -> [DiskLine] {
        func ticked(_ d: Int32) -> Int64 { cats.reduce(Int64(0)) { $0 + $1.cleanOn(d) } }
        func unticked(_ d: Int32) -> Int64 {
            cats.filter { !$0.included && !$0.isSafe && $0.kind != .trash }.reduce(Int64(0)) { $0 + ($1.on[d] ?? 0) }
        }
        func bin(_ d: Int32) -> Int64 { cats.reduce(Int64(0)) { $0 + $1.binOn(d) } }
        var all: [DiskLine] = []
        for d in drives {
            let l = DiskLine(id: d.id, name: d.name, free: d.free, total: d.total, ticked: ticked(d.id), unticked: unticked(d.id), bin: bin(d.id))
            if d.id == Disks.system || !d.removable || l.ticked + l.unticked > 0 { all.append(l) }   // a USB stick only when something on it is listed
        }
        var others = Set<Int32>()
        for c in cats { others.formUnion(c.on.keys); others.formUnion(c.pickOn.keys) }
        for d in others.sorted() where !all.contains(where: { $0.id == d }) {
            let l = DiskLine(id: d, name: "Another disk", ticked: ticked(d), unticked: unticked(d))
            if l.ticked + l.unticked > 0 { all.append(l) }
        }
        let first: [DiskLine] = all.filter { $0.id == Disks.system }
        var rest: [DiskLine] = all.filter { $0.id != Disks.system }
        rest.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if first.count + rest.count <= most { return first + rest }
        var ranked: [DiskLine] = rest
        if !busy { ranked.sort { $0.ticked != $1.ticked ? $0.ticked > $1.ticked : $0.unticked > $1.unticked } }
        let keep = Set(ranked.prefix(most - 2).map { $0.id })
        let shown: [DiskLine] = rest.filter { keep.contains($0.id) }
        let left: [DiskLine] = rest.filter { !keep.contains($0.id) }
        let together = DiskLine(id: -1, ticked: left.reduce(Int64(0)) { $0 + $1.ticked }, unticked: left.reduce(Int64(0)) { $0 + $1.unticked }, more: left.count)
        return first + shown + [together]
    }

    // From 100 GB up (as rounded), no decimals: "about 620 GB"
    static func round(_ b: Int64) -> String {
        b >= 107_320_495_309 && b < 1_073_688_136_909 ? String(format: "%.0f GB", Double(b) / 1_073_741_824) : Engine.fmt(b)
    }

    // "about": files can be in use, and what goes to the Trash frees nothing yet
    func says(scanning: Bool) -> String {
        if more > 0 || total <= 0 {
            if ticked > 0 { return Engine.fmt(ticked) + " ticked" }
            if unticked > 0 { return Engine.fmt(unticked) + " not ticked" }
            return scanning ? "" : "nothing found"
        }
        let now: String = DiskLine.round(free)
        if scanning { return now + " free" }
        if ticked <= 0 { return unticked > 0 ? now + " free" : now + " free, nothing found" }
        let later: String = bin >= 1_048_576 ? "+ " + Engine.fmt(bin) + " when you empty the Trash" : ""
        let after: String = DiskLine.round(free + ticked - bin)
        if after == now && !later.isEmpty { return now + " free, " + later }
        if !later.isEmpty { return now + " free  \u{2192}  about " + after + ", " + later }
        if after == now { return now + " free, " + Engine.fmt(ticked) + " ticked" }
        return now + " free  \u{2192}  about " + after + " after cleaning"
    }

    // the bar's parts in points: used, ticked, not ticked (the rest is free). However little is ticked, it can be seen.
    func parts(_ width: CGFloat) -> (used: CGFloat, ticked: CGFloat, unticked: CGFloat) {
        if total <= 0 { return (0, 0, 0) }
        let all: Double = Double(total)
        let used: Double = min(1, max(0, Double(total - free) / all))
        let sel: Double = min(used, Double(ticked) / all)
        let rev: Double = min(used - sel, Double(unticked) / all)
        var a: CGFloat = width * CGFloat(used - sel - rev)
        var b: CGFloat = width * CGFloat(sel)
        var c: CGFloat = width * CGFloat(rev)
        if ticked > 0 && b < 5 { b = 5; a = max(0, a - 5) }
        if unticked > 0 && c < 5 { c = 5; a = max(0, a - 5) }
        return (a, b, c)
    }
}

// Folders people have moved, by the settings Claude Code, Codex and Hugging Face read (a Mac app sees them when they're
// set for the whole Mac, or when it's opened from a terminal that has them). A folder counts only when what's inside is
// plainly that tool's, so a wrong setting can never point a clean at your own projects.
enum Moved {
    private static var found: [String: String] = [:]   // "" = looked, nothing
    private static let lock = NSLock()
    static func reset() { lock.lock(); found = [:]; lock.unlock() }

    static func of(_ what: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let v = found[what] { return v.isEmpty ? nil : v }
        let v: String? = look(what)
        found[what] = v ?? ""
        return v
    }

    private static func look(_ what: String) -> String? {
        switch what {
        case "CLAUDE":
            guard let d = real("CLAUDE_CONFIG_DIR", usual: ".claude"), all(d + "/projects", "^-[A-Za-z0-9-]*$") else { return nil }
            return d
        case "CODEX":
            guard let d = real("CODEX_HOME", usual: ".codex"), all(d + "/sessions", "^[0-9]{4}$") else { return nil }
            return d
        case "HF":
            guard let d = real("HF_HOME", usual: ".cache/huggingface"), all(d + "/hub", "^((models|datasets|spaces)--.*|\\.locks)$") else { return nil }
            return d
        default:
            return nil
        }
    }

    private static func real(_ setting: String, usual: String) -> String? {
        guard let raw = getenv(setting) else { return nil }
        var p: String = (String(cString: raw) as NSString).expandingTildeInPath
        guard p.hasPrefix("/") else { return nil }
        p = Paths.plain((p as NSString).standardizingPath)
        var isDir: ObjCBool = false
        guard p.split(separator: "/").count >= 2, !Disks.onNetwork(p), FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { return nil }
        if Paths.under(p, Paths.plain(Engine.u(usual).path)) || Paths.under(Paths.plain(Engine.home.path), p) { return nil }
        return p
    }

    private static func all(_ dir: String, _ name: String) -> Bool {
        let subs: [String] = Engine.dirs(URL(fileURLWithPath: dir)).map { $0.lastPathComponent }
        return !subs.isEmpty && subs.allSatisfy { $0.range(of: name, options: .regularExpression) != nil }
    }

    static func holds(_ what: String, _ path: String) -> Bool {
        guard let d = of(what) else { return false }
        return path.hasPrefix(d + "/")
    }

    // one of the folders the cleanup list names inside a moved one: only these may be cleaned outside your home folder
    static func isListed(_ path: String) -> Bool {
        let p: String = Paths.plain(path)
        if let d = of("CLAUDE"), p == d + "/projects" || p == d + "/file-history" { return true }
        if let d = of("CODEX"), p == d + "/sessions" { return true }
        if let d = of("HF"), p == d + "/hub" { return true }
        return false
    }
}

// MARK: - Old AI chats

// What a chat file is to you: a helper agent's log, an extra (undo points, tool outputs), or the chat itself.
enum Pile: String, CaseIterable { case helpers, extras, chats }

final class ChatRow: Identifiable {
    let pile: Pile
    let key: String            // which chat it belongs to
    let path: String?          // what a tick or an always-keep is set on (nil: shown only)
    var main: String?          // the chat's own file, where its name is
    var title: String?
    var place: String?
    var old: Int64 = 0         // what a tick on this row frees
    let fresh: Bool            // newer than the age, so only a tick of its own takes it
    var busy = false           // used in the last hour, so it stays
    var used = Date.distantPast
    var id: String { pile.rawValue + (fresh ? "|new|" : "|") + (path ?? key) }
    var pick: String? { path.map { (fresh ? "new:" : "") + $0 } }
    init(pile: Pile, key: String, path: String?, fresh: Bool) { self.pile = pile; self.key = key; self.path = path; self.fresh = fresh }
}

enum Chats {
    static func token(_ p: Pile, fresh: Bool = false) -> String { (fresh ? "new:" : "") + "group:" + p.rawValue }   // a whole pile, as a pick
    // A pick starting with "new:" takes what is newer than the age; any other takes only what is older.
    static func isNew(_ pick: String) -> Bool { pick.hasPrefix("new:") }
    static func bare(_ pick: String) -> String { isNew(pick) ? String(pick.dropFirst(4)) : pick }
    static let busyMinutes = 60   // used this recently, a chat and its files are left alone whatever is ticked
    static func lately() -> Date { Date().addingTimeInterval(-Double(busyMinutes) * 60) }

    static func isCodex(_ path: String) -> Bool { path.contains("/.codex/") || Moved.holds("CODEX", path) }

    static func of(_ path: String) -> Pile {
        if isCodex(path) { return .chats }
        var rel: String = ""
        if let r = path.range(of: "/.claude/projects/") { rel = String(path[r.upperBound...]) }
        else if let own = Moved.of("CLAUDE"), path.hasPrefix(own + "/projects/") { rel = String(path.dropFirst(own.count + 10)) }
        else { return .extras }   // file-history: undo points
        if rel.contains("/subagents/") { return .helpers }
        return rel.split(separator: "/").count == 2 && rel.hasSuffix(".jsonl") ? .chats : .extras
    }

    // A chat's name file stays for as long as its chat does.
    static func isNameOfLiveChat(_ path: String) -> Bool {
        path.hasSuffix("/custom-title.json") && FileManager.default.fileExists(atPath: Paths.parent(path) + ".jsonl")
    }

    // Is this file covered by what was picked: its whole pile, or the row it belongs to?
    static func picked(_ path: String, _ picks: [String], fresh: Bool) -> Bool {
        let t: String = token(of(path))
        return picks.contains { (q: String) -> Bool in
            if isNew(q) != fresh { return false }
            let b: String = bare(q)
            return b == t || Paths.under(path, b)
        }
    }

    static func pickName(_ c: Cat) -> String {
        var n: [String] = []
        let fresh: [String] = c.picks.filter { isNew($0) }
        if !fresh.isEmpty {
            var old: Cat = c
            old.picks = c.picks.filter { !isNew($0) }
            if !old.picks.isEmpty { n.append(pickName(old).replacingOccurrences(of: "AI chats: ", with: "")) }
            if fresh.contains(token(.chats, fresh: true)) { n.append("recent chats") }
            if fresh.contains(token(.helpers, fresh: true)) { n.append("AI helpers' logs from recent chats") }
            if fresh.contains(token(.extras, fresh: true)) { n.append("recent undo history and saved results") }
            let logs: Int = fresh.filter { $0.hasSuffix("/subagents") }.count
            let single: Int = fresh.filter { !$0.hasPrefix("new:group:") }.count - logs
            if logs > 0 { n.append("AI helpers' logs from \(logs) recent chat" + (logs == 1 ? "" : "s")) }
            if single > 0 { n.append("\(single) picked recent chat" + (single == 1 ? "" : "s")) }
            return "AI chats: " + n.joined(separator: ", ")
        }
        if c.picks.contains(token(.helpers)) { n.append("AI helpers' logs") }
        if c.picks.contains(token(.extras)) { n.append("undo history and saved results") }
        if c.picks.contains(token(.chats)) { n.append("old chats") }
        let logs: Int = c.picks.filter { $0.hasSuffix("/subagents") }.count
        let single: Int = c.picks.filter { !$0.hasPrefix("group:") }.count - logs
        if logs > 0 { n.append("AI helpers' logs from \(logs) chat" + (logs == 1 ? "" : "s")) }
        if single > 0 { n.append("\(single) picked chat" + (single == 1 ? "" : "s")) }
        return n.isEmpty ? c.name : "AI chats: " + n.joined(separator: ", ")
    }

    static func pickShort(_ c: Cat) -> String {
        let harmless: Bool = c.picks.map { bare($0) }.allSatisfy { $0 == token(.helpers) || $0 == token(.extras) || $0.hasSuffix("/subagents") }
        return harmless ? "Your chats stay" : c.short
    }

    static let uuid = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
    static func lastUUID(_ s: String) -> String? {
        guard let rx = try? NSRegularExpression(pattern: uuid) else { return nil }
        let ns = s as NSString
        guard let m = rx.matches(in: s, range: NSRange(location: 0, length: ns.length)).last else { return nil }
        return ns.substring(with: m.range).lowercased()
    }

    // Which chat a file belongs to.
    static func idOf(_ root: String, _ path: String) -> String {
        let rel: [String] = path.dropFirst(root.count + 1).split(separator: "/").map { String($0) }
        guard let name = rel.last else { return path }
        if isCodex(path) { return lastUUID(name) ?? name }
        if root.hasSuffix("file-history") { return rel[0] }
        let id: String = rel.count > 1 ? rel[1] : rel[0]
        return id.hasSuffix(".jsonl") ? String(id.dropLast(6)) : id
    }
    static func idOf(_ roots: [String], _ path: String) -> String {
        let p: String = Paths.plain(path)
        guard let r = roots.first(where: { p.hasPrefix($0 + "/") }) else { return p }
        return idOf(r, p)
    }

    // The chats with anything changed in the last hour: one that's working writes all the time.
    static func busyIds(_ c: Cat) -> Set<String> {
        var busy = Set<String>()
        let since: Date = lately()
        for root in Engine.liveRoots(c) {
            Engine.walk(URL(fileURLWithPath: root), exclude: c.exclude, kept: [], cnt: Counter()) { (u: URL, _: Int64, _: Date) in
                if Engine.wrote(u) > since { busy.insert(idOf(root, Paths.plain(u.path))) }
            }
        }
        return busy
    }

    // ---- a chat's working folder (in Temp, say), by the chat's own code in its name ----
    private struct Mentions { var at: Date; var n: [String: Int] }
    private static var mains: [String: String] = [:]
    private static var mainsAt = Date.distantPast
    private static var users: [String: String]? = nil       // the one chat a numbered folder is named for
    private static var workers: [String: [String]] = [:]    // every chat that worked in it
    private static var seen: [String: Mentions] = [:]       // a chat is read again only once it has changed
    private static let mainsLock = NSLock()
    private static let numbered = "/claude[^/]*/s/[0-9]{6,}$"

    private static func changed(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }
    private static func loadMains() {   // with the lock held
        if Date().timeIntervalSince(mainsAt) <= 60 { return }
        var d: [String: String] = [:]
        for h in [Engine.u(".claude").path, Moved.of("CLAUDE")].compactMap({ $0 }) {
            for p in Engine.dirs(URL(fileURLWithPath: h + "/projects")) {
                for f in (try? FileManager.default.contentsOfDirectory(atPath: p.path)) ?? [] where f.hasSuffix(".jsonl") {
                    d[String(f.dropLast(6)).lowercased()] = p.path + "/" + f
                }
            }
        }
        mains = d; mainsAt = Date(); users = nil
    }
    // Some working folders carry only a number. A chat is named for one only when it alone has worked in it, more than
    // once: a wrong name beside a tick box is worse than none.
    private static func loadUsers() {   // with the lock held
        if users != nil { return }
        var by: [String: [String: Int]] = [:]
        let rx = try? NSRegularExpression(pattern: "claude[^/\"]*/+s/+([0-9]{6,})/+scratchpad")
        let mark = Data("\"type\":\"tool_use\"".utf8)
        for f in mains.values {
            guard let at = changed(f), at > Date().addingTimeInterval(-60 * 86400) else { continue }
            var m = Mentions(at: at, n: [:])
            if let was = seen[f], was.at == at { m = was }
            else if let h = try? FileHandle(forReadingFrom: URL(fileURLWithPath: f)) {
                let end: UInt64 = (try? h.seekToEnd()) ?? 0
                var parts: [Data] = []
                if end < 3_145_728 { parts = [part(h, from: 0, 3_145_728)] }
                else { parts = [part(h, from: 0, 524_288), part(h, from: end - 2_097_152, 2_097_152)] }
                try? h.close()
                for data in parts {
                    for line in data.split(separator: 0x0A) {
                        let d = Data(line)
                        guard d.range(of: mark) != nil, let s = String(data: d, encoding: .utf8) else { continue }
                        let ns = s as NSString
                        let hits = rx?.matches(in: s, range: NSRange(location: 0, length: ns.length)) ?? []
                        for n in Set(hits.map { ns.substring(with: $0.range(at: 1)) }) { m.n[n, default: 0] += 1 }
                    }
                }
                seen[f] = m
            }
            for (n, k) in m.n { by[n, default: [:]][f] = k }
        }
        workers = by.mapValues { Array($0.keys) }
        var one: [String: String] = [:]
        for (n, who) in by { if who.count == 1, let w = who.first, w.value > 1 { one[n] = w.key } }
        users = one
    }
    private static func isNumbered(_ folder: String) -> Bool { folder.range(of: numbered, options: .regularExpression) != nil }
    private static func mainOfWork(_ folder: String) -> String? {
        mainsLock.lock(); defer { mainsLock.unlock() }
        loadMains()
        if let id = lastUUID(Paths.name(folder)) { return mains[id] }
        if !isNumbered(folder) { return nil }
        loadUsers()
        return users?[Paths.name(folder)]
    }
    private static func newestIn(_ folder: String) -> String? {
        let code: String = folder.replacingOccurrences(of: "[^A-Za-z0-9]", with: "-", options: .regularExpression)
        let dir: String = (Moved.of("CLAUDE") ?? Engine.u(".claude").path) + "/projects/" + code
        var best: String? = nil
        var at = Date.distantPast
        for f in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".jsonl") {
            if let d = changed(dir + "/" + f), d > at { best = dir + "/" + f; at = d }
        }
        return best
    }
    // Used in the last hour by any chat that worked in it: the named one, every other, or the newest one opened in that folder.
    static func chatBusy(_ folder: String) -> Bool {
        let f: String = Paths.plain(folder)
        var l: [String] = [mainOfWork(f), newestIn(f)].compactMap { $0 }
        if isNumbered(f) { mainsLock.lock(); l += workers[Paths.name(f)] ?? []; mainsLock.unlock() }
        let since: Date = lately()
        return l.contains { (p: String) -> Bool in
            if let d = changed(p) { return d > since }
            var st = stat()
            return !(lstat(p, &st) != 0 && errno == ENOENT)   // can't tell: leave it alone
        }
    }
    // Is somebody working in this folder? Its chat was used, or a file in it was written, in the last hour. A folder's own
    // date says nothing: deleting one thing inside changes it.
    static func folderBusy(_ folder: String) -> Bool {
        if chatBusy(folder) { return true }
        let since: Date = lately()
        let cnt = Counter()
        var on = false
        Engine.walk(URL(fileURLWithPath: folder), exclude: [], kept: [], cnt: cnt) { (u: URL, _: Int64, _: Date) in
            if Engine.wrote(u) > since { on = true; cnt.cancel = true }
        }
        return on
    }
    // Its chat's name, and the project folder that chat works in. No title: not one chat's folder, so its own name stays.
    static func titleOfWork(_ folder: String) -> (title: String?, place: String?) {
        let f: String = Paths.plain(folder)
        let name: String = Paths.name(f)
        if let main = mainOfWork(f), let n = named(main) {
            let at: String? = n.folder.map { $0.contains("/scratch-workspaces/") ? "No folder" : Paths.name($0) }
            return (n.title ?? "Unnamed chat", at)
        }
        let id: String? = lastUUID(name)
        if f.contains("/antigravity") { return (id != nil ? "Antigravity session" : nil, nil) }
        if f.range(of: "/claude[^/]*/", options: .regularExpression) == nil { return (nil, nil) }
        let number: Bool = name.range(of: "^[0-9]{6,}$", options: .regularExpression) != nil
        let short: String = id != nil ? String(name.prefix(8)) : name.count > 14 ? String(name.prefix(12)) + "\u{2026}" : name
        return (id != nil ? "Files from a deleted chat" : number ? "Files from a chat with no name" : nil, "folder " + short)
    }

    // Every row, biggest first: what is older than the age, and what is newer as rows of its own. And how many chats were
    // used too recently to be old.
    static func read(_ c: Cat, stop: @escaping () -> Bool) -> (rows: [ChatRow], live: Int) {
        let cutoff = Date().addingTimeInterval(-Double(c.ageMinutes) * 60)
        var rows: [String: ChatRow] = [:]
        var mains: [String: (path: String, used: Date)] = [:]
        let skip: [String] = Custom.skip
        let kept: [String] = Keep.all + Keep.builtIn
        let since: Date = lately()
        var busy = Set<String>()
        for root in Engine.liveRoots(c) {
            let cnt = Counter()
            Engine.walk(URL(fileURLWithPath: root), exclude: c.exclude, kept: [], cnt: cnt) { (url: URL, size: Int64, age: Date) in
                if stop() { cnt.cancel = true; return }
                let path: String = Paths.plain(url.path)
                guard path.hasPrefix(root + "/") else { return }
                let pile: Pile = Chats.of(path)
                let rel: [String] = path.dropFirst(root.count + 1).split(separator: "/").map(String.init)
                let key: String = Chats.idOf(root, path)
                var on: String? = nil
                if pile == .chats { on = path }
                if pile == .helpers && rel.count > 1 { on = root + "/" + rel[0] + "/" + rel[1] + "/subagents" }
                if Engine.wrote(url) > since { busy.insert(key) }
                if pile == .chats { mains[key] = (path, age) }
                if Keep.isKept(path, kept) || Chats.isNameOfLiveChat(path) { return }
                if pile == .extras && Custom.isSkipped(path, skip) { return }
                let made = ChatRow(pile: pile, key: key, path: on, fresh: age >= cutoff)
                let row: ChatRow = rows[made.id] ?? made
                rows[made.id] = row
                row.old += size
                if age > row.used { row.used = age }
            }
        }
        for row in rows.values {
            if let m = mains[row.key] { row.main = m.path; row.used = m.used }
            row.busy = busy.contains(row.key)
        }
        let live: Int = mains.values.filter { $0.used >= cutoff }.count
        let out: [ChatRow] = rows.values.filter { $0.old > 0 }.sorted { $0.old != $1.old ? $0.old > $1.old : $0.id < $1.id }
        return (out, live)
    }

    // ---- names, read from the chat's own files on this Mac; nothing is sent anywhere ----
    struct Named { var at = Date.distantPast; var title: String? = nil; var folder: String? = nil }
    private static var cache: [String: Named] = [:]
    private static let lock = NSLock()

    static func nameOf(_ row: ChatRow, codex: [String: String]) -> (title: String, place: String) {
        if let p = row.path, isCodex(p) {
            let t: String? = lastUUID(Paths.name(p)).flatMap { codex[$0] }
            return (t ?? "Unnamed Codex chat", "Codex")
        }
        guard let main = row.main, let n = named(main) else {
            return (row.pile == .chats ? "Unnamed chat" : "Files from a deleted chat", "Claude Code")
        }
        var place: String = "Claude Code"
        if let f = n.folder { place = f.contains("/scratch-workspaces/") ? "No folder" : Paths.mid(f, 34) }
        return (n.title ?? "Unnamed chat", place)
    }

    // The chat that worked in a folder (an agent's private workspace), by the newest chat kept for that folder.
    static func titleOfFolder(_ folder: String) -> String? {
        let code: String = folder.replacingOccurrences(of: "[^A-Za-z0-9]", with: "-", options: .regularExpression)
        let dir: String = (Moved.of("CLAUDE") ?? Engine.u(".claude").path) + "/projects/" + code
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: keys) else { return nil }
        var best: URL? = nil
        var at = Date.distantPast
        for f in files where f.pathExtension == "jsonl" {
            let v = try? f.resourceValues(forKeys: Set(keys))
            let d: Date = v?.contentModificationDate ?? Date.distantPast
            if best == nil || d > at { best = f; at = d }
        }
        guard let b = best, let n = named(b.path) else { return nil }
        return n.title ?? "Unnamed chat"
    }

    static func named(_ file: String) -> Named? {
        let url = URL(fileURLWithPath: file)
        guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey]) else { return nil }
        let at: Date = v.contentModificationDate ?? Date.distantPast
        lock.lock(); let old: Named? = cache[file]; lock.unlock()
        if let o = old, o.at == at { return o }
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let head: Data = part(h, from: 0, 512 * 1024)
        let end: UInt64 = (try? h.seekToEnd()) ?? 0
        let tail: Data = part(h, from: end > 1_048_576 ? end - 1_048_576 : 0, 1_048_576)
        var n = Named(at: at)
        let side = URL(fileURLWithPath: String(file.dropLast(6)) + "/custom-title.json")
        if let d = try? Data(contentsOf: side) { n.title = last(d, "customTitle") }
        if n.title == nil { n.title = last(tail, "customTitle") }
        if n.title == nil { n.title = last(head, "customTitle") }
        if n.title == nil { n.title = last(tail, "aiTitle") }
        if n.title == nil { n.title = last(head, "aiTitle") }
        if n.title == nil { n.title = firstWords(head) }
        n.folder = value(head, "cwd", fromEnd: false)
        lock.lock(); cache[file] = n; lock.unlock()
        return n
    }

    private static func part(_ h: FileHandle, from: UInt64, _ most: Int) -> Data {
        do {
            try h.seek(toOffset: from)
            return try h.read(upToCount: most) ?? Data()
        } catch { return Data() }
    }

    private static func last(_ data: Data, _ field: String) -> String? { tidy(value(data, field, fromEnd: true)) }

    // "field":"text", the last (or first) one in the data that has text in it
    static func value(_ data: Data, _ field: String, fromEnd: Bool) -> String? {
        let mark = Data(("\"" + field + "\":").utf8)
        var from: Int = data.startIndex
        var to: Int = data.endIndex
        while from < to, let r = data.range(of: mark, options: fromEnd ? .backwards : [], in: from..<to) {
            var i: Int = r.upperBound
            while i < data.endIndex && data[i] == 0x20 { i += 1 }
            if i < data.endIndex && data[i] == 0x22 {   // the opening quote
                let start: Int = i
                i += 1
                while i < data.endIndex && data[i] != 0x22 { i += data[i] == 0x5C ? 2 : 1 }   // a backslash covers the next one
                if i < data.endIndex && i > start + 1 {
                    let whole: Data = Data("[".utf8) + data.subdata(in: start..<(i + 1)) + Data("]".utf8)
                    if let a = try? JSONSerialization.jsonObject(with: whole) as? [String], let s = a.first { return s }
                }
            }
            if fromEnd { to = r.lowerBound } else { from = r.upperBound }
        }
        return nil
    }

    private static func tidy(_ s: String?) -> String? {
        guard let s = s else { return nil }
        let t: String = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return nil }
        return t.count > 90 ? String(t.prefix(90)) + "\u{2026}" : t
    }

    // A chat nobody named: the first thing you asked in it.
    private static func firstWords(_ head: Data) -> String? {
        let mark = Data("\"type\":\"user\"".utf8)
        for line in head.split(separator: 0x0A).prefix(200) {
            let d = Data(line)
            guard d.range(of: mark) != nil else { continue }
            guard let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let m = o["message"] as? [String: Any] else { continue }
            var text: String? = m["content"] as? String
            if let parts = m["content"] as? [[String: Any]] {
                for p in parts { if let t = p["text"] as? String { text = t; break } }
            }
            guard let t = tidy(text), !t.hasPrefix("<") else { continue }
            return t
        }
        return nil
    }

    static func codexNames() -> [String: String] {
        let file: String = (Moved.of("CODEX") ?? Engine.u(".codex").path) + "/session_index.jsonl"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)) else { return [:] }
        var out: [String: String] = [:]
        for line in data.split(separator: 0x0A) {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let id = o["id"] as? String, let t = tidy(o["thread_name"] as? String) else { continue }
            out[id.lowercased()] = t
        }
        return out
    }
}

// MARK: - What's in the Trash

struct BinItem: Identifiable {
    let id: String   // its path in the Trash
    let name: String
    let size: Int64
    let added: Date?
    let dir: Bool
}

enum Bin {
    // nil when macOS won't let the app look. macOS doesn't reliably say where a file came from, so that's not shown.
    static func read(_ dir: String) -> [BinItem]? {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir) { return [] }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey, .addedToDirectoryDateKey, .contentModificationDateKey]
        guard let items = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: keys) else { return nil }
        var out: [BinItem] = []
        for u in items where u.lastPathComponent != ".DS_Store" {
            guard let v = try? u.resourceValues(forKeys: Set(keys)) else { continue }
            let link: Bool = v.isSymbolicLink == true
            let isDir: Bool = v.isDirectory == true && !link
            var size: Int64 = link ? 0 : Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0)
            if isDir {
                let cnt = Counter()
                size = 0
                Engine.walk(u, exclude: [], kept: [], cnt: cnt) { (_: URL, s: Int64, _: Date) in size += s }
            }
            let when: Date? = TestHome.changedDatesOnly ? v.contentModificationDate : v.addedToDirectoryDate   // when it was put in the Trash
            out.append(BinItem(id: u.path, name: u.lastPathComponent, size: size, added: when, dir: isDir))
        }
        return out.sorted { $0.size != $1.size ? $0.size > $1.size : $0.name < $1.name }
    }
}

// MARK: - What's inside an item

// What measuring a folder finds: its size, its newest and oldest file, and what kind of files it holds
struct FolderSize {
    var size: Int64 = 0
    var oldSize: Int64 = 0                      // the part older than the item's age
    var newest = Date.distantPast               // with the folder's own changed date, as the clean counts a whole subfolder
    var newestFile = Date.distantPast           // files only
    var oldest: Date? = nil                     // its oldest file; nil when it has none
    var own = Date.distantPast                  // the folder's own age, which decides for a folder with no files
    var holds: String? = nil
    var title: String? = nil
    var place: String? = nil                    // the project its chat works in
    var busy = false                            // its chat, or a file in it, was used in the last hour: it stays
    var denied = false

    static let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey,
                                         .contentModificationDateKey, .creationDateKey, .addedToDirectoryDateKey]

    // nil when the list has moved on meanwhile
    static func measure(_ path: String, _ cat: Cat, top: Bool, stop: () -> Bool) -> FolderSize? {
        var m = FolderSize()
        let url = URL(fileURLWithPath: path)
        let cutoff = Date().addingTimeInterval(-Double(cat.ageChoice ? cat.ageMinutes : 0) * 60)
        let name: String = Paths.name(path)
        var model = false
        if top && cat.sessions { m.busy = Chats.chatBusy(path) }
        if top && cat.id == "scratch" {
            m.title = Chats.titleOfFolder(path) ?? unnamed(name)
        } else if top && cat.sessions {
            let t = Chats.titleOfWork(path)
            m.title = t.title; m.place = t.place
        } else if cat.id == "hf", name.hasPrefix("models--") || name.hasPrefix("datasets--") {
            let bare: String = name.components(separatedBy: "--").dropFirst().joined(separator: "/")
            model = name.hasPrefix("models--")
            m.title = bare + (model ? "" : " (data)")
        }
        if let v = try? url.resourceValues(forKeys: Set(keys)) {
            m.own = Engine.ageDate(v)
            m.newest = v.contentModificationDate ?? Date.distantPast
        }
        var kinds = FolderSummary.Tally()
        var refused = false
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in refused = true; return true })
        guard let files = e else { m.denied = true; m.holds = "Couldn't look inside"; return m }
        for case let u as URL in files {
            if stop() { return nil }
            guard let v = try? u.resourceValues(forKeys: Set(keys)) else { continue }
            if v.isSymbolicLink == true { continue }
            if v.isDirectory == true {
                if Engine.left(cat.exclude, u) { files.skipDescendants() }
                continue
            }
            if v.isRegularFile != true { continue }
            if top && cat.sessions && !m.busy && (v.contentModificationDate ?? Date.distantPast) > Chats.lately() { m.busy = true }
            let len: Int64 = Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0)
            let t: Date = Engine.ageDate(v)
            m.size += len
            if t < cutoff { m.oldSize += len }
            if t > m.newest { m.newest = t }
            if t > m.newestFile { m.newestFile = t }
            if let o = m.oldest { if t < o { m.oldest = t } } else { m.oldest = t }
            kinds.add(u.lastPathComponent, len, near: files.level <= 2)
        }
        m.denied = refused && m.oldest == nil
        if m.denied { m.holds = "Couldn't look inside" }
        else if m.title != nil && cat.id == "hf" { m.holds = model ? "AI model" : "Data for AI" }
        else { m.holds = kinds.say() }
        return m
    }

    // an agent's folder whose chat is gone: its name is a code that starts with the day it was made
    static func unnamed(_ name: String) -> String? {
        guard name.range(of: "^scratch-[0-9]{4}-[0-9]{2}-[0-9]{2}-", options: .regularExpression) != nil else { return nil }
        let read = DateFormatter()
        read.locale = Locale(identifier: "en_US_POSIX"); read.dateFormat = "yyyy-MM-dd"
        guard let d = read.date(from: String(name.dropFirst(8).prefix(10))) else { return nil }
        read.dateFormat = "d MMM yyyy"
        return "Unnamed folder, " + read.string(from: d)
    }
}

// A row in an item's file list. Made off the main thread, then only changed on it.
final class InsideEntry: Identifiable {
    let path: String
    let name: String
    let dir: Bool
    let depth: Int
    weak var up: InsideEntry?
    var m = FolderSize()
    var timed = false          // measured (a file always is)
    var opened = false
    var all = false            // its small ones are shown too
    var kids: [InsideEntry]? = nil
    var group = 0
    var id: String { path }
    var isEmptyFolder: Bool { dir && timed && m.oldest == nil && !m.denied }
    init(path: String, dir: Bool, depth: Int, up: InsideEntry?) {
        self.path = path; self.name = Paths.name(path); self.dir = dir; self.depth = depth; self.up = up
    }

    // how many of its rows show when it's open
    var shown: Int {
        let n: Int = kids?.count ?? 0
        if all { return min(n, 300) }
        return n <= InsideRules.first + 2 ? n : InsideRules.first
    }

    // the files and folders directly in a folder; nil when it can't be read
    static func list(_ dir: String, _ cat: Cat, depth: Int, up: InsideEntry?) -> [InsideEntry]? {
        guard let items = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: FolderSize.keys) else { return nil }
        var out: [InsideEntry] = []
        for u in items {
            guard let v = try? u.resourceValues(forKeys: Set(FolderSize.keys)), v.isSymbolicLink != true else { continue }
            let path: String = Paths.plain(u.path)
            if v.isDirectory == true {
                if cat.topLevelOnly || Engine.left(cat.exclude, u) { continue }
                out.append(InsideEntry(path: path, dir: true, depth: depth, up: up))
            } else if v.isRegularFile == true {
                if let x = cat.extensions, !x.contains(u.pathExtension.lowercased()) { continue }
                let e = InsideEntry(path: path, dir: false, depth: depth, up: up)
                e.m = fileSize(v); e.timed = true
                out.append(e)
            }
        }
        return out
    }

    static func fileSize(_ v: URLResourceValues) -> FolderSize {
        var m = FolderSize()
        let t: Date = Engine.ageDate(v)
        m.size = Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0)
        m.newest = t; m.newestFile = t; m.oldest = t; m.own = t
        return m
    }
}

// What a tick, a keep and the age mean for each row, worked out from the item as it is now.
struct InsideRules {
    static let first = 8       // each group's small ones wait behind its own "Show the other 149"
    let cat: Cat
    let roots: [String]
    let skip: [String]         // what you chose to always keep
    let tops: [String: Date]   // a subfolder's newest date, once measured
    let now = Date()

    var whole: Bool { cat.checked }   // ticked: everything here goes unless unticked
    // goes only if you tick it: in an unticked item, or your own file in a ticked one
    func byHand(_ e: InsideEntry) -> Bool { !whole || cat.stays(e.path, dir: e.dir) || recent(e) }
    // a chat's folder that's too new for the age: only a tick of its own takes it, in a ticked item too
    func recent(_ e: InsideEntry) -> Bool {
        guard cat.sessions, age > 0, let root = roots.first(where: { e.path.hasPrefix($0 + "/") }) else { return false }
        let top: String = e.path.dropFirst(root.count + 1).split(separator: "/").first.map { root + "/" + String($0) } ?? ""
        guard let t = tops[top] else { return false }
        return t >= now.addingTimeInterval(-Double(age) * 60)
    }
    // what a tick on a group's heading takes: everything in it that isn't in use
    func free(_ list: [InsideEntry]) -> [InsideEntry] { list.filter { !$0.m.busy && !$0.m.denied } }
    var age: Int { cat.ageChoice ? cat.ageMinutes : 0 }

    func inheritedSkip(_ p: String) -> Bool {
        let parent: String = Paths.parent(p)
        return !roots.contains(parent) && Custom.isSkipped(parent, skip)
    }
    func kept(_ p: String) -> Bool { Custom.isSkipped(p, skip) }
    // a folder around it is picked, so it's picked too
    func inheritedPick(_ p: String) -> Bool { cat.picks.contains { p.hasPrefix($0 + "/") } }
    func on(_ e: InsideEntry) -> Bool {
        let p: String = e.path
        if kept(p) { return false }
        return !byHand(e) || cat.picks.contains(p) || (inheritedPick(p) && cat.mayPick(p))
    }
    func locked(_ e: InsideEntry) -> Bool {
        let p: String = e.path
        return inheritedSkip(p) || (byHand(e) && (inheritedPick(p) || kept(p)))
    }
    // your own document, an AI tool's working folder, or a file lying loose where only whole folders go
    func own(_ e: InsideEntry) -> Bool {
        if cat.stays(e.path, dir: e.dir) { return true }
        return whole && cat.kind == .subfolders && !e.dir && roots.contains(Paths.parent(e.path))
    }

    // 2 it goes, 1 some of it goes (newer files stay), 0 it stays
    func ageOf(_ e: InsideEntry) -> Int {
        if whole && own(e) { return 0 }   // stays, whatever its age
        if age <= 0 { return 2 }
        let cut = now.addingTimeInterval(-Double(age) * 60)
        if cat.kind == .subfolders {   // a whole subfolder goes only when nothing in it is newer
            guard let root = roots.first(where: { e.path.hasPrefix($0 + "/") }) else { return 2 }
            let rel: String = String(e.path.dropFirst(root.count + 1))
            let top: String = root + "/" + (rel.components(separatedBy: "/").first ?? "")
            if top == e.path && !e.dir { return e.m.newest < cut ? 2 : 0 }
            if top == e.path { return !e.timed || e.m.newest < cut ? 2 : 0 }
            guard let t = tops[top] else { return 2 }   // not measured yet
            return t < cut ? 2 : 0
        }
        if !e.dir { return e.m.newest < cut ? 2 : 0 }
        if !e.timed { return 2 }
        guard let oldest = e.m.oldest else { return e.m.own < cut ? 2 : 0 }   // no files in it: its own date decides
        if e.m.newestFile < cut { return 2 }
        return oldest >= cut ? 0 : 1
    }

    // 0 old enough, 1 newer or partly newer (look before ticking), 3 your own documents, 2 kept by you
    func group(_ e: InsideEntry) -> Int {
        if kept(e.path) { return 2 }
        if own(e) { return 3 }
        let a: Int = ageOf(e)
        return a == 0 || (a == 1 && !whole) ? 1 : 0   // a hand tick takes the new files in a folder too
    }

    // only part of this folder: some ticked in it, or some kept in a ticked one
    func partly(_ e: InsideEntry) -> Bool {
        if !e.dir { return false }
        let at: String = e.path + "/"
        if on(e) { return skip.contains { $0.hasPrefix(at) } }
        return byHand(e) && cat.picks.contains { $0.hasPrefix(at) }
    }

    // Its folder is ticked and this one shouldn't go: the folder's tick can become ticks on everything else listed in it.
    func leavable(_ e: InsideEntry) -> Bool {
        if !byHand(e) { return false }
        var n = 0
        var at: InsideEntry = e
        while let up = at.up {
            n += up.kids?.count ?? 0
            if cat.picks.contains(up.path) { return n <= 2000 }
            at = up
        }
        return false
    }
    func canLeave(_ e: InsideEntry) -> Bool { !kept(e.path) && leavable(e) }

    // the picks once this one is left out. Files that turn up in the folder later are not ticked.
    func leave(_ e: InsideEntry) -> Set<String> {
        var p: Set<String> = cat.picks
        var at: InsideEntry = e
        while let up = at.up {
            for k in up.kids ?? [] where k.path != at.path { p.insert(k.path) }
            if p.remove(up.path) != nil { return p }
            at = up
        }
        return cat.picks
    }

    func heading(_ group: Int) -> String {
        let a: String = Engine.fmtAge(cat.ageMinutes)
        switch group {
        case 2: return "Unticked by you: these stay"
        case 1 where cat.sessions: return "Used in the last \(a). Tick only what you're done with"
        case 3: return whole ? (cat.ownFilesStay || !cat.keepInside.isEmpty ? "May be yours: these stay unless you tick them" : "May be yours, so these stay") : "May be yours. Check first"
        case 1: return whole ? "Newer than \(a), so these stay" : "New, or has files newer than \(a). Check first"
        default: return age > 0 ? "Older than \(a), biggest first" : "Biggest first"
        }
    }
}

// How one row reads
struct InsideText {
    var title: String = ""
    var sub: String = ""
    var size: String = ""
    var on = false         // ticked
    var part = false       // ticked in part
    var locked = false     // something around it, or its age, decides
    var dim = false
    var warn = false
    var boxed = true       // has a box at all

    static func of(_ e: InsideEntry, _ r: InsideRules) -> InsideText {
        var t = InsideText()
        let cat: Cat = r.cat
        let byHand: Bool = r.byHand(e)
        let ast: Int = byHand ? 2 : r.ageOf(e)
        let kept: Bool = r.kept(e.path)
        let ticked: Bool = r.on(e)
        let tooNew: Bool = !byHand && !kept && ast == 0
        let partly: Bool = r.partly(e)
        t.locked = (r.locked(e) && !r.canLeave(e)) || tooNew
        if kept && r.skip.contains(e.path) { t.locked = false }   // you kept this very one: a click undoes it
        t.on = ticked && !tooNew && !partly && ast != 1
        t.part = !t.on && !tooNew && ((ticked && (partly || ast == 1)) || (partly && !t.locked))
        t.dim = kept || tooNew

        let aged: Bool = r.age > 0 && cat.kind == .contents
        let part: Bool = e.dir && !(r.whole && byHand) && aged && e.timed && e.m.oldSize < e.m.size && e.m.oldSize > 0 && !kept   // part of it is new
        let bytes: Int64 = part && r.whole ? e.m.oldSize : e.m.size   // what this row would free
        if !e.timed { t.size = "\u{2026}" }
        else if e.m.denied { t.size = "unknown" }
        else if e.m.size == 0 && e.m.oldest == nil { t.size = "empty" }
        else { t.size = e.m.size < 1024 ? "under 1 KB" : Engine.fmt(bytes) }

        // its name in plain words when it has one, then what it is or holds, and when it last changed
        var title: String? = e.m.title
        var about: String? = e.dir ? e.m.holds : nil
        var ownLetters = false   // starts with a file's own name, which keeps its letters
        if let known = cat.names[e.name.lowercased()] {
            let k: [String] = known.components(separatedBy: "|")
            title = k[0]
            if e.dir { if k.count > 1 { about = k[1] } }
            else { about = e.name + (k.count > 1 ? "  \u{00B7}  " + k[1] : ""); ownLetters = true }
        } else if title == nil, e.depth == 0, let plain = cat.titleFor(e.name) {
            title = plain
            let papers: Bool = (e.m.holds ?? "").lowercased().contains("documents")
            about = e.name + (papers ? "  \u{00B7}  has documents" : "")
            ownLetters = true
        }
        t.title = title ?? e.name
        let last: Date = e.m.newestFile
        let when: String? = last == Date.distantPast ? nil : "changed " + FolderSummary.ago(last)
        let newer: Bool = !r.whole && !kept && e.timed && r.ageOf(e) == 0
        var flag: String? = nil
        if e.m.busy { flag = "In use, stays"; t.on = false; t.part = false; t.locked = true; t.dim = true; t.boxed = false }
        else if kept && e.group != 2 { flag = "Unticked by you, stays" }
        else if newer && !cat.sessions && (e.group == 0 || e.depth > 0) { flag = "Newer than " + Engine.fmtAge(cat.ageMinutes) }
        else if tooNew && (e.group == 0 || e.depth > 0) { flag = r.own(e) ? "may be yours, stays" : "too new, stays" }
        else if r.whole && byHand && !ticked && e.group == 0 { flag = "may be yours, stays" }
        var piece: String? = nil
        if part { piece = r.whole ? "of " + Engine.fmt(e.m.size) + ", newer files stay" : "includes newer files" }
        let said: [String?] = [flag, e.m.place, about, piece, when]
        var sub: String = said.compactMap { $0 }.joined(separator: "  \u{00B7}  ")
        if e.opened && e.kids == nil { sub = "looking inside\u{2026}" }
        if flag != nil || !ownLetters { sub = sub.prefix(1).uppercased() + String(sub.dropFirst()) }
        // too long: the technical name gives way, never the date
        let room: CGFloat = PanelSize.shown - 52 - 30 - InsideText.indent(e.depth) - 24
        if e.name.count > 24, sub.contains(e.name), TextSize.width(sub, "SchibstedGrotesk-Regular", 11) > room {
            sub = sub.replacingOccurrences(of: e.name, with: String(e.name.prefix(12)) + "\u{2026}" + String(e.name.suffix(7)))
        }
        t.sub = sub
        t.warn = newer && e.group != 1 && !e.m.busy && !cat.sessions
        return t
    }

    static func indent(_ depth: Int) -> CGFloat { CGFloat(min(depth, 5)) * 20 }
}

enum TextSize {
    static func width(_ s: String, _ font: String, _ size: CGFloat) -> CGFloat {
        let f: NSFont = NSFont(name: font, size: size) ?? NSFont.systemFont(ofSize: size)
        let a: [NSAttributedString.Key: Any] = [NSAttributedString.Key.font: f]
        return (s as NSString).size(withAttributes: a).width.rounded(.up)
    }
}

// Carries out an item's clean. judge decides about every file before anything happens to it.
// To the Trash, a folder that goes whole is moved as one. Permanently, several files are deleted at once.
final class Sweep {
    enum Say { case no, tooNew, yes }
    typealias Judge = (URL, Date, Date) -> Say
    static var trashed: [URL]?   // test hook: where each thing landed in the Trash

    private struct Job { let url: URL; let size: Int64; let cut: Date }
    private struct Found { let url: URL; let size: Int64; let date: Date }
    private final class Tree {
        let url: URL
        var whole = true
        var files: Int64 = 0
        var bytes: Int64 = 0
        var loose: [Found] = []
        var subs: [Tree] = []
        init(_ url: URL) { self.url = url }
    }

    private let cnt: Counter
    private let kept: [String]
    private let exclude: Set<String>
    private let toTrash: Bool
    private let inOrder: Bool   // chats: one at a time, a chat before its name file
    private let judge: Judge
    private var started = false
    private var next: [Job] = []
    private var again: [Job] = []                // failed once (busy, perhaps): tried once more at the end
    private(set) var touched = Set<String>()     // folders this clean took something out of; complete after flush
    private lazy var workers: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = max(2, min(6, ProcessInfo.processInfo.activeProcessorCount))
        q.qualityOfService = .userInitiated
        return q
    }()

    init(_ cnt: Counter, kept: [String], exclude: Set<String>, toTrash: Bool, inOrder: Bool, judge: @escaping Judge) {
        self.cnt = cnt; self.kept = kept; self.exclude = exclude
        self.toTrash = toTrash; self.inOrder = inOrder; self.judge = judge
    }

    // Everything in a folder that may go, and the folder itself when it's allowed to (itself) and goes whole.
    func clear(_ dir: URL, itself: Bool, cut: Date, emptyCut: Date) {
        if !toTrash && !inOrder {
            Engine.walk(dir, exclude: exclude, kept: kept, cnt: cnt) { u, s, d in take(u, s, d, cut) }
        } else if itself {
            move(look(dir, cut, emptyCut, deep: true), cut, emptyCut)
        } else {   // looked into one sub-folder at a time, so little can change before it's moved
            let top: Tree = look(dir, cut, emptyCut, deep: false)
            for f in top.loose where !cnt.cancel { take(f.url, f.size, f.date, cut) }
            for t in top.subs where !cnt.cancel { move(look(t.url, cut, emptyCut, deep: true), cut, emptyCut) }
        }
        flush()
    }

    func take(_ url: URL, _ size: Int64, _ date: Date, _ cut: Date) {
        switch judge(url, date, cut) {
        case .no: return
        case .tooNew: cnt.skip()
        case .yes:
            if toTrash { done(url, 1, size, Sweep.trash(url, size)) }
            else if inOrder { removed(url, size, Sweep.remove(url, cut)) }
            else {
                next.append(Job(url: url, size: size, cut: cut))
                if next.count >= 32 { send() }
            }
        }
    }

    // waits for the last file
    func flush() {
        send()
        if !started { return }
        workers.waitUntilAllOperationsAreFinished()
        let left: [Job] = again
        again = []
        for j in left { removed(j.url, j.size, cnt.cancel ? nil : Sweep.remove(j.url, j.cut)) }
    }

    private func send() {
        if next.isEmpty { return }
        let jobs: [Job] = next
        next = []
        started = true
        workers.addOperation { [self] in
            for j in jobs {
                if cnt.cancel { return }
                if let only = Sweep.remove(j.url, j.cut) { removed(j.url, j.size, only) }
                else { cnt.lock.lock(); again.append(j); cnt.lock.unlock() }
            }
        }
    }

    private func done(_ url: URL, _ files: Int64, _ size: Int64, _ ok: Bool) {
        let from: String = Paths.plain(url.deletingLastPathComponent().path)
        cnt.lock.lock()
        if ok {
            cnt.files += files
            touched.insert(from)
            if toTrash { cnt.trashedBytes += size } else { cnt.bytes += size }
        } else { cnt.skipped += 1 }
        cnt.lock.unlock()
        cnt.onItem?(url.path + (files > 1 ? "/ (\(files) files)" : ""), size, ok, toTrash)
    }

    // while it has another name somewhere, its space isn't free
    private func removed(_ url: URL, _ size: Int64, _ only: Bool?) { done(url, 1, only == true ? size : 0, only != nil) }

    // unlink takes a file only, never a folder that has taken its place. Not if you saved it since it was listed.
    // nil: it's still there. true: that was its only name.
    private static func remove(_ url: URL, _ cut: Date) -> Bool? {
        url.withUnsafeFileSystemRepresentation { (p: UnsafePointer<CChar>?) -> Bool? in
            guard let path = p else { return nil }
            var st = stat()
            guard lstat(path, &st) == 0, Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9 < cut.timeIntervalSince1970 else { return nil }
            return unlink(path) == 0 ? st.st_nlink <= 1 : nil
        }
    }

    private static func trash(_ url: URL, _ size: Int64) -> Bool {
        var to: NSURL? = nil
        do { try FileManager.default.trashItem(at: url, resultingItemURL: &to) } catch { return false }
        if let t = to {
            LastClean.sent(url, t as URL, size)
            if trashed != nil { trashed?.append(t as URL) }
        }
        return true
    }

    // What's in a folder. Whole: every file in it may go, and nothing in it is a link, special, kept, excluded,
    // unreadable, on another disk or an empty folder made a moment ago.
    private func look(_ dir: URL, _ cut: Date, _ emptyCut: Date, deep: Bool) -> Tree {
        let t = Tree(dir)
        let at: String = Paths.plain(dir.path)
        let disk: Int32? = Disks.device(at)
        if disk == nil || disk != Disks.device(Paths.parent(at)) { t.whole = false }
        if kept.contains(where: { $0.hasPrefix(at + "/") }) { t.whole = false }
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Engine.keys) else { t.whole = false; return t }
        for u in items {
            if cnt.cancel { t.whole = false; return t }
            guard let v = try? u.resourceValues(forKeys: Set(Engine.keys)), v.isSymbolicLink != true else { t.whole = false; continue }
            if v.isDirectory == true {
                if Engine.left(exclude, u) || Keep.isKept(u.path, kept) { t.whole = false; continue }
                let k: Tree = deep ? look(u, cut, emptyCut, deep: true) : Tree(u)
                t.subs.append(k)
                t.files += k.files; t.bytes += k.bytes
                if !k.whole { t.whole = false }
            } else if v.isRegularFile == true {
                let f = Found(url: u, size: Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0), date: Engine.ageDate(v))
                t.loose.append(f)
                if judge(u, f.date, cut) == .yes { t.files += 1; t.bytes += f.size } else { t.whole = false }
            } else { t.whole = false }
        }
        if items.isEmpty {
            let v = try? dir.resourceValues(forKeys: Set(Engine.keys))
            let age: Date = v.map { Engine.ageDate($0) } ?? Date.distantFuture
            if age >= emptyCut { t.whole = false }
        }
        return t
    }

    // The folder as one; or its files, then its sub-folders. Chats are looked at again once their own file has gone.
    private func move(_ t: Tree, _ cut: Date, _ emptyCut: Date) {
        if cnt.cancel { return }
        if toTrash && t.whole && t.files > 1 && Sweep.trash(t.url, t.bytes) { done(t.url, t.files, t.bytes, true); return }
        for f in t.loose where !cnt.cancel { take(f.url, f.size, f.date, cut) }
        for k in t.subs where !cnt.cancel { move(inOrder ? look(k.url, cut, emptyCut, deep: toTrash) : k, cut, emptyCut) }
    }
}

enum Engine {
    static let fm = FileManager.default
    static let home: URL = TestHome.dir.map { URL(fileURLWithPath: $0) } ?? fm.homeDirectoryForCurrentUser
    static let hour = 60, day = 1440

    static func u(_ path: String) -> URL { home.appendingPathComponent(path) }

    static func dirs(_ parent: URL) -> [URL] {
        let items = (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
        return items.filter { url in
            let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return v?.isDirectory == true && v?.isSymbolicLink != true
        }
    }

    // The items live in cleaners.json (in the app's Resources); only apps that are on this Mac get a row.
    static func build() -> [Cat] {
        var list: [Cat] = []
        let defs: [ItemDef] = Cleaners.load()
        let d = UserDefaults.standard
        let mine: Bool = TestHome.dir == nil   // a made-up home has no saved ticks
        for def in defs {
            let age = Cleaners.age(def.age ?? "0")
            let kind: Kind = def.kind == "subfolders" ? .subfolders : def.kind == "trash" ? .trash : def.kind == "frames" ? .frames : .contents
            let level: Level = def.level == "review" ? .review : def.level == "caution" ? .caution : .safe
            var roots: [URL] = []
            for p in def.paths ?? [] { for u in Cleaners.expand(p) where !roots.contains(u) { roots.append(u) } }
            var c = Cat(id: def.id, name: def.name, level: level, kind: kind, roots: roots, exclude: Set(def.exclude ?? []),
                        extensions: def.extensions.map { Set($0) }, topLevelOnly: def.topLevelOnly ?? false,
                        defaultAge: age, ageMinutes: age, lastAge: age > 0 ? age : 14 * day, checked: level == .safe)
            c.short = def.short ?? ""; c.what = def.what ?? ""; c.deletes = def.deletes ?? ""
            c.safeText = def.safe ?? ""; c.after = def.after ?? ""
            c.plain = def.plain; c.keepText = def.keep; c.used = def.used
            c.byChat = def.view == "chats"; c.comesBack = def.comesBack ?? false; c.keepInside = def.keepInside ?? []; c.backWith = def.backWith ?? []
            c.sessions = def.view == "sessions"; c.linked = def.linked ?? false
            c.keepLike = def.keepLike.flatMap { try? NSRegularExpression(pattern: $0) }
            c.titles = (def.titles ?? []).compactMap { TitleRule($0) }
            c.leftovers = TitleRule.leftovers(def.leftovers ?? [])
            for (k, v) in def.names ?? [:] { c.names[k.lowercased()] = v }
            if let other = def.elsewhere { c.elsewhere = defs.first { $0.id == other }?.paths ?? [] }
            guard Cleaners.installed(c) else { continue }
            if mine, d.object(forKey: "v4.checked.\(c.id)") != nil { c.checked = d.bool(forKey: "v4.checked.\(c.id)") && c.remembered }   // what could be work is ticked for one clean, never remembered
            if mine, d.object(forKey: "v4.age.\(c.id)") != nil { c.ageMinutes = c.ageChoice ? d.integer(forKey: "v4.age.\(c.id)") : 0 }   // no age on caches
            if c.ageChoice && !c.remembered && c.ageMinutes < day && c.defaultAge >= day { c.ageMinutes = c.defaultAge }   // what may be work: reaching into the last day is for one sitting, never remembered
            if mine, d.object(forKey: "v4.last.\(c.id)") != nil { c.lastAge = max(1, d.integer(forKey: "v4.last.\(c.id)")) }
            list.append(c)
        }

        for p in Custom.all {
            var isDir: ObjCBool = false
            let isFile = fm.fileExists(atPath: p, isDirectory: &isDir) && !isDir.boolValue   // a single file you picked: it goes whatever its age
            var c = Cat(id: "custom:" + p.lowercased(), name: (p as NSString).lastPathComponent + (isFile ? "  (your file)" : "  (your folder)"), level: .caution,
                        kind: .contents, roots: [URL(fileURLWithPath: p)], defaultAge: isFile ? 0 : 30 * day, ageMinutes: isFile ? 0 : 30 * day, lastAge: 30 * day, checked: false)
            c.isCustom = true
            c.short = "Ticked contents go; the folder itself stays"
            c.what = "A folder you added from the Storage map: " + p
            c.deletes = "Every file inside it (older than the age you set) and the sub-folders that end up empty, except what you untick in its list. The folder itself stays."
            c.safeText = "Only you know. Open it and check before ticking. Protected folders inside it are skipped."
            c.after = "The files go to the Trash, unless you choose to delete them for good."
            if isFile {
                c.short = "This one file goes"; c.what = "A file you added from the Storage map: " + p
                c.deletes = "Just this file, whatever its age."; c.safeText = "Only you know. Open it and check before ticking."
                c.after = "The file goes to the Trash, unless you choose to delete it for good."
            }
            if mine, d.object(forKey: "v4.age.\(c.id)") != nil { c.ageMinutes = c.ageChoice ? d.integer(forKey: "v4.age.\(c.id)") : 0 }
            if mine, d.object(forKey: "v4.checked.\(c.id)") != nil { c.checked = d.bool(forKey: "v4.checked.\(c.id)") && c.remembered }   // what could be work is ticked for one clean, never remembered
            // added before the safety rules caught it: listed so it can be removed, never cleaned
            if let why = canAdd(p, existing: true) { c.refused = why; c.checked = false; c.short = "Not cleaned: \(why). Remove it from the list" }
            list.append(c)
        }
        let own: [Cat] = list.filter { $0.kind != .frames && !$0.ownFilesStay && $0.extensions == nil && !$0.topLevelOnly }
        ownRows = own.flatMap { $0.roots.map { Paths.plain($0.path) } }
        let added: [String] = list.filter { $0.isCustom }.flatMap { $0.roots.map { Paths.plain($0.path) } }
        ownFiles = Set(added.filter { (p: String) -> Bool in var d: ObjCBool = false; return fm.fileExists(atPath: p, isDirectory: &d) && !d.boolValue })
        return list
    }
    // the folders that have a row of their own on the list, for a folder you added around one (see Cat.within)
    private static var rowsNow: [String] = []
    private static let rowsLock = NSLock()
    private static var filesNow: Set<String> = []
    static var ownFiles: Set<String> {   // single files you added
        get { rowsLock.lock(); defer { rowsLock.unlock() }; return filesNow }
        set { rowsLock.lock(); filesNow = newValue; rowsLock.unlock() }
    }
    static var ownRows: [String] {
        get { rowsLock.lock(); defer { rowsLock.unlock() }; return rowsNow }
        set { rowsLock.lock(); rowsNow = newValue; rowsLock.unlock() }
    }

    // Your personal folders: nothing inside them is ever cleaned (except old installers in Downloads, by filter).
    static var personal: [String] {
        ["Documents", "Desktop", "Pictures", "Movies", "Music", "Downloads", "Public", "Library/Mobile Documents",
         "Projects", "Developer", ".ssh", ".gnupg", ".aws", ".kube", ".docker"].map { u($0).path }
    }
    static func personalFolderOf(_ path: String) -> String? {
        personal.first { path == $0 || path.hasPrefix($0 + "/") }
    }

    // Never operate on these, whatever an item says.
    static func isSafeRoot(_ url: URL, allowPersonal: Bool) -> Bool {
        let p = url.standardizedFileURL.path
        let banned = ["/", "/Users", home.path, u("Library").path, u("Library/Application Support").path]
        if banned.contains(p) { return false }
        if !allowPersonal, personalFolderOf(p) != nil { return false }
        if allowPersonal, let k = personalFolderOf(p), k != u("Downloads").path { return false }
        return p.hasPrefix(home.path + "/") || Moved.isListed(p) || p.hasPrefix(fm.temporaryDirectory.standardizedFileURL.path)
            || p.hasPrefix("/private/var/folders/") || p.hasPrefix("/var/folders/")
    }

    // The item's folders that may be cleaned and are there now: the same rules for a whole clean, picks and lists.
    // Never a link, never your personal folders.
    static func allowed(_ root: URL, _ c: Cat) -> Bool {
        guard isSafeRoot(root, allowPersonal: c.extensions != nil && c.topLevelOnly) else { return false }
        // a folder above it may be a link into your own files: where it really is counts too
        if let real = realPath(root.path) {
            if [home.path, u("Library").path, u("Library/Application Support").path].contains(real) || real.split(separator: "/").count < 2 { return false }
            if personalFolderOf(real) != nil && !(c.extensions != nil && c.topLevelOnly) { return false }
        }
        var st = stat()
        return lstat(root.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }
    // Where a folder really is, when something above it is a link. Nil when it is where it says.
    static func realPath(_ path: String) -> String? {
        guard let r = realpath(path, nil) else { return nil }
        defer { free(r) }
        let real: String = Paths.plain(String(cString: r))
        return real == Paths.plain(path) ? nil : real
    }
    static func liveRoots(_ c: Cat) -> [String] {
        if c.refused != nil { return [] }
        var out: [String] = []
        for r in c.roots where allowed(r, c) {
            var p: String = Paths.plain(r.path)
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            if !out.contains(p) { out.append(p) }
        }
        return out
    }
    // what stays: protected folders, what you unticked under "What's inside", and what was kept when you confirmed
    static func keptNow(_ c: Cat) -> [String] {
        var list: [String] = Keep.all + Keep.builtIn + Custom.skip + c.keptThen
        for r in c.roots {   // a protected folder is known by either name when the item's folder is reached through a link
            guard let real = realPath(r.path) else { continue }
            let at: String = Paths.plain(r.path)
            for k in list {
                if Paths.under(real, k) { list.append(at) } else if Paths.under(k, real) { list.append(at + String(k.dropFirst(real.count))) }
            }
        }
        return list
    }
    // never entered: by its name, or by its whole path (a folder that has a row of its own)
    static func left(_ exclude: Set<String>, _ u: URL) -> Bool {
        !exclude.isEmpty && (exclude.contains(u.lastPathComponent) || exclude.contains(Paths.plain(u.path)))
    }
    static func wrote(_ u: URL) -> Date {
        (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }

    static let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
                                         .totalFileAllocatedSizeKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey, .addedToDirectoryDateKey]

    static func walk(_ root: URL, exclude: Set<String>, kept: [String], cnt: Counter, _ body: (URL, Int64, Date) -> Void) {
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) else { return }
        for case let url as URL in e {
            if cnt.cancel { return }
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if v.isSymbolicLink == true { continue }          // never follow links out of the folder
            if v.isDirectory == true {
                if left(exclude, url) || Keep.isKept(url.path, kept) { e.skipDescendants() }
                continue
            }
            if v.isRegularFile == true {
                // the newest of changed, created and added to this folder: photos copied in today are new, whatever their date
                let t = ageDate(v)
                body(url, Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0), t)
            }
        }
    }

    // A file's age: the newest of changed, created and added to its folder, so photos copied, unzipped or AirDropped
    // today count as new, whatever their own date.
    static func ageDate(_ v: URLResourceValues) -> Date {
        if TestHome.changedDatesOnly { return v.contentModificationDate ?? .distantPast }
        return [v.contentModificationDate, v.creationDate, v.addedToDirectoryDate].compactMap { $0 }.max() ?? .distantPast
    }

    static func newest(_ dir: URL, cnt: Counter) -> Date {
        var n = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        walk(dir, exclude: [], kept: [], cnt: cnt) { _, _, d in if d > n { n = d } }
        return n
    }

    // Removes the empty folders this clean emptied (touched), and empty folders older than the age rule; a folder a
    // program made a moment ago stays, and so does everything in a folder that stays: an empty folder can matter too (git
    // won't open a project without its empty "refs"). Never goes into another disk mounted inside.
    static func removeEmptyDirs(_ root: URL, keepRoot: Bool, exclude: Set<String>, kept: [String], cutoff: Date = .distantFuture, touched: Set<String> = [], stays: (String) -> Bool) {
        let vk: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .volumeIdentifierKey]
        let rootVol = (try? root.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        var all: [URL] = []
        if let e = fm.enumerator(at: root, includingPropertiesForKeys: vk, options: [], errorHandler: { _, _ in true }) {
            for case let url as URL in e {
                let v = try? url.resourceValues(forKeys: Set(vk))
                if v?.isDirectory == true && v?.isSymbolicLink != true {
                    if left(exclude, url) || Keep.isKept(url.path, kept) || (v?.volumeIdentifier as? NSObject) != rootVol || stays(url.path) { e.skipDescendants(); continue }
                    all.append(url)
                }
            }
        }
        if !keepRoot { all.append(root) }
        var emptied = touched   // short paths, as Sweep notes them
        for dir in all.sorted(by: { $0.pathComponents.count > $1.pathComponents.count }) {
            guard let c = try? fm.contentsOfDirectory(atPath: dir.path), c.isEmpty || c == [".DS_Store"] else { continue }
            let v = try? dir.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey, .addedToDirectoryDateKey])
            let old = v.map { ageDate($0) < cutoff } ?? false
            if emptied.contains(Paths.plain(dir.path)) || old {
                if c == [".DS_Store"] { try? fm.removeItem(at: dir.appendingPathComponent(".DS_Store")) }
                if rmdir(dir.path) == 0 { emptied.insert(Paths.plain(dir.deletingLastPathComponent().path)) }   // only if still empty; its parent may be empty now too
            }
        }
    }

    // A folder you added is checked again right before it's cleaned: an app may have moved in since it was listed.
    static func refusedNow(_ c: Cat) -> Bool { c.isCustom && c.roots.contains { canAdd($0.path, existing: true) != nil } }

    // What you kept or protected inside a folder: never cleaned, but its size is shown.
    static func holdKept(_ c: Cat, _ root: String, _ cnt: Counter) {
        let list: [String] = Array(Set(Keep.all + Custom.skip + c.keptThen))
        var at: [String] = list.filter { (k: String) -> Bool in
            k.hasPrefix(root + "/") && !list.contains { (q: String) -> Bool in q != k && Paths.under(k, q) }
        }
        if Keep.isKept(root, list) { at = [root] }
        for d in at {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: d, isDirectory: &isDir), isDir.boolValue else { continue }   // a single file is counted with the rest
            walk(URL(fileURLWithPath: d), exclude: c.exclude, kept: Keep.builtIn, cnt: cnt) { _, size, _ in cnt.kept += size }
        }
    }

    static func process(_ c: Cat, delete: Bool, toTrash: Bool, cnt: Counter) {
        if Keep.unread { return }
        if c.kind == .frames { processFrames(c, delete: delete, toTrash: toTrash, cnt: cnt, all: !delete || c.checked); return }
        let holding: Bool = !delete && c.extensions == nil && !c.byChat && !c.topLevelOnly
        let cutoff = Date().addingTimeInterval(-Double(c.ageMinutes) * 60)
        let kept = keptNow(c)
        if !delete && c.isCustom && c.roots.contains(where: { (root: URL) -> Bool in var d: ObjCBool = false; return fm.fileExists(atPath: root.path, isDirectory: &d) && d.boolValue }) { _ = Frames.find { cnt.cancel } }   // so what's listed as render leftovers isn't counted here too
        let exclude: Set<String> = c.leave()
        let busy: Set<String> = c.byChat ? Chats.busyIds(c) : []   // nothing of a chat in use goes, not even its old logs
        let live: [String] = c.byChat ? liveRoots(c) : []
        let history: LiveHistory? = c.isCustom && c.ageMinutes > 0 ? LiveHistory(cutoff) : nil
        func judge(_ url: URL, _ date: Date, _ cut: Date) -> Sweep.Say {
            if let ext = c.extensions, !ext.contains(url.pathExtension.lowercased()) { return .no }
            if Keep.isKept(url.path, kept) { return .no }
            if c.stays(url.path) { return .no }
            if c.byChat && (Chats.isNameOfLiveChat(url.path) || busy.contains(Chats.idOf(live, url.path))) { return .no }
            if let h = history, h.holds(url.path) { return .no }
            return date >= cut ? .tooNew : .yes
        }
        let links: LinkSet? = delete ? nil : LinkSet.of(c)
        defer { links?.settle(cnt) }
        // emptying the Trash can't go to the Trash
        let sweep = Sweep(cnt, kept: kept, exclude: exclude, toTrash: toTrash && c.kind != .trash, inOrder: c.byChat, judge: judge)
        defer { sweep.flush() }
        func handle(_ url: URL, _ size: Int64, _ date: Date, _ cut: Date) {
            if delete { sweep.take(url, size, date, cut); return }
            count(url, size, date, cut, cnt)
        }
        func count(_ url: URL, _ size: Int64, _ date: Date, _ cut: Date, _ into: Counter) {
            switch judge(url, date, cut) {
            case .yes:
                into.files += 1
                if links?.holds(url, size) != true { into.put(url.path, size) }
            case .tooNew: into.held += size
            case .no:
                if !holding { return }
                if Keep.isKept(url.path, kept) { into.kept += size } else if c.stays(url.path) { into.yours += size }
            }
        }
        if c.refused != nil || (delete && refusedNow(c)) { return }   // the safety rules refuse it now
        if delete && c.partial { processPicks(c, delete: true, toTrash: toTrash, cnt: cnt); return }   // only what you picked
        for root in c.roots {
            if cnt.cancel { return }
            var isDir: ObjCBool = false
            if c.isCustom, fm.fileExists(atPath: root.path, isDirectory: &isDir), !isDir.boolValue {   // a single file you added
                if let v = try? root.resourceValues(forKeys: Set(keys)), v.isSymbolicLink != true, !Keep.isKept(root.path, kept) {
                    handle(root, Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0), ageDate(v), cutoff)
                }
                continue
            }
            guard allowed(root, c) else { continue }
            if c.kind == .trash && !delete && (try? fm.contentsOfDirectory(atPath: root.path)) == nil { cnt.denied = true; continue }
            if holding { holdKept(c, Paths.plain(root.path), cnt) }
            if Keep.isKept(root.path, kept) { continue }
            switch c.kind {
            case .frames: continue
            case .contents, .trash:
                if c.topLevelOnly {
                    let items = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: keys)) ?? []
                    for url in items {
                        guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, v.isSymbolicLink != true else { continue }
                        handle(url, Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0), ageDate(v), cutoff)
                    }
                } else if delete {
                    sweep.clear(root, itself: false, cut: cutoff, emptyCut: cutoff)
                    if !cnt.cancel { removeEmptyDirs(root, keepRoot: true, exclude: exclude, kept: kept, cutoff: cutoff, touched: sweep.touched, stays: { c.stays($0, dir: true) || history?.holds($0) == true }) }
                } else {
                    walk(root, exclude: exclude, kept: kept, cnt: cnt) { url, s, dd in handle(url, s, dd, cutoff) }
                }
            case .subfolders:
                for sub in dirs(root) {
                    if cnt.cancel { return }
                    if Keep.isKept(sub.path, kept) || left(exclude, sub) { continue }
                    if delete {   // the same rule as when measuring; a folder in use stays whatever the age
                        if newest(sub, cnt: cnt) >= cutoff || (c.sessions && Chats.folderBusy(sub.path)) { continue }
                        sweep.clear(sub, itself: true, cut: .distantFuture, emptyCut: .distantFuture)
                        if !cnt.cancel { removeEmptyDirs(sub, keepRoot: false, exclude: exclude, kept: kept, stays: { c.stays($0, dir: true) }) }
                    } else {
                        let part = Counter()
                        var last: Date = wrote(sub)
                        var written = Date.distantPast
                        walk(sub, exclude: exclude, kept: kept, cnt: part) { url, s, dd in
                            if cnt.cancel { part.cancel = true; return }
                            if dd > last { last = dd }
                            let w: Date = wrote(url)
                            if w > written { written = w }
                            count(url, s, dd, .distantFuture, part)
                        }
                        let inUse: Bool = c.sessions && (written > Chats.lately() || Chats.chatBusy(sub.path))
                        if last < cutoff && !inUse { cnt.add(part) }
                        else {
                            cnt.kept += part.kept
                            if !inUse { cnt.held += part.bytes }   // what's in use can't be chosen, so it isn't promised
                        }
                    }
                }
            }
        }
    }

    // The files and folders picked by hand in an unticked item: each one is cleaned whole, whatever its age. Only picks
    // inside the item's own folders count, and protected, kept and "always keep" files still stay.
    static func processPicks(_ c: Cat, delete: Bool, toTrash: Bool, cnt: Counter) {
        if Keep.unread || c.refused != nil || (delete && refusedNow(c)) { return }
        if c.kind == .frames { processFrames(c, delete: delete, toTrash: toTrash, cnt: cnt, all: false); return }
        let kept = keptNow(c)
        let exclude: Set<String> = c.leave()
        let roots: [String] = liveRoots(c).filter { !Keep.isKept($0, kept) }
        let all = Array(c.picks)
        let picks = all.filter { p in roots.contains { p.hasPrefix($0 + "/") } }
                       .filter { p in !all.contains { q in q != p && p.hasPrefix(q + "/") } }   // a pick inside a picked folder is covered
                       .filter { p in !exclude.contains { x in x.hasPrefix("/") && Paths.under(p, x) } }
        // chats: older files follow the old chats' ticks, newer ones the recent chats' own; nothing of a chat in use goes
        let busy: Set<String> = c.byChat ? Chats.busyIds(c) : []
        let ageCut = Date().addingTimeInterval(-Double(c.ageMinutes) * 60)
        func judge(_ url: URL, _ date: Date, _ cut: Date) -> Sweep.Say {
            if let ext = c.extensions, !ext.contains(url.pathExtension.lowercased()) { return .no }
            if Keep.isKept(url.path, kept) { return .no }
            if !c.mayPick(url.path) { return .no }
            if c.byChat {
                let p: String = Paths.plain(url.path)
                if busy.contains(Chats.idOf(roots, p)) || Chats.isNameOfLiveChat(p) { return .no }
                if !Chats.picked(p, all, fresh: date >= ageCut) { return .no }
            }
            return date >= cut ? .tooNew : .yes
        }
        let links: LinkSet? = delete ? nil : LinkSet.of(c)
        defer { links?.settle(cnt) }
        let sweep = Sweep(cnt, kept: kept, exclude: exclude, toTrash: toTrash && c.kind != .trash, inOrder: c.byChat, judge: judge)
        defer { sweep.flush() }
        func handle(_ url: URL, _ size: Int64, _ date: Date, _ cut: Date) {
            if delete { sweep.take(url, size, date, cut) }
            else if judge(url, date, cut) == .yes { cnt.files += 1; if links?.holds(url, size) != true { cnt.put(url.path, size) } }
        }
        if c.byChat {
            let cutoff: Date = all.contains { Chats.isNew($0) } ? max(ageCut, Chats.lately()) : ageCut
            for root in roots {
                if cnt.cancel { return }
                let dir = URL(fileURLWithPath: root)
                if delete {   // only folders this clean emptied: one that was empty before stays
                    sweep.clear(dir, itself: false, cut: cutoff, emptyCut: .distantPast)
                    if !cnt.cancel { removeEmptyDirs(dir, keepRoot: true, exclude: exclude, kept: kept, cutoff: .distantPast, touched: sweep.touched, stays: { _ in false }) }
                } else {
                    walk(dir, exclude: exclude, kept: kept, cnt: cnt) { u, s, d in handle(u, s, d, cutoff) }
                }
            }
            return
        }
        let vk: [URLResourceKey] = keys + [.volumeIdentifierKey]
        for p in picks {
            if cnt.cancel { return }
            if Keep.isKept(p, kept) { continue }   // protected, kept, or on the "always keep" list
            if c.sessions, let r = roots.first(where: { p.hasPrefix($0 + "/") }) {
                let own: String = r + "/" + (p.dropFirst(r.count + 1).split(separator: "/").first.map { String($0) } ?? "")
                if Chats.folderBusy(own) { if delete { cnt.skip() }; continue }   // its chat is in use
                if !delete && c.checked && newest(URL(fileURLWithPath: own), cnt: cnt) < ageCut { continue }   // the ticked item already counts it
            }
            let url = URL(fileURLWithPath: p)
            guard let v = try? url.resourceValues(forKeys: Set(vk)), v.isSymbolicLink != true else { continue }   // never follow a link
            // never another disk mounted inside the item's folder
            if let r = roots.first(where: { p.hasPrefix($0 + "/") }) {
                let rootVol = (try? URL(fileURLWithPath: r).resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
                if (v.volumeIdentifier as? NSObject) != rootVol { continue }
            }
            if v.isRegularFile == true {
                handle(url, Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0), ageDate(v), .distantFuture)
                continue
            }
            guard v.isDirectory == true, !c.topLevelOnly, !left(exclude, url) else { continue }
            if delete {
                sweep.clear(url, itself: true, cut: .distantFuture, emptyCut: .distantFuture)
                if !cnt.cancel { removeEmptyDirs(url, keepRoot: false, exclude: exclude, kept: kept, cutoff: .distantFuture, touched: sweep.touched, stays: { !c.mayPick($0) }) }   // the picked folder goes too, once empty
            } else {
                walk(url, exclude: exclude, kept: kept, cnt: cnt) { u, s, d in handle(u, s, d, .distantFuture) }
            }
        }
    }

    // Render leftovers: only the numbered pictures themselves, and only after looking at each run again.
    static func processFrames(_ c: Cat, delete: Bool, toTrash: Bool, cnt: Counter, all: Bool) {
        var runs: [FrameRun] = c.runs
        if !delete && all { runs = Frames.find { cnt.cancel }; cnt.runs = runs }
        let kept: [String] = keptNow(c)
        for was in runs {
            if cnt.cancel { return }
            if !all && !c.picks.contains(was.key) { continue }
            if was.firm || (!all && c.checked && was.why == nil) { continue }   // it always stays, or the ticked item already counts it
            if !delete {
                if all && was.why != nil { cnt.held += was.bytes } else { cnt.files += Int64(was.count); cnt.put(was.dir, was.bytes) }
                continue
            }
            if all && was.why != nil { continue }   // held back: only a tick of its own takes it
            guard let r = Frames.again(was), !r.firm, r.why == nil || was.why != nil else { cnt.skip(); continue }   // it changed since it was listed
            let sweep = Sweep(cnt, kept: kept, exclude: [], toTrash: toTrash, inOrder: false) { (u: URL, d: Date, cut: Date) -> Sweep.Say in
                if !r.owns(u) || Keep.isKept(u.path, kept) { return .no }
                return d >= cut ? .tooNew : .yes
            }
            let dir = URL(fileURLWithPath: r.dir)
            sweep.clear(dir, itself: true, cut: Chats.lately(), emptyCut: .distantPast)
            removeEmptyDirs(dir, keepRoot: false, exclude: [], kept: kept, cutoff: .distantPast, touched: sweep.touched, stays: { _ in false })
        }
    }

    // ~/.claude, and what sits beside it with the same name: ~/.claude.json, ~/.vscode-insiders. Also the real folder when
    // one of these is a link (~/.claude -> ~/dotfiles/claude), and single settings files right in the home folder.
    static let homeNames = [".augment", ".amazonq", ".crush", ".hermes", ".openhands", ".vibe", ".zencoder", ".tabnine", ".codebuddy", ".iflow", ".plandex", ".mcp", ".n8n", ".pi", ".void", ".cagent", ".comate", ".claude", ".codex", ".gemini", ".cursor", ".vscode", ".config", ".copilot", ".continue", ".aider", ".windsurf", ".codeium", ".antigravity", ".local",
        ".agents", ".openclaw", ".clawdbot", ".moltbot", ".moldbot", ".molten-glass", ".kiro", ".trae", ".roo", ".cline", ".kilo", ".kilocode", ".qwen", ".grok", ".factory", ".junie", ".devin", ".opencode", ".goose", ".amp", ".muse", ".manus", ".warp", ".ollama", ".lmstudio", ".jan"]
    static let linkedSettings: [String] = homeNames.compactMap { n -> String? in
        let link = home.path + "/" + n
        guard (try? fm.destinationOfSymbolicLink(atPath: link)) != nil else { return nil }
        return Paths.plain(URL(fileURLWithPath: link).resolvingSymlinksInPath().path)
    }
    static func isHomeSettings(_ p: String) -> Bool {
        guard p.hasPrefix(home.path + "/") else { return false }
        let rest = p.dropFirst(home.path.count + 1), top = String(rest.prefix(while: { $0 != "/" })).lowercased()
        if rest.hasPrefix(".ollama/models") || rest.hasPrefix(".lmstudio/models") { return false }   // downloaded models, not settings
        if let g = ProcessInfo.processInfo.environment["GEMINI_CLI_HOME"], !g.isEmpty, Paths.under(p, g + "/.gemini") || Paths.under(g + "/.gemini", p) { return true }
        if homeNames.contains(where: { top == $0 || top.hasPrefix($0 + ".") || top.hasPrefix($0 + "-") }) { return true }
        if linkedSettings.contains(where: { Paths.under(p, $0) || Paths.under($0, p) }) { return true }
        var dir: ObjCBool = false
        return !rest.contains("/") && top.hasPrefix(".") && fm.fileExists(atPath: p, isDirectory: &dir) && !dir.boolValue
    }

    // A portable browser outside ~/Library: its own files give it away, up to four folders down.
    static func holdsBrowser(_ p: String) -> Bool {
        var next: [(at: URL, deep: Int)] = [(URL(fileURLWithPath: p), 0)]
        var seen = 0
        while !next.isEmpty && seen < 3000 {
            seen += 1
            let now = next.removeFirst()
            for f in ["Login Data", "logins.json", "key4.db"] where fm.fileExists(atPath: now.at.path + "/" + f) { return true }
            if now.deep < 4 { for d in dirs(now.at) { next.append((d, now.deep + 1)) } }
        }
        return false
    }

    // Can a folder from the Storage map be added to the cleanup list? nil = yes, otherwise the reason.
    static func canAdd(_ path: String, existing: Bool = false) -> String? {
        let p = Paths.plain((path as NSString).standardizingPath)
        if p == "/" { return "a whole disk" }
        // only inside your home folder, and never apps' settings in ~/Library (their caches and logs are fine)
        if !p.hasPrefix(home.path + "/") { return "outside your home folder" }
        // AI tools' and editors' own folders hold settings, sign-in tokens and memory; their caches and old chats are items
        if isHomeSettings(p) { return "it holds an app's settings and sign-ins" }
        for t in ["CLAUDE", "CODEX", "HF"] {   // wherever you moved them
            if let d = Moved.of(t), Paths.under(p, d) || Paths.under(d, p) { return "it holds an app's settings and sign-ins" }
        }
        let lib = u("Library").path
        if p.hasPrefix(lib + "/"), !["Caches", "Logs", "Developer"].contains(where: { p == lib + "/" + $0 || p.hasPrefix(lib + "/" + $0 + "/") }) {
            return "it holds an app's settings"
        }
        // a folder made right at the top of the disk (like /Personal) or a whole user folder: likely your own files
        if p.split(separator: "/").count <= 2 { return "likely your own files (made right on the disk)" }
        for sys in ["/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/private", "/opt", "/Volumes", "/cores"] where p == sys || p.hasPrefix(sys + "/") {
            return "part of macOS or installed apps"
        }
        for keep in [home.path, u("Library").path, u("Library/Application Support").path] + personal where keep == p || keep.hasPrefix(p + "/") {
            return "it holds your home or personal folders"
        }
        if let k = personalFolderOf(p) { return "it's inside your personal files (\((k as NSString).lastPathComponent))" }
        if Keep.isKept(p, Keep.builtIn) { return "it's Space Hunter's own folder" }
        if holdsBrowser(p) { return "it holds a browser's saved logins" }
        if Keep.isKept(p, Keep.all) { return "it's a protected folder" }
        if !existing && Custom.all.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) { return "it's already on the cleanup list" }
        return nil
    }

    // why something can't be added, as a short calm label (the rules themselves are in canAdd)
    static func calm(_ why: String) -> String {
        let w = why.lowercased()
        if w.contains("space hunter") { return "Space Hunter's own folder" }
        if w.contains("outside your home") { return "Outside your home folder" }
        if w.contains("settings") || w.contains("sign-in") || w.contains("saved logins") { return "App settings" }
        if w.contains("macos or installed") { return "macOS or an installed app" }
        if w.contains("own files") || w.contains("personal") || w.contains("home") { return "Your own files" }
        if w.contains("protected") { return "Protected" }
        if w.contains("already") { return "Already on your list" }
        if w.contains("disk") { return "A whole disk" }
        return "Can't be added"
    }

    // Which cleanup-list items already cover a folder (it's inside them) or sit inside it.
    static func coverage(_ path: String, _ cats: [Cat]) -> (String?, Bool) {
        for c in cats { for r in c.roots where path == r.path || path.hasPrefix(r.path + "/") { return (c.name, true) } }
        let holds = cats.filter { $0.roots.contains { $0.path.hasPrefix(path + "/") } }.map { $0.name }
        return holds.isEmpty ? (nil, false) : (holds.prefix(2).joined(separator: ", ") + (holds.count > 2 ? " +\(holds.count - 2)" : ""), false)
    }

    // "1.5 GB" the same way everywhere (and in the log, which is read back): 1000 MB and up shows as GB, 1000 GB as TB,
    // so a size never reads "1000 MB"
    static func fmt(_ b: Int64) -> String {
        let kb = 1024.0, mb = kb * 1024, gb = mb * 1024, tb = gb * 1024
        let v = Double(b)
        if b <= 0 { return "0 MB" }
        if v >= 1000 * gb { return String(format: "%.2f TB", v / tb) }
        if v >= 1000 * mb { return String(format: "%.1f GB", v / gb) }
        if v >= mb { return String(format: "%.0f MB", v / mb) }
        return String(format: "%.0f KB", max(1, v / kb))
    }

    static func parts(_ b: Int64) -> (String, String) {
        let s = fmt(b).split(separator: " ")
        return s.count == 2 ? (String(s[0]), String(s[1])) : (fmt(b), "")
    }

    static func fmtAge(_ m: Int) -> String {
        if m <= 0 { return "any age" }
        if m % day == 0 { return "\(m / day) day" + (m == day ? "" : "s") }
        if m % hour == 0 { return "\(m / hour) hour" + (m == hour ? "" : "s") }
        return "\(m) min"
    }

    static func diskName() -> String {
        let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey])
        return v?.volumeName ?? "this Mac"
    }

    static func disk() -> (free: Int64, total: Int64) {
        let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        return (v?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(v?.volumeTotalCapacity ?? 0))
    }

    static var logURL: URL { u("Library/Logs/SpaceHunter/log.txt") }
    static func log(_ line: String) {
        let dir = u("Library/Logs/SpaceHunter")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = (stamp + "  " + line + "\n").data(using: .utf8)!
        if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(data); try? h.close() }
        else { try? data.write(to: logURL) }
    }

    // Everything freed so far, read back from the log ("CLEANED 12.3 GB ...").
    static func freedAllTime() -> (Int64, Int) {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return (0, 0) }
        var total: Int64 = 0, n = 0
        for line in text.split(separator: "\n") {
            guard let r = line.range(of: "CLEANED ") else { continue }
            let rest = line[r.upperBound...].split(separator: " ")
            guard rest.count >= 2, let v = Double(rest[0].replacingOccurrences(of: ",", with: "")) else { continue }
            let unit = rest[1].uppercased()
            // binary units, as fmt writes them (older lines were decimal; the difference is a few percent)
            let mult: Double = unit.hasPrefix("TB") ? 1_099_511_627_776 : unit.hasPrefix("GB") ? 1_073_741_824 : unit.hasPrefix("MB") ? 1_048_576 : 1024
            total += Int64(v * mult); n += 1
        }
        return (total, n)
    }
}

// MARK: - Notes (the questions people have before deleting)

// Reads the cleanup items from cleaners.json. Adding an app means adding an entry there; see CONTRIBUTING.md.
struct ItemDef: Decodable {
    let id: String, name: String, level: String
    let kind: String?, age: String?, paths: [String]?, exclude: [String]?, extensions: [String]?, topLevelOnly: Bool?
    let short: String?, what: String?, deletes: String?, safe: String?, after: String?
    let plain: String?, keep: String?, used: String?, view: String?, leftovers: [String]?, comesBack: Bool?, keepInside: [String]?, backWith: [String]?, titles: [String]?, names: [String: String]?
    let elsewhere: String?, linked: Bool?, keepLike: String?
}

enum Cleaners {
    struct File: Decodable { let items: [ItemDef] }

    static func load() -> [ItemDef] {
        guard let url = Bundle.main.url(forResource: "cleaners", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return [] }
        return file.items
    }

    // "0" = everything; "30m", "1h", "14d"
    static func age(_ s: String) -> Int {
        guard s != "0", let n = Int(s.dropLast()) else { return 0 }
        switch s.last { case "m": return n; case "h": return n * Engine.hour; case "d": return n * Engine.day; default: return 0 }
    }

    // ~/Library/Application Support/Claude*/Cache  ->  every matching folder that exists.
    // A path without wildcards is returned as it is, whether or not it exists.
    static func expand(_ pattern: String) -> [URL] {
        var p = pattern
        if p.hasPrefix("~/") { p = Engine.home.path + p.dropFirst(1) }
        if p.hasPrefix("$TMPDIR") {
            var t = TestHome.dir.map { $0 + "/tmp" } ?? Engine.fm.temporaryDirectory.path; while t.hasSuffix("/") { t.removeLast() }
            p = t + p.dropFirst("$TMPDIR".count)
        }
        if p.hasPrefix("$MOVED_") {   // $MOVED_HF/hub: where you moved an AI tool's folder, if you did
            let rest: String = String(p.dropFirst(7))
            let what: String = rest.components(separatedBy: "/")[0]
            guard let dir = Moved.of(what) else { return [] }
            p = dir + String(rest.dropFirst(what.count))
        }
        guard p.hasPrefix("/") else { return [] }   // an unknown variable: never guess
        if !p.contains("*") && !p.contains("?") { return [URL(fileURLWithPath: p)] }
        var current = [URL(fileURLWithPath: "/")]
        for part in p.split(separator: "/").map(String.init) {
            if part.contains("*") || part.contains("?") {
                current = current.flatMap { dir in Engine.dirs(dir).filter { fnmatch(part, $0.lastPathComponent, 0) == 0 } }
            } else {
                current = current.map { $0.appendingPathComponent(part) }
            }
            if current.isEmpty { break }
        }
        return current
    }

    // Its app was open in the last 30 days and would download this again by itself: no space to win.
    static func inUse(_ c: Cat) -> Bool {
        return c.backWith.flatMap { expand($0) }.contains { u in
            guard let t = (try? Engine.fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date else { return false }
            return t > Date().addingTimeInterval(-30 * 86400)
        }
    }

    static func installed(_ c: Cat) -> Bool {
        if inUse(c) { return false }
        if c.kind == .trash || c.kind == .frames { return true }
        return c.roots.contains { var isDir: ObjCBool = false; return Engine.fm.fileExists(atPath: $0.path, isDirectory: &isDir) && isDir.boolValue }
    }
}

// MARK: - Fonts and theme

enum Fonts {
    static func register() {
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("fonts"),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for f in files where f.pathExtension.lowercased() == "ttf" {
            CTFontManagerRegisterFontsForURL(f as CFURL, .process, nil)
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
    // one colour for the light theme, another for the dark one; macOS picks the right one wherever it's drawn
    static func themed(_ light: UInt32, _ dark: UInt32) -> Color {
        func ns(_ h: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((h >> 16) & 0xFF) / 255, green: CGFloat((h >> 8) & 0xFF) / 255, blue: CGFloat(h & 0xFF) / 255, alpha: 1)
        }
        let l = ns(light), d = ns(dark)
        return Color(NSColor(name: nil, dynamicProvider: { appearance in   // Color(_:) rather than Color(nsColor:), which needs macOS 12
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? d : l
        }))
    }
}

// Light, Dark or System (follows macOS, live). Saved in the app's settings and applied at launch.
enum ThemeMode {
    static let key = "v5.theme"
    static var saved: String {
        let s = UserDefaults.standard.string(forKey: key) ?? "system"
        return s == "light" || s == "dark" ? s : "system"
    }
    static func apply(_ mode: String) {
        guard let app = NSApp else { return }
        app.appearance = mode == "light" ? NSAppearance(named: .aqua) : mode == "dark" ? NSAppearance(named: .darkAqua) : nil
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) { ThemeMode.apply(ThemeMode.saved) }
}

enum Theme {
    // Light is the original warm-grey chassis; Dark keeps the same idea (one display, darker than everything around
    // it, orange as the only accent).
    static let chassis = Color.themed(0xD8D5CE, 0x3A3632), pane = Color.themed(0xE4E1DA, 0x423E39)
    static let selected = Color.themed(0xE9E6E0, 0x4C4741), hover = Color.themed(0xE0DDD6, 0x45403A)
    static let screen = Color.themed(0x121212, 0x0B0B0A), screenInk = Color(hex: 0xE9E6DF), screenMuted = Color(hex: 0x8A8A86)
    static let track = Color(hex: 0x3A3A38), used = Color(hex: 0x6F6C66)
    static let ink = Color.themed(0x1B1B1A, 0xECE9E3), muted = Color.themed(0x55524C, 0xBDB8B0)
    static let soft = Color.themed(0x57534D, 0xB2ADA5), line = Color.themed(0xC3BFB6, 0x58534C)
    static let orange = Color(hex: 0xFF5B1F), orangeDeep = Color.themed(0x9A3409, 0xFF7A45)   // deep orange: text and links
    static let orangeShadow = Color(hex: 0xB5400F)   // the shadow under the orange key, in both
    static let onOrange = Color(hex: 0x1B1B1A)       // text, ticks and dashes on orange, in both
    static let key = Color.themed(0xECEAE5, 0x4E4943), keyShadow = Color.themed(0xA9A59C, 0x1E1C1A)
    static let disabled = Color.themed(0x9A968F, 0x807B74), keyOff = Color.themed(0xD0CDC6, 0x46413B)

    static func display(_ s: CGFloat) -> Font { .custom("BigShouldersDisplay-Black", size: s) }
    static func sans(_ s: CGFloat) -> Font { .custom("SchibstedGrotesk-Regular", size: s) }
    static func semi(_ s: CGFloat) -> Font { .custom("SchibstedGrotesk-SemiBold", size: s) }
    static func bold(_ s: CGFloat) -> Font { .custom("SchibstedGrotesk-Bold", size: s) }
    static func mono(_ s: CGFloat) -> Font { .custom("IBMPlexMono-Regular", size: s) }
    static func monoSemi(_ s: CGFloat) -> Font { .custom("IBMPlexMono-SemiBold", size: s) }

    // Names a newcomer can act on without opening anything: the first is the no-worry clean.
    static func tierName(_ l: Level) -> String { l == .safe ? "Quick clean" : l == .review ? "Big caches & history" : "Deep clean" }
    static func tierDesc(_ l: Level) -> String { l == .safe ? "Caches and leftovers that rebuild" : l == .review ? "Big caches that download again, or old history" : "Old AI chats, old downloads, folders you added" }
    // one plain line under each section's heading, so nobody has to guess what's in it
    static func tierExplain(_ l: Level) -> String {
        l == .safe ? "Caches, temp files and leftovers that apps and macOS rebuild or no longer need. Your files, logins and passwords aren't touched."
        : l == .review ? "Things that download again when they're needed, or history you might still want."
        : "Old AI chats and the files they made, old installers in Downloads, and folders you added. Nothing here is ticked for you."
    }
    // the last two words held together, so a wrapped line never ends with one word on its own
    static func keepLastTwo(_ s: String) -> String {
        guard let r = s.range(of: " ", options: .backwards) else { return s }
        return s.replacingCharacters(in: r, with: "\u{00A0}")
    }
    // the one thing to do in each section, on its own highlighted line
    static func tierCta(_ l: Level) -> String {
        l == .safe ? "Clean this every time you open Space Hunter: it's always safe."
        : l == .review ? "Tick what you won't need soon. Each item says what comes back, and how."
        : "This may include your work. Open each item and check before cleaning."
    }
}

// A square hardware key: light, orange when primary, dark when toggled (a lit segment).
struct KeyStyle: ButtonStyle {
    var primary = false
    var toggled = false
    var big = false
    var accent = false   // a tool of its own (the Storage map): marked by its block icon, no outline
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let fill = !enabled ? Theme.keyOff : toggled ? Theme.ink : primary ? Theme.orange : Theme.key
        let shadow = !enabled ? Theme.line : toggled ? Color.black : primary ? Theme.orangeShadow : Theme.keyShadow
        let text = !enabled ? Theme.disabled : toggled ? Theme.pane : primary ? Theme.onOrange : Theme.ink
        return configuration.label
            .textCase(.uppercase).font(Theme.semi(big ? 14 : 12))
            .foregroundColor(text)
            .padding(.horizontal, big ? 28 : 14).frame(minWidth: big ? 230 : 30, minHeight: big ? 44 : 32)
            .background(RoundedRectangle(cornerRadius: 4).fill(fill))
            .background(RoundedRectangle(cornerRadius: 4).fill(shadow).offset(y: pressed ? 0 : 2))
            .offset(y: pressed ? 2 : 0)
            .contentShape(Rectangle())
    }
}

// four blocks of different sizes: a tiny picture of the Storage map
struct MapIcon: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle().fill(Theme.ink).frame(width: 7, height: 12)
            Rectangle().fill(Theme.ink).frame(width: 6, height: 7).offset(x: 8)
            Rectangle().fill(Theme.ink).frame(width: 3, height: 4).offset(x: 8, y: 8)
            Rectangle().fill(Theme.ink).frame(width: 2, height: 4).offset(x: 12, y: 8)
        }.frame(width: 14, height: 12, alignment: .topLeading)
    }
}

struct Hatch: View {
    var ink = Theme.orange
    var ground = Theme.track
    var body: some View {
        HatchLines().stroke(ink, lineWidth: 1.5)
            .background(ground).clipped()
    }
}

// The hatch's diagonal lines, 5 pt apart, as a shape (a Canvas would need macOS 12)
struct HatchLines: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path(); var x: CGFloat = -r.height
        while x < r.width { p.move(to: CGPoint(x: x, y: r.height)); p.addLine(to: CGPoint(x: x + r.height, y: 0)); x += 5 }
        return p
    }
}

// MARK: - Drawing and timing that work on macOS 11
// SwiftUI's Canvas and TimelineView arrived in macOS 12. These two small stand-ins do the same jobs on every version,
// so there's one code path and the app looks and moves the same on 11, 12 and newer.

// A drawing written like a Canvas (fill, stroke, draw text, in the view's own points), recorded as steps and shown as
// ordinary shapes and text stacked in order. The calls carry Canvas's names, so the drawing code reads as before.
struct Sketch {
    struct Shading {   // what Canvas calls a shading; here always a plain colour (.color(...), as in the Canvas calls)
        let ink: Color
        static func color(_ c: Color) -> Shading { Shading(ink: c) }
    }
    enum Step {
        case fill(Path, Color)
        case stroke(Path, Color, StrokeStyle)
        case text(Text, CGPoint, UnitPoint)
        case erase(Path)
    }
    private(set) var steps: [Step] = []
    private(set) var erases = false

    mutating func fill(_ p: Path, with s: Shading) { steps.append(.fill(p, s.ink)) }
    mutating func stroke(_ p: Path, with s: Shading, style: StrokeStyle) { steps.append(.stroke(p, s.ink, style)) }
    mutating func stroke(_ p: Path, with s: Shading, lineWidth: CGFloat = 1) { stroke(p, with: s, style: StrokeStyle(lineWidth: lineWidth)) }
    // the text at its own natural size, with the given point of it (its top centre, its centre, ...) placed at `at`
    mutating func draw(_ t: Text, at: CGPoint, anchor: UnitPoint = .center) { steps.append(.text(t, at, anchor)) }
    // clears what was drawn before under this shape (the moon icon: a disc with a bite out of it)
    mutating func erase(_ p: Path) { steps.append(.erase(p)); erases = true }
}

// Shows a Sketch: fills the space it's given, like a Canvas does.
struct SketchView: View {
    let paint: (inout Sketch, CGSize) -> Void
    init(_ paint: @escaping (inout Sketch, CGSize) -> Void) { self.paint = paint }
    var body: some View {
        if #available(macOS 12, *), SketchView.canvas { SketchCanvas(paint: paint) } else { legacy }
    }
    // Canvas draws with the graphics chip. A virtual Intel Mac has only a stand-in for one, and Canvas ends the app there.
    static let canvas: Bool = {
        #if arch(x86_64)
        guard let chip = MTLCreateSystemDefaultDevice() else { return false }
        return !chip.name.contains("Paravirtual")
        #else
        return true
        #endif
    }()
    // macOS 11, and Macs where Canvas can't draw: each step becomes an ordinary shape or text, stacked in order
    var legacy: some View {
        GeometryReader { g in
            let s = SketchView.record(g.size, paint)
            // only a drawing that erases needs its own layer, so the erasing can't reach what's behind the view
            if s.erases { SketchLayers(sketch: s, size: g.size).compositingGroup() } else { SketchLayers(sketch: s, size: g.size) }
        }
    }
    static func record(_ size: CGSize, _ paint: (inout Sketch, CGSize) -> Void) -> Sketch {
        var s = Sketch(); paint(&s, size); return s
    }
}

// macOS 12 and newer: the same steps replayed into a real Canvas, which draws them in place every frame (the finish has
// dozens of moving pieces; as separate views that would be far heavier)
@available(macOS 12, *)
struct SketchCanvas: View {
    let paint: (inout Sketch, CGSize) -> Void
    var body: some View {
        Canvas { ctx, size in
            let s = SketchView.record(size, paint)
            for step in s.steps {
                switch step {
                case .fill(let p, let c): ctx.fill(p, with: .color(c))
                case .stroke(let p, let c, let st): ctx.stroke(p, with: .color(c), style: st)
                case .text(let t, let at, let a): ctx.draw(t, at: at, anchor: a)
                case .erase(let p):   // only what this canvas drew before is cleared
                    var e = ctx; e.blendMode = .destinationOut; e.fill(p, with: .color(.black))
                }
            }
        }
    }
}

struct SketchLayers: View {
    let sketch: Sketch
    let size: CGSize
    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(sketch.steps.indices, id: \.self) { i in layer(sketch.steps[i]) }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
    @ViewBuilder
    func layer(_ step: Sketch.Step) -> some View {
        switch step {
        case .fill(let p, let c):
            p.fill(c)
        case .stroke(let p, let c, let st):
            p.stroke(c, style: st)
        case .text(let t, let at, let a):
            // an overlay never changes the size of what it sits on, so text near an edge can't shift the drawing
            Color.clear.overlay(
                t.fixedSize()
                    .alignmentGuide(HorizontalAlignment.leading) { d in d.width * a.x - at.x }
                    .alignmentGuide(VerticalAlignment.top) { d in d.height * a.y - at.y },
                alignment: .topLeading)
        case .erase(let p):
            p.fill(Color.black).blendMode(.destinationOut)
        }
    }
}

// The clock behind a Ticker. While running it publishes the time every `interval` seconds; it skips frames while its
// window is hidden (minimised, covered or on another Space), as TimelineView does, so nothing redraws unseen.
final class FrameClock: ObservableObject {
    @Published private(set) var now = Date()
    let interval: TimeInterval
    weak var window: NSWindow?
    private var timer: Timer?
    init(interval: TimeInterval) { self.interval = interval }
    func run(_ on: Bool) {
        if !on { timer?.invalidate(); timer = nil; return }
        guard timer == nil else { return }
        now = Date()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if let w = self.window, !w.occlusionState.contains(.visible) { return }
            self.now = Date()
        }
        t.tolerance = interval * 0.1
        RunLoop.main.add(t, forMode: .common)   // keeps going while a menu is open or the window is being dragged
        timer = t
    }
    deinit { timer?.invalidate() }
}

// Redraws its content with the current time: every display frame (1/60 s) by default, like TimelineView(.animation),
// or every second with every: 1, like TimelineView(.periodic(by: 1)). paused: true holds the last time and stops the
// timer. Anything it moves is placed by the clock, so a late frame never makes it jump.
struct Ticker<Content: View>: View {
    let paused: Bool
    let interval: TimeInterval
    let content: (Date) -> Content
    @StateObject private var clock: FrameClock
    init(every interval: TimeInterval = 1.0 / 60, paused: Bool = false, @ViewBuilder content: @escaping (Date) -> Content) {
        self.paused = paused
        self.interval = interval
        self.content = content
        _clock = StateObject(wrappedValue: FrameClock(interval: interval))
    }
    var body: some View {
        if #available(macOS 12, *) {
            // macOS 12 and newer: TimelineView, which follows the display (120 frames a second on a ProMotion screen)
            if interval >= 0.5 {
                TimelineView(.periodic(from: Date(), by: interval)) { tl in content(tl.date) }
            } else {
                TimelineView(.animation(minimumInterval: nil, paused: paused)) { tl in content(tl.date) }
            }
        } else { legacy }
    }
    // macOS 11: a timer at 60 frames a second
    var legacy: some View {
        let c = clock
        return content(c.now)
            .background(WindowSpy { w in c.window = w })
            .onAppear { clock.run(!paused) }
            .onDisappear { clock.run(false) }
            .onChange(of: paused) { p in clock.run(!p) }
    }
}

// Tells its owner which window it's in, once it's in one (and again if it moves); never on every redraw.
struct WindowSpy: NSViewRepresentable {
    let found: (NSWindow?) -> Void
    final class Spy: NSView {
        var found: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); found?(window) }
    }
    func makeNSView(context: Context) -> Spy { let v = Spy(); v.found = found; return v }
    func updateNSView(_ nsView: Spy, context: Context) {}
}

// A tick box: empty (an ink outline), all (orange with a tick), some (orange with a dash, files picked by hand),
// grey when there's nothing to clean, or greyed when something around it decides (locked).
struct Check: View {
    let on: Bool
    var empty = false
    var partial = false
    var locked = false
    var body: some View {
        let filled = !empty && (on || partial)
        let fill: Color = !filled ? Color.clear : locked ? Theme.line : Theme.orange
        let edge: Color = empty || locked ? Theme.line : filled ? Theme.orange : Theme.ink
        ZStack {
            RoundedRectangle(cornerRadius: 2).fill(fill)
            RoundedRectangle(cornerRadius: 2).stroke(edge, lineWidth: 1.6)
            if filled && partial && !on {
                Rectangle().fill(Theme.onOrange).frame(width: 9, height: 2.4)
            } else if filled {
                Path { p in p.move(to: CGPoint(x: 4, y: 8.5)); p.addLine(to: CGPoint(x: 7.5, y: 12)); p.addLine(to: CGPoint(x: 13, y: 5)) }
                    .stroke(Theme.onOrange, style: StrokeStyle(lineWidth: 2.2, lineCap: .square))
            }
        }
        .frame(width: 17, height: 17)
    }
}

struct Chevron: View {
    var color: Color
    var body: some View {
        Path { p in p.move(to: CGPoint(x: 1, y: 1)); p.addLine(to: CGPoint(x: 7, y: 7)); p.addLine(to: CGPoint(x: 1, y: 13)) }
            .stroke(color, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            .frame(width: 9, height: 14)
    }
}

// MARK: - App state

final class AppState: ObservableObject {
    @Published var cats: [Cat] = Engine.build()
    @Published var tier: Level = .safe
    @Published var openID: String? { didSet { if openID != oldValue { notesOpen = false; ageOpen = false } } }
    @Published var notesOpen = false           // the open item's full notes, in its panel
    @Published var ageOpen = false             // its age controls
    @Published var drives: [DriveInfo] = []    // empty until they've been read
    private var testApplied = false
    @Published var scanning = 0
    var lastScanTick = Date()   // the scan started or an item finished; a long pause means macOS is asking for access
    @Published var disk = Engine.disk()
    @Published var status = ""
    @Published var freedAll = Engine.freedAllTime()
    @Published var cleaning = false        // the cleaning window is showing
    @Published var cleanRunning = false    // a clean is in progress
    @Published var cleanDone = false
    @Published var cleanStopped = false
    @Published var freed: Int64 = 0
    @Published var trashed: Int64 = 0
    @Published var cleanedFiles: Int64 = 0
    @Published var skipped: Int64 = 0
    @Published var currentItem = ""
    @Published var log: [String] = []
    @Published var expected: Int64 = 1
    @Published var update: ReleaseInfo?
    @Published var asking = false              // the card is asking about the public totals (an update card wins)
    var askShown = false                       // asked by itself already this launch
    let guideSeenAtStart = GuideModel.seen     // asked only on a launch after the first-run guide was seen
    private var scanGen: [String: Int] = [:]   // per item: which measurement is the newest
    @Published var results: [String] = []      // one plain line per item, shown when a clean is done
    // for the finish: what each item freed, and the disk measured before and after (never a made-up number)
    @Published var freedItems: [FreedItem] = []
    @Published var freeBefore: Int64 = 0
    @Published var freeAfter: Int64 = -1
    @Published var diskTotal: Int64 = 0
    @Published var diskName = ""
    @Published var cleanSeconds: Double = 0
    @Published var lastBin: LastBin? = nil      // what the last clean put in the Trash and is still there
    @Published var testShow = ""                // test hook: a window to open
    @Published var binBusy = false              // it's being put back, or emptied
    @Published var binSaid = ""                 // what that came to
    @Published var binBack = false              // it was put back (or else emptied)
    @Published var panelWidth: CGFloat = PanelSize.saved
    private var counter: Counter?
    // a few items are measured at once (an SSD answers several folder reads in parallel)
    private let scanQ = DispatchQueue(label: "scan", attributes: .concurrent)
    private let scanSlots = DispatchSemaphore(value: 4)

    @Published var theme = ThemeMode.saved   // "light", "dark" or "system"

    var open: Cat? { cats.first { $0.id == openID } }
    var selectedBytes: Int64 { cats.filter { $0.included }.reduce(0) { $0 + $1.cleanBytes } }
    // what's free at once and what waits in the Trash are never one figure
    var cleanWords: String {
        let all: Int64 = selectedBytes
        var bin: Int64 = 0
        for c in cats where c.included { for d in Set(c.on.keys).union(c.pickOn.keys) { bin += c.binOn(d) } }
        return bin < 1_048_576 || all - bin < 1_048_576 ? "Clean " + Engine.fmt(all) : "Clean " + Engine.fmt(all - bin) + " + Trash " + Engine.fmt(bin)
    }
    var heldBack: Int64 { cats.filter { !$0.included }.reduce(0) { $0 + $1.heldBack } }
    // the section with the most you haven't ticked
    var mostUnticked: Level? {
        func sum(_ l: Level) -> Int64 { cats.filter { $0.level == l && !$0.included && $0.kind != .trash }.reduce(0) { $0 + $1.bytes } }
        return [Level.review, Level.caution].max { sum($0) < sum($1) }
    }
    var notTicked: Int64 { cats.filter { !$0.included && !$0.isSafe && $0.kind != .trash }.reduce(0) { $0 + $1.bytes } }

    init() {
        let c = NSWorkspace.shared.notificationCenter   // a disk plugged in or taken out
        for n in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            c.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.loadDrives() }
        }
    }

    func loadDrives() {
        DispatchQueue.global(qos: .userInitiated).async {
            var all: [DriveInfo] = DriveInfo.all()
            if let n = TestRun.number("--disks") {   // test hook: made-up extra disks
                let gb: Int64 = 1_073_741_824
                let names: [String] = ["Projects", "Backup", "Photos", "Archive", "Games", "Media", "Old Mac", "Spare"]
                all = Array(all.prefix(1))
                for i in 0..<max(0, min(n - 1, names.count)) {
                    all.append(DriveInfo(id: Int32(1001 + i), name: names[i], free: Int64(153 - 14 * i) * gb, total: Int64(931 - 90 * i) * gb, removable: false))
                }
            }
            let ready = all
            DispatchQueue.main.async { self.drives = ready }
        }
    }
    var diskLines: [DiskLine] {
        let own = DriveInfo(id: Disks.system, name: diskOwnName, free: disk.free, total: disk.total, removable: false)
        return DiskLine.arrange([own] + drives.filter { $0.id != Disks.system }, cats, busy: scanning > 0 || cleanRunning)
    }
    private let diskOwnName = Engine.diskName()

    // ticked items that aren't plain caches, biggest first
    var risks: [Cat] {
        cats.filter { $0.included && !$0.isSafe && ($0.bytes > 0 || $0.files > 0) }.sorted { $0.cleanBytes > $1.cleanBytes }
    }
    static func riskText(_ risks: [Cat]) -> String {
        guard let first = risks.first else { return "" }
        var s: String = "Includes " + (first.kind == .trash ? "your " : "") + first.shortName
        if first.cleanBytes > 0 { s += ", " + Engine.fmt(first.cleanBytes) }
        if risks.count > 1 { s += ", and \(risks.count - 1) more to check" }
        return s
    }
    func reveal(_ c: Cat) { tier = c.level; openID = c.id }

    // You confirmed: what's kept now stays kept for that whole clean.
    static func freeze(_ sel: [Cat]) -> [Cat] {
        let kept: [String] = Keep.all + Custom.skip
        return sel.map { (c: Cat) -> Cat in var s = c; s.keptThen = kept; return s }
    }

    // test hook, once the first scan is done: --tick <ids>, --open <id or risk>, --part about|age
    private func applyTest() {
        if testApplied || !TestRun.has("--test-run") { return }
        testApplied = true
        for id in TestRun.value("--tick")?.components(separatedBy: ",") ?? [] { toggle(id) }
        if TestRun.has("--wide") {   // as big a window as the screen has, with the panel as wide as it goes
            panelWidth = 2000
            if let w = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 600 }), let s = NSScreen.main { w.setFrame(s.visibleFrame, display: true) }
        }
        if TestRun.has("--binned") { lastBin = LastBin(when: Date().addingTimeInterval(-3600), bytes: 240 * 1_048_576, names: ["holiday-video.mov", "old project"]) }
        if let s = TestRun.value("--show") { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.testShow = s } }
        if let p = TestRun.value("--pick"), let i = cats.firstIndex(where: { $0.id == p }) {   // everything held back in it, or all its recent chats
            cats[i].picks = cats[i].byChat ? [Chats.token(.chats, fresh: true)] : Set(cats[i].runs.filter { $0.why != nil && !$0.firm }.map { $0.key })
            picksChanged(p)
        }
        if let what = TestRun.value("--open") {
            let c: Cat? = what == "risk" ? risks.first : cats.first { $0.id == what }
            if let found = c { reveal(found) }
        }
        let part: String? = TestRun.value("--part")
        notesOpen = part == "about"; ageOpen = part == "age"
    }

    func setTheme(_ mode: String) {
        theme = mode
        UserDefaults.standard.set(mode, forKey: ThemeMode.key)
        ThemeMode.apply(mode)
    }

    // What Clean would clean now, as frozen copies: changing ticks, ages or Reset can't alter a running clean, and an
    // item with files picked by hand counts only those.
    func cleanSelection() -> [Cat] {
        cats.filter { ($0.checked && ($0.bytes > 0 || $0.files > 0)) || $0.picksGo }
            .sorted { ($0.kind == .trash ? 0 : 1) < ($1.kind == .trash ? 0 : 1) }
            .flatMap { (c: Cat) -> [Cat] in
                // a ticked item with some of your own files ticked too is two entries: its leftovers are simply deleted,
                // your files go to the Trash
                var out: [Cat] = []
                if c.checked && (c.bytes > 0 || c.files > 0) { var s = c; s.picks = []; out.append(s) }
                if c.picksGo {
                    var s = c
                    s.checked = false; s.bytes = c.pickBytes; s.files = c.pickFiles
                    s.name = c.byChat ? Chats.pickName(c) : c.name + " (your picks)"
                    if !out.isEmpty { s.id = c.id + "#picks" }   // each line of the list needs a name of its own
                    out.append(s)
                }
                return out
            }
    }

    // The item's tick or its hand-picked files changed (in the item's file list): save and measure it again.
    func picksChanged(_ id: String) {
        guard let i = cats.firstIndex(where: { $0.id == id }) else { return }
        cats[i].pickBytes = -1; cats[i].pickFiles = 0
        save(cats[i]); scan([id])
    }

    // the item's box in the list: picked -> none, none -> all, all -> none (picks are cleared either way)
    func toggle(_ id: String) {
        guard let i = cats.firstIndex(where: { $0.id == id }) else { return }
        let picked = cats[i].partial
        cats[i].checked = !picked && !cats[i].checked
        cats[i].picks = []; cats[i].pickBytes = -1; cats[i].pickFiles = 0
        save(cats[i])
    }

    // Tick all never empties the Trash along the way: that's a tick of its own (unless the Trash is all there is).
    func forAll(_ idx: [Int]) -> [Int] {
        let most: [Int] = idx.filter { cats[$0].kind != .trash && !cats[$0].onlyHeld }
        return most.isEmpty ? idx : most
    }

    // The small box on a section's column: ticks every item in it that has something to clean, or unticks them all
    // when all are ticked already (picks are cleared either way). The open section stays as it is.
    func tickSection(_ lvl: Level) {
        let idx = cats.indices.filter { cats[$0].level == lvl && cats[$0].refused == nil && (cats[$0].bytes > 0 || cats[$0].files > 0) }
        guard !idx.isEmpty else { return }
        let most: [Int] = forAll(idx)
        let on: Bool = !most.allSatisfy { cats[$0].checked }
        for i in (on ? most : idx) {
            cats[i].checked = on
            cats[i].picks = []; cats[i].pickBytes = -1; cats[i].pickFiles = 0
            save(cats[i])
        }
    }

    func save(_ c: Cat) {
        if TestHome.dir != nil { return }
        let d = UserDefaults.standard
        d.set(c.checked && c.remembered, forKey: "v4.checked.\(c.id)")
        d.set(c.ageMinutes, forKey: "v4.age.\(c.id)")
        d.set(c.lastAge, forKey: "v4.last.\(c.id)")
    }

    // Deep clean ticks aren't saved, so they're carried over when the list is only being rebuilt
    func reload() {
        let ticked = Set(cats.filter { $0.checked && !$0.remembered }.map { $0.id })
        var list = Engine.build()
        for i in list.indices where ticked.contains(list[i].id) && list[i].refused == nil { list[i].checked = true }
        cats = list; scan()
    }

    func scan(_ ids: [String]? = nil) {
        if cleanRunning { return }   // measured again once the clean is done
        if ids == nil { Frames.forget(); if !TestRun.has("--binned") { readLastBin() } }
        // Safe-to-delete items first, so the ticked total and the CLEAN key are ready first
        let targets = cats.indices.filter { ids == nil || ids!.contains(cats[$0].id) }.sorted { cats[$0].level.rawValue < cats[$1].level.rawValue }
        lastScanTick = Date()
        for i in targets {
            cats[i].scanned = false
            scanGen[cats[i].id, default: 0] += 1
            let gen = scanGen[cats[i].id]!
            let snapshot = cats[i]
            scanning += 1
            scanQ.async { [scanSlots] in
                scanSlots.wait(); defer { scanSlots.signal() }
                let cnt = Counter()
                Engine.process(snapshot, delete: false, toTrash: false, cnt: cnt)
                // with files picked by hand: also what those come to
                var picked: (files: Int64, bytes: Int64) = (0, -1)
                var pickedOn: [Int32: Int64] = [:]
                if !snapshot.picks.isEmpty {
                    let pc = Counter()
                    var now: Cat = snapshot
                    now.runs = cnt.runs
                    Engine.processPicks(now, delete: false, toTrash: false, cnt: pc)
                    picked = (pc.files, pc.bytes); pickedOn = pc.on
                }
                let pickedNow = picked, pickedOnNow = pickedOn
                var on: [Int32: Int64] = cnt.on
                if snapshot.kind == .trash, TestRun.number("--disks") != nil { on = [1001: cnt.bytes] }   // test hook
                let onNow = on
                DispatchQueue.main.async {
                    if self.scanGen[snapshot.id] == gen, let j = self.cats.firstIndex(where: { $0.id == snapshot.id }) {
                        self.cats[j].yours = cnt.yours; self.cats[j].keptBytes = cnt.kept
                        self.cats[j].held = cnt.held; self.cats[j].runs = cnt.runs
                        self.cats[j].files = cnt.files; self.cats[j].bytes = cnt.bytes; self.cats[j].scanned = true
                        self.cats[j].pickFiles = pickedNow.files; self.cats[j].pickBytes = pickedNow.bytes
                        self.cats[j].on = onNow; self.cats[j].pickOn = pickedOnNow; self.cats[j].denied = cnt.denied
                    }
                    self.scanning -= 1
                    self.lastScanTick = Date()
                    self.status = self.scanning == 0 && Keep.unread ? Keep.unreadLine : self.scanning > 0 ? "Scanning \(snapshot.name)…" : (self.freedAll.0 == 0 ? "Quick clean is ticked for you: press Clean, check the list, and it's done." : "Scan done. Click a row to see what it is. Nothing is deleted until you press Clean.")
                    if self.scanning == 0 { self.disk = Engine.disk(); self.freedAll = Engine.freedAllTime(); self.loadDrives(); self.applyTest() }
                }
            }
        }
    }

    func setAge(_ id: String, _ minutes: Int) {
        guard let i = cats.firstIndex(where: { $0.id == id }) else { return }
        cats[i].ageMinutes = minutes; if minutes > 0 { cats[i].lastAge = minutes }
        save(cats[i]); scan([id])
    }

    func resetAll() {
        for i in cats.indices {
            cats[i].checked = cats[i].isSafe; cats[i].ageMinutes = cats[i].defaultAge
            cats[i].lastAge = cats[i].defaultAge > 0 ? cats[i].defaultAge : 14 * Engine.day
            cats[i].picks = []; cats[i].pickBytes = -1; cats[i].pickFiles = 0
            save(cats[i])
        }
        scan()
        status = "Back to recommended: only Quick clean ticked, the usual ages. Protected folders stay protected."
    }

    func clean(toTrash: Bool, sel: [Cat]) {
        // sel: the frozen copies the confirm sheet showed (cleanSelection); the Trash item always runs first, so files
        // moved to the Trash in this clean are never emptied by it
        guard !sel.isEmpty, TestHome.dir == nil else { return }
        if binBusy { status = "Still working on your last clean's files. Try again in a moment."; return }   // the two never overlap
        let cleanedIDs = Set(sel.map { $0.id })
        let anyWork: Bool = sel.contains { $0.work && $0.kind != .trash }
        for j in cats.indices where !cats[j].remembered && !cleanedIDs.contains(cats[j].id) { cats[j].checked = false }   // ticked, but nothing in it to clean now
        expected = max(1, sel.reduce(0) { $0 + $1.bytes })
        freed = 0; trashed = 0; cleanedFiles = 0; skipped = 0; log = []
        // the disk before anything goes, for the ring at the end
        let before = Engine.disk()
        freeBefore = before.free; diskTotal = before.total; freeAfter = -1; diskName = Engine.diskName()
        freedItems = []; cleanSeconds = 0
        let started = Date()
        cleanDone = false; cleanStopped = false; cleaning = true; cleanRunning = true
        status = "Cleaning in its own window. You can keep looking around here; Clean is ready again when it's done."
        let cnt = Counter(); counter = cnt
        LastClean.begin(); lastBin = nil; binSaid = ""
        var pending: [String] = []
        let lock = cnt.lock
        cnt.onItem = { path, size, ok, bin in
            let p = path.replacingOccurrences(of: Engine.home.path, with: "~")
            lock.lock(); pending.append((ok ? (bin ? "bin  " : "del  ") + Engine.fmt(size) : "skip") + "  " + p); lock.unlock()
        }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { _ in
            lock.lock(); var batch = pending; pending.removeAll()
            let b = cnt.bytes, t = cnt.trashedBytes, f = cnt.files, s = cnt.skipped
            lock.unlock()
            if batch.count > 400 { let dropped = batch.count - 400; batch = ["   … \(dropped) more"] + batch.suffix(400) }
            self.log.append(contentsOf: batch)
            if self.log.count > 3000 { self.log.removeFirst(self.log.count - 3000) }
            self.freed = b; self.trashed = t; self.cleanedFiles = f; self.skipped = s
            // live progress in the main window too, even with the cleaning window minimised
            if self.cleanRunning { self.status = "Cleaning  ·  \(Engine.fmt(b)) freed" + (t > 0 ? " + \(Engine.fmt(t)) to the Trash" : "") + " so far.  You can keep looking around." }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            var summary: [String] = [], lines: [String] = []
            var items: [FreedItem] = []
            for (i, c) in sel.enumerated() where !cnt.cancel {
                DispatchQueue.main.async { self.currentItem = "ITEM \(i + 1) OF \(sel.count)  ·  \(c.name.uppercased())" }
                lock.lock(); let b0 = cnt.bytes, t0 = cnt.trashedBytes, f0 = cnt.files; lock.unlock()
                Engine.process(c, delete: true, toTrash: c.goesToTrash(toTrash, anyWork: anyWork), cnt: cnt)
                LastClean.note()
                lock.lock(); let b1 = cnt.bytes, t1 = cnt.trashedBytes, f1 = cnt.files; lock.unlock()
                items.append(FreedItem(name: c.name, bytes: b1 - b0, trashed: t1 - t0))
                summary.append("\(c.name): freed \(Engine.fmt(b1 - b0))" + (t1 > t0 ? " + \(Engine.fmt(t1 - t0)) to Trash" : "") + ", \(f1 - f0) files")
                lines.append("\(c.name)   ·   " + (b1 > b0 || t1 == t0 ? "\(Engine.fmt(b1 - b0)) freed" : "") + (t1 > t0 ? (b1 > b0 ? " + " : "") + "\(Engine.fmt(t1 - t0)) to the Trash" : ""))
            }
            Engine.log((cnt.cancel ? "STOPPED " : "CLEANED ") + "\(Engine.fmt(cnt.bytes)), \(cnt.files) files; skipped \(cnt.skipped). " + summary.joined(separator: " | "))
            LastClean.end()
            let after = Engine.disk()   // the disk once everything has gone
            let seconds = Date().timeIntervalSince(started)
            DispatchQueue.main.async {
                timer.fire(); timer.invalidate()
                self.log.append(contentsOf: summary.map { "— " + $0 })
                self.results = lines
                self.freedItems = items; self.freeAfter = after.free; self.cleanSeconds = seconds
                self.freed = cnt.bytes; self.trashed = cnt.trashedBytes; self.cleanedFiles = cnt.files; self.skipped = cnt.skipped
                self.cleanStopped = cnt.cancel; self.cleanDone = true; self.cleanRunning = false
                // picks and Deep clean ticks are for one clean
                for j in self.cats.indices where cleanedIDs.contains(self.cats[j].id) {
                    if !self.cats[j].remembered { self.cats[j].checked = false }
                    self.cats[j].picks = []; self.cats[j].pickBytes = -1; self.cats[j].pickFiles = 0
                }
                self.disk = Engine.disk(); self.scan()
                Stats.maybeSend(force: true)   // the total now includes this clean (only if you said yes; never in test runs)
                self.status = "Cleaning finished. The list is being measured again."
            }
        }
    }

    // What the last clean put in the Trash, and is still there.
    func readLastBin() {
        DispatchQueue.global(qos: .utility).async {
            let items: [Binned] = LastClean.still()
            let b: LastBin? = items.isEmpty ? nil : LastBin(when: LastClean.when, bytes: items.reduce(Int64(0)) { $0 + $1.size }, names: items.sorted { $0.size > $1.size }.map { Paths.name($0.from) })
            DispatchQueue.main.async { self.lastBin = b }
        }
    }
    func putBack() {
        if binBusy || cleanRunning { return }
        binBusy = true; binBack = true
        DispatchQueue.global(qos: .userInitiated).async {
            let said: String = LastClean.putBack().said
            DispatchQueue.main.async { self.binDone(said) }
        }
    }
    func emptyLast() {
        if binBusy || cleanRunning { return }
        binBusy = true; binBack = false
        DispatchQueue.global(qos: .userInitiated).async {
            let n: Int64 = LastClean.emptyThese()
            DispatchQueue.main.async { self.binDone(n > 0 ? "Emptied " + Engine.fmt(n) + " from the Trash" : "Nothing could be emptied") }
        }
    }
    private func binDone(_ said: String) {
        binBusy = false; binSaid = said; status = said + "."
        disk = Engine.disk(); freeAfter = freeAfter < 0 ? freeAfter : disk.free
        scan()
    }

    // The public-totals question: asked once (after the first-run guide, on a later launch), and again only when you
    // click the version number.
    func showAsk() {
        guard Stats.enabled, update == nil else { return }
        askShown = true; asking = true
    }
    func answerAsk(_ yes: Bool) {
        Stats.set(yes)
        if yes { Stats.maybeSend(force: true) }
        asking = false
        status = yes ? "Thanks: you're counted in the public totals. Click the version number to change it."
                     : "Not counted. Click the version number at the bottom right if you change your mind."
    }

    func stop() { counter?.cancel = true }
    func finishCleaning() { cleaning = false }
}

// MARK: - Updates
// Once per launch the app asks GitHub for the latest release of this repository (one small request; nothing about
// you is sent). Installing downloads the new app and its signature, refuses it unless the signature matches the
// project's public key (bundled in this app), swaps the app and reopens it. Without a bundled key it never installs.

struct ReleaseInfo { let version: String; let page: String?; let zipURL: URL; let sigURL: URL }

enum Updater {
    static let repo = "knox-101/space-hunter"
    static var current: String { (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0" }

    static func newer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    static func check(_ done: @escaping (ReleaseInfo?) -> Void) {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!, timeoutInterval: 10)
        req.setValue("SpaceHunter-updater", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            // GitHub's API allows 60 checks an hour per internet address; on shared Wi-Fi (a campus, an office) that runs
            // out, so fall back to the release page itself, which isn't limited that way
            guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = obj["tag_name"] as? String else { return checkByPage(done) }
            let v = tag.hasPrefix("v") || tag.hasPrefix("V") ? String(tag.dropFirst()) : tag
            guard newer(v, than: current) else { return done(nil) }
            var zip: URL?, sig: URL?
            for a in (obj["assets"] as? [[String: Any]]) ?? [] {
                guard let n = a["name"] as? String, let u = (a["browser_download_url"] as? String).flatMap(URL.init(string:)) else { continue }
                if n == "SpaceHunter-mac.zip" { zip = u } else if n == "SpaceHunter-mac.zip.sig" { sig = u }
            }
            guard let zip, let sig else { return done(nil) }
            done(ReleaseInfo(version: v, page: obj["html_url"] as? String, zipURL: zip, sigURL: sig))
        }.resume()
    }

    // The newest version from where github.com/.../releases/latest lands (e.g. .../releases/tag/v1.4.0); its files always
    // sit at the standard download addresses.
    static func checkByPage(_ done: @escaping (ReleaseInfo?) -> Void) {
        var req = URLRequest(url: URL(string: "https://github.com/\(repo)/releases/latest")!, timeoutInterval: 10)
        req.setValue("SpaceHunter-updater", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            let prefix = "/\(repo)/releases/tag/"
            guard let u = resp?.url, u.host == "github.com", u.scheme == "https", u.path.hasPrefix(prefix) else { return done(nil) }
            let tag = String(u.path.dropFirst(prefix.count))
            guard !tag.isEmpty, tag.allSatisfy({ $0.isNumber || $0 == "." || $0 == "v" || $0 == "V" }) else { return done(nil) }
            let final = "https://github.com" + u.path
            let v = tag.hasPrefix("v") || tag.hasPrefix("V") ? String(tag.dropFirst()) : tag
            guard newer(v, than: current),
                  let zip = URL(string: "https://github.com/\(repo)/releases/download/\(tag)/SpaceHunter-mac.zip"),
                  let sig = URL(string: "https://github.com/\(repo)/releases/download/\(tag)/SpaceHunter-mac.zip.sig") else { return done(nil) }
            done(ReleaseInfo(version: v, page: final, zipURL: zip, sigURL: sig))
        }.resume()
    }

    static func publicKey() -> SecKey? {
        guard let url = Bundle.main.url(forResource: "update-key", withExtension: "der"), let der = try? Data(contentsOf: url) else { return nil }
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        return SecKeyCreateWithData(der as CFData, attrs as CFDictionary, nil)
    }

    static func verify(_ data: Data, _ sig: Data, key: SecKey) -> Bool {
        SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, data as CFData, sig as CFData, nil)
    }

    // Where this copy really lives. An app downloaded from the internet and opened where it landed (usually Downloads)
    // is run by macOS from a hidden read-only copy ("App Translocation"), so it can't replace itself there: ask macOS for
    // the original. Returns nil when it's translocated and macOS won't say where from.
    static func realLocation() -> URL? {
        let here = Bundle.main.bundleURL
        guard here.path.contains("/AppTranslocation/") else { return here }
        typealias Original = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        guard let lib = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let sym = dlsym(lib, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        let f = unsafeBitCast(sym, to: Original.self)
        guard let u = f(here as CFURL, nil) else { return nil }
        let url = u.takeRetainedValue() as URL
        return url.path.contains("/AppTranslocation/") ? nil : url
    }

    // Returns nil when the new version is opening (the caller quits), or a sentence saying what happened instead.
    static func install(_ r: ReleaseInfo, say: @escaping (String) -> Void) -> String? {
        guard let key = publicKey() else { return "This copy wasn't built with the release key, so it can't check updates. Download the new version from GitHub instead." }
        let fm = FileManager.default
        var fresh: URL? = nil
        do {
            say("Downloading Space Hunter \(r.version) …")
            let zip = try Data(contentsOf: r.zipURL), sig = try Data(contentsOf: r.sigURL)
            say("Checking its signature …")
            guard verify(zip, sig, key: key) else { return "The download's signature didn't match, so it wasn't installed. Nothing was changed." }
            say("Installing …")
            let target = realLocation()
            // unpack beside the app (same disk), so the swap is a simple rename; the temporary folder if that's not allowed
            var dir = fm.temporaryDirectory.appendingPathComponent("SpaceHunter-update-\(UUID().uuidString)")
            if let t = target, let near = try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: t, create: true) { dir = near }
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let zipFile = dir.appendingPathComponent("update.zip")
            try zip.write(to: zipFile)
            let unzip = Process()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unzip.arguments = ["-x", "-k", zipFile.path, dir.path]
            try unzip.run(); unzip.waitUntilExit()
            let app = dir.appendingPathComponent("Space Hunter.app")
            guard unzip.terminationStatus == 0, fm.fileExists(atPath: app.path) else { return "The update didn't unpack. Nothing was changed." }
            try? fm.removeItem(at: zipFile)
            fresh = app
            guard let here = target, fm.isWritableFile(atPath: here.deletingLastPathComponent().path) else {
                return handOver(app, r.version, why: target == nil ? "macOS is running this copy from a protected place" : "this copy's folder can't be written to")
            }
            _ = try fm.replaceItemAt(here, withItemAt: app)
            // never quarantined again, so macOS won't run it from a hidden copy next time
            let clear = Process()
            clear.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
            clear.arguments = ["-dr", "com.apple.quarantine", here.path]
            try? clear.run(); clear.waitUntilExit()
            // reopen once this copy has quit
            let reopen = Process()
            reopen.executableURL = URL(fileURLWithPath: "/bin/sh")
            reopen.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", here.path]
            try reopen.run()
            return nil
        } catch {
            if let app = fresh, fm.fileExists(atPath: app.path) { return handOver(app, r.version, why: error.localizedDescription) }
            return "The update didn't install (\(error.localizedDescription)). Nothing was changed."
        }
    }

    // When this copy can't be replaced where it is: the checked new version goes to Downloads, shown in Finder, to drag
    // into Applications. Your settings stay either way.
    static func handOver(_ app: URL, _ version: String, why: String) -> String {
        let fm = FileManager.default
        let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? Engine.home
        let folder = downloads.appendingPathComponent("Space Hunter \(version)")
        let dest = folder.appendingPathComponent("Space Hunter.app")
        do {
            try? fm.removeItem(at: folder)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.moveItem(at: app, to: dest)
        } catch {
            return "The update couldn't be saved (\(error.localizedDescription)). Download it from GitHub instead."
        }
        DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([dest]) }
        return "Couldn't replace this copy (\(why)). The new version is in Downloads: quit, then drag it into Applications."
    }
}

// MARK: - Public totals
// Only if you say yes (asked once). Sent: a random ID made on this Mac, the version, "mac", and the total space freed
// and number of cleans so far. Never file names, paths, or anything about what was cleaned. At most once in 20 hours
// when a scan finishes, and after a clean. The choice, the ID and the last send are kept in the app's settings.
enum Stats {
    static let enabled = false   // off until the stats server is live: never asks, never sends
    static let endpoint = "https://space-hunter-stats.knox-101.workers.dev"   // the stats/ worker
    static let explained = "https://github.com/knox-101/space-hunter#public-totals"
    static let choiceKey = "share.choice", idKey = "share.id", lastKey = "share.last"

    static var choice: String { UserDefaults.standard.string(forKey: choiceKey) ?? "" }
    static var asked: Bool { choice == "yes" || choice == "no" }
    static var on: Bool { choice == "yes" }

    static func set(_ yes: Bool) {
        let d = UserDefaults.standard
        d.set(yes ? "yes" : "no", forKey: choiceKey)
        if yes && (d.string(forKey: idKey) ?? "").isEmpty { d.set(UUID().uuidString, forKey: idKey) }
        if !yes { d.removeObject(forKey: lastKey) }
    }

    // force: after a clean (so the total includes it) and right after you say yes
    static func maybeSend(force: Bool) {
        guard enabled else { return }
        if GuideModel.testRun { return }   // never from a test or screenshot run
        let d = UserDefaults.standard
        guard on, let id = d.string(forKey: idKey), !id.isEmpty else { return }
        let last = d.double(forKey: lastKey)   // seconds since 1970; 0 = never
        if !force && last > 0 && Date().timeIntervalSince1970 - last < 20 * 3600 { return }
        let all = Engine.freedAllTime()
        let obj: [String: Any] = ["id": id, "v": Updater.current, "os": "mac", "freed": max(0, all.0), "cleans": max(0, all.1)]
        guard let url = URL(string: endpoint + "/ping"), let body = try? JSONSerialization.data(withJSONObject: obj) else { return }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("SpaceHunter/\(Updater.current)", forHTTPHeaderField: "User-Agent")
        req.httpBody = body
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            // offline or blocked: try again another day
            if let h = resp as? HTTPURLResponse, h.statusCode >= 200, h.statusCode < 300 {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Stats.lastKey)
            }
        }.resume()
    }
}

// The public-totals question, in the update card's place and with its look.
struct AskBar: View {
    @EnvironmentObject var state: AppState
    var on: Bool { Stats.on }
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(Theme.orange).frame(width: 10, height: 10).padding(.trailing, 8)
            VStack(alignment: .leading, spacing: 3) {
                Text(on ? "You're counted in Space Hunter's public totals" : "Count yourself in Space Hunter's public totals?")
                    .font(Theme.semi(14)).foregroundColor(Theme.screenInk)
                Text("Shares only how much you've freed and your version. Never file names or what was cleaned.")
                    .font(Theme.sans(12)).foregroundColor(Theme.screenMuted).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("What's sent") { if let u = URL(string: Stats.explained) { NSWorkspace.shared.open(u) } }
                .buttonStyle(KeyStyle())
            Button(on ? "Stop" : "No thanks") { state.answerAsk(false) }.buttonStyle(KeyStyle())
            Button(on ? "Keep counting me" : "Count me in") { state.answerAsk(true) }.buttonStyle(KeyStyle(primary: true))
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 7).fill(Theme.screen))
        .padding(.horizontal, 18).padding(.vertical, 10)
    }
}

struct UpdateBar: View {
    @EnvironmentObject var state: AppState
    let release: ReleaseInfo
    @State private var message: String?
    @State private var busy = false
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(Theme.orange).frame(width: 10, height: 10).padding(.trailing, 8)
            VStack(alignment: .leading, spacing: 3) {
                Text("Space Hunter \(release.version) is ready").font(Theme.semi(14)).foregroundColor(Theme.screenInk)
                Text(message ?? "You have \(Updater.current). Updating takes a few seconds and keeps your settings.")
                    .font(Theme.sans(12)).foregroundColor(Theme.screenMuted).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("What's new") { if let p = release.page, let u = URL(string: p) { NSWorkspace.shared.open(u) } }
                .buttonStyle(KeyStyle()).disabled(busy)
            Button("Later") { state.update = nil }.buttonStyle(KeyStyle()).disabled(busy)
            Button(message == nil ? "Update & relaunch" : "Try again") {
                busy = true
                DispatchQueue.global(qos: .userInitiated).async {
                    let why = Updater.install(release) { m in DispatchQueue.main.async { message = m } }
                    DispatchQueue.main.async {
                        if why == nil { NSApp.terminate(nil) } else { message = why; busy = false }
                    }
                }
            }
            .buttonStyle(KeyStyle()).disabled(busy)
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 7).fill(Theme.screen))
        .padding(.horizontal, 18).padding(.vertical, 10)
    }
}

// MARK: - App

@main
struct SpaceHunterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate   // applies the saved theme at launch
    @StateObject private var state = AppState()
    init() {
        // test hook: SpaceHunter --test-verify <file> <sig> <key.der>  (prints and exits; used by CI)
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--test-verify"), a.count > i + 3,
           let d = try? Data(contentsOf: URL(fileURLWithPath: a[i + 1])), let s = try? Data(contentsOf: URL(fileURLWithPath: a[i + 2])),
           let k = try? Data(contentsOf: URL(fileURLWithPath: a[i + 3])),
           let key = SecKeyCreateWithData(k as CFData, [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic] as CFDictionary, nil) {
            let ok = Updater.verify(d, s, key: key)
            print(ok ? "SIGNATURE OK" : "SIGNATURE BAD"); exit(ok ? 0 : 1)
        }
        if a.contains("--test-logic") { exit(LogicTest.run()) }   // test hook: the cleaning rules, on throwaway files
        if a.contains("--test-run") && a.contains("--example") { TestRun.example() }   // test hook: a made-up home folder
        Fonts.register()
    }
    var body: some Scene {
        WindowGroup("Space Hunter") {
            MainView().environmentObject(state).frame(minWidth: 1000, minHeight: 680)
        }
        .windowStyle(.hiddenTitleBar)
        // The other three windows are AppKit windows (see AppWindows). They're listed in the Window menu, as SwiftUI
        // lists a window of its own there.
        .commands {
            CommandGroup(before: .windowList) {
                Button("Storage map") { AppWindows.shared.open("finder", state: state) }
                Button("Cleaning") { AppWindows.shared.open("cleaning", state: state) }
                Button("Protected folders") { AppWindows.shared.open("protect", state: state) }
            }
        }
    }
}

// The Storage map, Cleaning and Protected folders windows. SwiftUI's own single windows (Window scenes, opened with
// openWindow) need macOS 13, so each one is a plain AppKit window holding its SwiftUI view, with the same title, size
// and smallest size. There's never more than one of each: opening one that's open brings it to the front. Closing one
// throws its view away, so it starts afresh next time, as a SwiftUI window does.
final class AppWindows: NSObject, NSWindowDelegate {
    static let shared = AppWindows()
    // posted as a window closes, with its id as the object (the Storage map stops its scan, the Cleaning window ends
    // the clean's finish); the views' own onDisappear does the same, this makes sure of it
    static let willClose = Notification.Name("SpaceHunter.windowWillClose")

    struct Spec { let title: String; let size: CGSize; let minSize: CGSize }
    // minSize: the smallest each view allows (its .frame(minWidth:, minHeight:))
    static let specs: [String: Spec] = [
        "finder": Spec(title: "Storage map", size: CGSize(width: 940, height: 760), minSize: CGSize(width: 760, height: 520)),
        "cleaning": Spec(title: "Cleaning", size: CGSize(width: 780, height: 560), minSize: CGSize(width: 680, height: 480)),
        "protect": Spec(title: "Protected folders", size: CGSize(width: 720, height: 600), minSize: CGSize(width: 560, height: 420)),
    ]

    private var windows: [String: NSWindow] = [:]

    func open(_ id: String, state: AppState) {
        if let w = windows[id] {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
            return
        }
        guard let spec = AppWindows.specs[id] else { return }
        let view: AnyView
        switch id {
        case "finder": view = AnyView(FinderView().environmentObject(state))
        case "cleaning": view = AnyView(ProgressSheet().environmentObject(state))
        default: view = AnyView(ProtectView().environmentObject(state))
        }
        let host = NSHostingController(rootView: view)
        if #available(macOS 13, *) { host.sizingOptions = [.minSize] }   // never sized to the content's ideal size, as a SwiftUI window isn't
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: spec.size),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.contentViewController = host
        w.title = spec.title
        w.isReleasedWhenClosed = false   // this keeps it until it closes
        w.tabbingMode = .disallowed      // one of each, never a tab
        w.contentMinSize = spec.minSize
        w.setContentSize(spec.size)      // setting the content above sized the window to it; back to the usual size
        w.center()
        _ = w.setFrameAutosaveName("SpaceHunter." + id)   // where you last left it, if anywhere
        w.delegate = self
        windows[id] = w
        w.makeKeyAndOrderFront(nil)
    }

    func close(_ id: String) { windows[id]?.close() }

    // the Cleaning window's title follows the clean (Cleaning, Stopped, Done)
    func setTitle(_ id: String, _ title: String) {
        if let w = windows[id], w.title != title { w.title = title }
    }

    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, let id = windows.first(where: { $0.value === w })?.key else { return }
        NotificationCenter.default.post(name: AppWindows.willClose, object: id)
        windows[id] = nil
        w.delegate = nil
        w.saveFrame(usingName: "SpaceHunter." + id)   // where you left it ...
        _ = w.setFrameAutosaveName("")                 // ... and the name is free for the next window
        // take the SwiftUI view out once the window has gone, so its onDisappear runs and its state is let go
        DispatchQueue.main.async { w.contentViewController = nil }
    }
}

// MARK: - Main window

struct MainView: View {
    @EnvironmentObject var state: AppState
    @State private var confirm = false
    @StateObject private var guide = GuideModel()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Spacer()
                TopKeys(guide: { startGuide() })   // the guide key, then Light / Dark / System
            }
                .padding(.horizontal, 18).padding(.top, 6).padding(.bottom, 6)
            DisplayView().guidePart(0).padding(.horizontal, 18)
            HStack(spacing: 8) {
                Button { openWindow(id: "finder") } label: { HStack(spacing: 8) { MapIcon(); Text("Storage map") } }.buttonStyle(KeyStyle(accent: true))
                    .guidePart(2)
                Spacer()
                // no Scan again key: Back to recommended measures everything afresh
                Button("Protected folders") { openWindow(id: "protect") }.buttonStyle(KeyStyle())
                    .guidePart(5)
                Button("Back to recommended") { state.resetAll() }.buttonStyle(KeyStyle())
                    .guidePart(6)
                    .padding(.trailing, 4)
                Button(state.cleanRunning ? "Show cleaning" : state.scanning > 0 ? "Scanning …" : state.cleanWords) {
                    if state.cleaning { openWindow(id: "cleaning") } else { confirm = true }
                }
                .buttonStyle(KeyStyle(primary: true, big: true))
                .disabled(!state.cleaning && (state.scanning > 0 || state.selectedBytes == 0))
                // while scanning: a faint fill as items are measured, and a soft sheen passing over, so it reads as working
                .overlay(Group {
                    if state.scanning > 0 && !state.cleanRunning {
                        KeySheen(progress: state.cats.isEmpty ? 0 : Double(state.cats.filter { $0.scanned }.count) / Double(state.cats.count))
                            .clipShape(RoundedRectangle(cornerRadius: 4)).allowsHitTesting(false)
                    }
                })
                .guidePart(3)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            TierBar().guidePart(10).padding(.horizontal, 18).padding(.bottom, 4)
            GeometryReader { g in
                HStack(spacing: 0) {
                    CategoryList()
                    if let c = state.open {
                        DetailPanel(cat: c, most: PanelSize.most(g.size.width))
                            .frame(width: PanelSize.fit(state.panelWidth, g.size.width))
                            .guidePart(13)
                            .transition(.move(edge: .trailing))
                    }
                }
                .animation(.easeOut(duration: 0.26), value: state.openID)
            }
            if let u = state.update { UpdateBar(release: u) } else if state.asking { AskBar() } else {
                Rectangle().fill(Theme.line).frame(height: 1)
                HStack {
                    Text(state.status).font(Theme.sans(11)).foregroundColor(Theme.muted)
                    Spacer()
                    Text("Space Hunter \(Updater.current)").font(Theme.sans(10.5)).foregroundColor(Theme.soft)   // which version this is
                        .contentShape(Rectangle())
                        .onHover { h in if Stats.enabled { if h { NSCursor.pointingHand.push() } else { NSCursor.pop() } } }
                        .onTapGesture { if Stats.enabled { NSCursor.pop(); state.showAsk() } }   // change your answer about the public totals
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 22).padding(.vertical, 8)
            }
        }
        .background(Theme.chassis)
        .background(WindowReader { w in guide.window = w })
        // the first-run guide: the window dims and a lit cut-out sits on each real part in turn
        .overlayPreferenceValue(GuideAnchors.self) { anchors in
            GeometryReader { g in
                if guide.step != nil {
                    GuideOverlay(guide: guide, targets: guideTargets(g, anchors), size: g.size)
                }
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .onAppear {
            ThemeMode.apply(state.theme)
            state.scan(); state.loadDrives()
            Updater.check { r in
                DispatchQueue.main.async {
                    // an update wins over the public-totals question (which may be asked again on a later scan)
                    if r != nil && state.asking { state.asking = false; state.askShown = false }
                    state.update = r
                }
            }   // one quiet check; offline = nothing happens
            // what a guide step does before it points: open the biggest item's panel, or close the panel
            let s = state
            guide.enter = { step in
                if step == 3 {
                    let items = s.cats.filter { $0.level == s.tier && ($0.bytes > 0 || $0.files > 0) }
                    if let first = items.max(by: { $0.bytes < $1.bytes }) { s.openID = first.id }
                } else if step == 1 || step == 2 || step == 4 {
                    s.openID = nil
                }
            }
        }
        .onChange(of: state.testShow) { what in
            if what == "confirm" { confirm = true }
            if what == "storage" { openWindow(id: "finder") }
        }
        .sheet(isPresented: $confirm) { ConfirmSheet(confirm: $confirm).environmentObject(state) }
        .onChange(of: state.cleaning) { c in if c { openWindow(id: "cleaning") } }
        // once, the first time a scan finishes (never during a clean); if another window is in front, when this one is
        .onChange(of: state.scanning) { n in if n == 0 { autoGuide(); afterScan() } }
    }

    // the Storage map, Cleaning and Protected folders windows (one of each; see AppWindows)
    func openWindow(id: String) { AppWindows.shared.open(id, state: state) }

    // A scan finished: the daily public-totals send (only if you said yes), or the question, once.
    func afterScan() {
        let s = state
        if GuideModel.testRun { return }
        if Stats.asked { Stats.maybeSend(force: false) }
        else if s.guideSeenAtStart && !s.askShown && guide.step == nil && !s.cleaning && !s.cleanRunning && s.update == nil { s.showAsk() }
    }

    func startGuide() {
        state.openID = nil   // the item panel closes first
        guide.start()
    }

    func autoGuide() {
        let s = state
        guide.autoStart(when: { !s.cleaning && !s.cleanRunning }, before: { s.openID = nil })
    }

    // The parts the eight steps light, in order: the display; the section rail; the first three rows under the list's
    // header; the item panel; the Storage map key; Protected folders and Back to recommended together; Clean; the top-right keys.
    func guideTargets(_ g: GeometryProxy, _ a: [Int: Anchor<CGRect>]) -> [CGRect?] {
        func part(_ i: Int) -> CGRect? { a[i].map { g[$0] } }
        let rail: CGRect? = part(10).map { $0.insetBy(dx: -10, dy: 0) }
        var rows: CGRect? = nil
        if let l = part(11) {
            let top: CGFloat = max(l.minY, part(12).map { $0.maxY } ?? (l.minY + 110))
            let h: CGFloat = max(20, min(l.maxY - top, 3 * 56))
            rows = CGRect(x: l.minX + 8, y: top, width: l.width - 16, height: h)
        }
        // Protected folders and Back to recommended share one step: one cut-out around both keys
        let keep: CGRect? = { if let a = part(5), let b = part(6) { return a.union(b) }; return part(5) ?? part(6) }()
        return [part(0), rail, rows, part(13), part(2), keep, part(3), part(9)]
    }
}

// Top right: the guide key, then Light / Dark / System as three icon keys. Hovering one names it beside them.
struct TopKeys: View {
    @EnvironmentObject var state: AppState
    let guide: () -> Void
    @State private var hover: Int? = nil   // 0...2 theme, 3 guide
    let modes = ["light", "dark", "system"]
    let names = ["Light", "Dark", "System default"]
    var body: some View {
        let tip: String = hover == nil ? "" : hover == 3 ? "Guide: how Space Hunter works" : names[hover!] + (state.theme == modes[hover!] ? "  (on)" : "")
        HStack(spacing: 10) {
            // the label is always shown in full: it keeps its own width, in a reserved 220 pt so the longest fits
            Text(tip).font(Theme.sans(11.5)).foregroundColor(Theme.ink).lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 220, alignment: .trailing)
                .layoutPriority(1)
            HStack(spacing: 10) {
                // the guide key: a small key of its own
                TopIcon(kind: 3, ink: Theme.ink)
                    .frame(width: 26, height: 24)
                    .background(RoundedRectangle(cornerRadius: 4).fill(hover == 3 ? Theme.hover : Theme.key))
                    .background(RoundedRectangle(cornerRadius: 4).fill(Theme.keyShadow).offset(y: 2))
                    .contentShape(Rectangle())
                    .onHover { h in if h { hover = 3 } else if hover == 3 { hover = nil } }
                    .onTapGesture { guide() }
                // the theme group: one strip, the chosen one lit
                HStack(spacing: 0) {
                    ForEach(0..<3, id: \.self) { i in
                        let on = state.theme == modes[i]
                        TopIcon(kind: i, ink: on ? Theme.pane : Theme.muted)
                            .frame(width: 26, height: 24)
                            .background(RoundedRectangle(cornerRadius: 3).fill(on ? Theme.ink : (hover == i ? Theme.hover : Color.clear)).padding(2.5))
                            .contentShape(Rectangle())
                            .onHover { h in if h { hover = i } else if hover == i { hover = nil } }
                            .onTapGesture { state.setTheme(modes[i]) }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 4).fill(Theme.key))
                .background(RoundedRectangle(cornerRadius: 4).fill(Theme.keyShadow).offset(y: 2))
            }
            .guidePart(9)
        }
    }
}

// The small icons on the top-right keys: 0 sun, 1 crescent moon, 2 half-filled circle (System), 3 "?" in a circle.
struct TopIcon: View {
    let kind: Int
    let ink: Color
    var body: some View {
        SketchView { ctx, size in
            let cx = size.width / 2, cy = size.height / 2
            let line = StrokeStyle(lineWidth: 1.6, lineCap: .round)
            switch kind {
            case 0:
                ctx.fill(Path(ellipseIn: CGRect(x: cx - 3.6, y: cy - 3.6, width: 7.2, height: 7.2)), with: .color(ink))
                var rays = Path()
                for k in 0..<8 {
                    let a = Double(k) * Double.pi / 4
                    rays.move(to: CGPoint(x: cx + CGFloat(cos(a)) * 6, y: cy + CGFloat(sin(a)) * 6))
                    rays.addLine(to: CGPoint(x: cx + CGFloat(cos(a)) * 8.2, y: cy + CGFloat(sin(a)) * 8.2))
                }
                ctx.stroke(rays, with: .color(ink), style: line)
            case 1:   // a disc with a smaller disc taken out of its upper right: a crescent
                ctx.fill(Path(ellipseIn: CGRect(x: cx - 6.5, y: cy - 6.5, width: 13, height: 13)), with: .color(ink))
                ctx.erase(Path(ellipseIn: CGRect(x: cx - 2.2, y: cy - 9.2, width: 12, height: 12)))
            case 2:
                ctx.stroke(Path(ellipseIn: CGRect(x: cx - 6.5, y: cy - 6.5, width: 13, height: 13)), with: .color(ink), style: line)
                var half = Path()
                half.move(to: CGPoint(x: cx, y: cy + 6.5))
                for k in 0...24 {   // the left half, from the bottom round to the top
                    let a = (90.0 + 180.0 * Double(k) / 24) * Double.pi / 180
                    half.addLine(to: CGPoint(x: cx + 6.5 * CGFloat(cos(a)), y: cy + 6.5 * CGFloat(sin(a))))
                }
                half.closeSubpath()
                ctx.fill(half, with: .color(ink))
            default:
                ctx.stroke(Path(ellipseIn: CGRect(x: cx - 7.5, y: cy - 7.5, width: 15, height: 15)), with: .color(ink), style: line)
                ctx.draw(Text("?").font(Theme.bold(11)).foregroundColor(ink), at: CGPoint(x: cx, y: cy), anchor: .center)
            }
        }
    }
}

// The display: how much there is to free, then one line for each disk.
struct DisplayView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.colorScheme) var scheme
    var body: some View {
        let lines: [DiskLine] = state.diskLines
        let busy: Bool = state.scanning > 0
        VStack(alignment: .leading, spacing: 0) {
            DisplayTop(many: lines.count > 1)
            if lines.count > 1 {
                DiskTable(lines: lines, busy: busy).padding(.top, 8)
            } else if let l = lines.first {
                DiskSingle(line: l, busy: busy).padding(.top, 6)
                HStack(spacing: 22) {
                    DisplayLegend()
                    Spacer()
                    FreedSoFar()
                }
                .padding(.top, 12)
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 18)
        .background(RoundedRectangle(cornerRadius: 7).fill(Theme.screen))
        // in dark, a 1 pt bezel keeps the display apart from the chassis
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(scheme == .dark ? Color(hex: 0x4A4640) : Color.clear, lineWidth: 1))
    }
}

struct DisplayTop: View {
    @EnvironmentObject var state: AppState
    let many: Bool
    var body: some View {
        let p = Engine.parts(state.selectedBytes)
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(many ? "Space to free up, all disks" : "Space to free up")
                    .font(Theme.semi(13)).foregroundColor(Color(hex: 0xB4B1AA))
                HStack(alignment: .center, spacing: 16) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(p.0).font(Theme.display(76)).padding(.leading, -7)   // the glyph side bearing: the digit lines up with the label and bar
                        Text(p.1).font(Theme.display(28))
                    }.foregroundColor(Theme.orange)
                    // two lines beside the number, on the same edge while scanning and after, so nothing moves
                    if state.scanning > 0 { ScanNote() } else if state.selectedBytes > 0 { FoundNote() }
                }
            }
            Spacer(minLength: 16)
            if many {
                VStack(alignment: .trailing, spacing: 30) {
                    FreedSoFar()
                    HStack(spacing: 22) { DisplayLegend() }
                }
            }
        }
    }
}

// What's happening, then a text-sized ring with how far it has got.
struct ScanNote: View {
    @EnvironmentObject var state: AppState
    var body: some View {
        let done: Int = state.cats.filter { $0.scanned }.count
        let all: Int = state.cats.count
        // macOS holds the scan while it asks for access to Desktop, Documents or Downloads: say so
        Ticker(every: 1) { now in
            let stalled = now.timeIntervalSince(state.lastScanTick) > 4
            VStack(alignment: .leading, spacing: 4) {
                Text(stalled ? "waiting for macOS" : "measuring every item").font(Theme.semi(13)).foregroundColor(Theme.screenInk)
                HStack(spacing: 5) {
                    SpinRing(width: 2).frame(width: 12, height: 12)
                    if stalled {
                        Text("If it asks to access your folders, click Allow.").font(Theme.semi(13)).foregroundColor(Theme.screenMuted)
                    } else if all > 0 {
                        Text("\(done) of \(all) items").font(Theme.semi(13)).foregroundColor(Theme.screenMuted)
                    }
                }
            }
        }
    }
}

// What kind of space it is, and what else is there if you look. An item to check first is a link to its row.
struct FoundNote: View {
    @EnvironmentObject var state: AppState
    var body: some View {
        let risks: [Cat] = state.risks
        VStack(alignment: .leading, spacing: 4) {
            if let first = risks.first {
                Button { state.reveal(first) } label: { Text(AppState.riskText(risks)).underline().lineLimit(1) }
                    .buttonStyle(.plain).font(Theme.semi(13)).foregroundColor(Theme.screenInk)
            } else {
                Text(state.freedAll.0 == 0 ? "all safe to clean  ·  press Clean to start" : "all safe to clean")
                    .font(Theme.semi(13)).foregroundColor(Theme.screenInk)
            }
            if state.notTicked > 0 {
                HStack(spacing: 0) {
                    Button { if let l = state.mostUnticked { state.openID = nil; state.tier = l } } label: {
                        Text("+ \(Engine.fmt(state.notTicked)) more you can check yourself").underline().lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    if state.heldBack > 0 { Text("  ·  \(Engine.fmt(state.heldBack)) held back").lineLimit(1) }
                }
                .font(Theme.semi(13)).foregroundColor(Theme.screenMuted)
            } else if state.heldBack > 0 {
                Text("\(Engine.fmt(state.heldBack)) held back in Deep clean").font(Theme.semi(13)).foregroundColor(Theme.screenMuted)
            }
        }
    }
}

struct FreedSoFar: View {
    @EnvironmentObject var state: AppState
    var body: some View {
        Text(state.freedAll.0 > 0 ? "You've freed \(Engine.fmt(state.freedAll.0)) so far" : " ")
            .font(Theme.semi(13)).foregroundColor(Theme.screenMuted).lineLimit(1)
    }
}

struct DisplayLegend: View {
    var body: some View {
        Group {
            HStack(spacing: 7) {
                Rectangle().fill(Theme.orange).frame(width: 13, height: 13)
                Text("Ticked").font(Theme.semi(13)).foregroundColor(Theme.screenInk)
            }
            HStack(spacing: 7) {
                Hatch().frame(width: 13, height: 13)
                Text("Not ticked").font(Theme.semi(13)).foregroundColor(Theme.screenInk)
            }
        }
        .fixedSize()
    }
}

struct DiskSingle: View {
    let line: DiskLine
    let busy: Bool
    var body: some View {
        let known: Bool = !line.name.isEmpty && line.name != "this Mac"
        let name: String = (known ? "Disk " + line.name : "This Mac") + ", " + Engine.fmt(line.total)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(name).font(Theme.semi(13)).foregroundColor(Color(hex: 0xB4B1AA)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Text(line.says(scanning: busy)).font(Theme.semi(14)).foregroundColor(Theme.screenInk).lineLimit(1).fixedSize()
            }
            DiskBar(line: line).frame(height: 16)
        }
    }
}

// Several disks: name, size, bar and words in columns.
struct DiskTable: View {
    let lines: [DiskLine]
    let busy: Bool
    static let font = "SchibstedGrotesk-SemiBold"
    static func name(_ l: DiskLine) -> String { l.more > 0 ? "\(l.more) more disk" + (l.more == 1 ? "" : "s") : l.name }
    static func size(_ l: DiskLine) -> String { l.total > 0 ? Engine.fmt(l.total) : "" }
    static func widest(_ all: [String], most: CGFloat) -> CGFloat {
        let w: CGFloat = all.map { TextSize.width($0, font, 13) }.max() ?? 0
        return min(most, w + 2)
    }
    var body: some View {
        let nameW: CGFloat = DiskTable.widest(lines.map { DiskTable.name($0) }, most: 170)
        let sizeW: CGFloat = DiskTable.widest(lines.map { DiskTable.size($0) }, most: 90)
        let saysW: CGFloat = DiskTable.widest(lines.map { $0.says(scanning: busy) }, most: 360)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines) { l in
                DiskRow(line: l, says: l.says(scanning: busy), nameW: nameW, sizeW: sizeW, saysW: saysW)
            }
        }
    }
}

struct DiskRow: View {
    let line: DiskLine
    let says: String
    let nameW: CGFloat
    let sizeW: CGFloat
    let saysW: CGFloat
    var body: some View {
        let found: Bool = line.ticked + line.unticked > 0
        HStack(spacing: 14) {
            Text(DiskTable.name(line)).foregroundColor(Theme.screenInk).truncationMode(.middle).frame(width: nameW, alignment: .leading)
            Text(DiskTable.size(line)).foregroundColor(Theme.screenMuted).frame(width: sizeW, alignment: .leading)
            if line.total > 0 { DiskBar(line: line).frame(height: 13) } else { Spacer(minLength: 0) }
            Text(says).foregroundColor(found ? Theme.screenInk : Theme.screenMuted).frame(width: saysW, alignment: .trailing)
        }
        .font(Theme.semi(13)).lineLimit(1)
        .frame(height: 23)
    }
}

// A disk as one bar: used | ticked (orange) | not ticked (hatched) | free, with a thin dark gap around the coloured parts.
struct DiskBar: View {
    let line: DiskLine
    var body: some View {
        GeometryReader { g in
            let p = line.parts(g.size.width)
            HStack(spacing: 0) {
                Rectangle().fill(Theme.used).frame(width: p.used)
                if p.ticked > 0 {
                    Rectangle().fill(Theme.screen).frame(width: 2)
                    Rectangle().fill(Theme.orange).frame(width: p.ticked)
                }
                if p.unticked > 0 {
                    Rectangle().fill(Theme.screen).frame(width: 2)
                    Hatch().frame(width: p.unticked)
                }
                Rectangle().fill(Theme.track)
            }
        }
    }
}

// The three sections as one rail: three equal columns over a thin line. Each names its section, has a small box for
// ticking the whole section, says how much of it is ticked, and shows its size with what's in it beside the number.
// An orange marker on the rail sits under the open section and slides over when you pick another.
struct TierBar: View {
    @EnvironmentObject var state: AppState
    @State private var hover: Level? = nil
    var body: some View {
        GeometryReader { g in
            let w = (g.size.width - 2 * TierBar.gap) / 3
            ZStack(alignment: .bottomLeading) {
                Rectangle().fill(Theme.line).frame(height: 2).padding(.bottom, 1)
                HStack(spacing: TierBar.gap) {
                    ForEach(Level.allCases, id: \.self) { lvl in
                        TierColumn(lvl: lvl, hover: $hover).frame(width: w, height: g.size.height)
                    }
                }
                Rectangle().fill(Theme.orange).frame(width: w, height: 5)
                    .offset(x: (w + TierBar.gap) * CGFloat(state.tier.rawValue))
                    .animation(.easeOut(duration: 0.32), value: state.tier)
            }
        }
        .frame(height: 82)
    }
    static let gap: CGFloat = 6   // between the tabs
}

// The open section is a filled tab standing on the rail: rounded at the top only.
struct TabShape: Shape {
    var r: CGFloat = 6
    func path(in b: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: b.minX, y: b.maxY))
        p.addLine(to: CGPoint(x: b.minX, y: b.minY + r))
        p.addArc(center: CGPoint(x: b.minX + r, y: b.minY + r), radius: r, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.addLine(to: CGPoint(x: b.maxX - r, y: b.minY))
        p.addArc(center: CGPoint(x: b.maxX - r, y: b.minY + r), radius: r, startAngle: .degrees(270), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: b.maxX, y: b.maxY))
        p.closeSubpath()
        return p
    }
}

struct TierColumn: View {
    @EnvironmentObject var state: AppState
    let lvl: Level
    @Binding var hover: Level?
    @State private var boxHover = false
    var body: some View {
        let items = state.cats.filter { $0.level == lvl }
        let total = items.reduce(Int64(0)) { $0 + ($1.plus ? $1.cleanBytes : $1.bytes) }
        let ticked = items.filter { $0.included }.reduce(Int64(0)) { $0 + $1.cleanBytes }
        let nTicked = items.filter { $0.included && ($0.bytes > 0 || $0.files > 0) }.count
        let nItems = items.filter { $0.bytes > 0 || $0.files > 0 }.count
        let on = state.tier == lvl
        let hot = hover == lvl && !on
        let headInk: Color = on || hot ? Theme.ink : Theme.muted
        let headFont: Font = on ? Theme.semi(13) : Theme.sans(13)
        // the space, not a count: "none ticked", "all 17 MB ticked", "14 of 17 MB ticked"; under 1 MB ticked
        // (never "0 MB of 2 GB ticked") it counts items instead: "2 of 9 items ticked"
        let held: Int64 = items.reduce(Int64(0)) { $0 + $1.heldBack }
        let sub: String = nItems == 0 ? (held > 0 ? Engine.fmt(held) + " held back" : "nothing to clean") : nTicked == 0 ? "none ticked"
            : ticked < 1_048_576 ? "\(nTicked) of \(nItems) items ticked"
            : nTicked == nItems && ticked >= total ? "all \(Engine.fmt(total)) ticked" : TierColumn.of(ticked, total) + " ticked"
        let boxState: Int = nTicked == 0 ? 0 : nTicked == nItems ? 2 : 1
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .center, spacing: 0) {
                ZStack(alignment: .leading) {   // sized by the semibold name, so the box never shifts when the open section changes
                    Text(Theme.tierName(lvl)).font(Theme.semi(13)).lineLimit(1).fixedSize().hidden()
                    Text(Theme.tierName(lvl)).font(headFont).foregroundColor(headInk).lineLimit(1).fixedSize()
                }
                if nItems > 0 {
                    // the box and its words are one target (reaching 5 pt round them): ticks the whole section, or
                    // unticks it when all of it is ticked; the open section stays as it is
                    HStack(alignment: .center, spacing: 6) {
                        SectionBox(state: boxState, ink: on || hot ? Theme.ink : Theme.soft)
                        Text(sub).underline(boxHover).font(headFont).foregroundColor(headInk).lineLimit(1).minimumScaleFactor(0.8)   // Text.underline: macOS 11 (the View one is 13+)
                    }
                    .padding(5).contentShape(Rectangle())
                    .onHover { boxHover = $0 }
                    .onTapGesture { state.tickSection(lvl) }
                    .padding(-5)
                    .padding(.leading, 10)
                } else {
                    Text(sub).font(headFont).foregroundColor(headInk).lineLimit(1).padding(.leading, 10)
                }
            }
            HStack(alignment: .center, spacing: 8) {
                // the open section's size is ink: orange means "ticked" in the display
                Text(Engine.fmt(total)).font(Theme.display(34)).foregroundColor(on || hot ? Theme.ink : Theme.muted).padding(.leading, -3)
                    .lineLimit(1).fixedSize().layoutPriority(1)
                Text(Theme.keepLastTwo(Theme.tierDesc(lvl))).font(Theme.sans(12)).foregroundColor(on ? Theme.muted : Theme.soft)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.leading, 12).padding(.trailing, 14).padding(.top, 6).padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(TabShape().fill(on ? Theme.selected : hot ? Theme.hover : Color.clear).padding(.bottom, 3))
        .contentShape(Rectangle())
        .onHover { h in if h { hover = lvl } else if hover == lvl { hover = nil } }
        .onTapGesture {
            state.tier = lvl
            if let o = state.open, o.level != lvl { state.openID = nil }
        }
    }

    // "14 of 17 MB" when both share a unit, else "900 MB of 2.1 GB"
    static func of(_ a: Int64, _ b: Int64) -> String {
        let x = Engine.parts(a), y = Engine.parts(b)
        return (x.1 == y.1 ? x.0 : Engine.fmt(a)) + " of " + Engine.fmt(b)
    }
}

// A section's small box: an outline when none of it is ticked, orange with a dash when some, with a tick when all.
struct SectionBox: View {
    let state: Int   // 0 none, 1 some, 2 all
    let ink: Color
    var body: some View {
        ZStack {
            if state == 0 {
                RoundedRectangle(cornerRadius: 2).strokeBorder(ink, lineWidth: 1.4)
            } else {
                RoundedRectangle(cornerRadius: 2).fill(Theme.orange)
                if state == 2 {
                    Path { p in p.move(to: CGPoint(x: 3, y: 7.2)); p.addLine(to: CGPoint(x: 6, y: 10.2)); p.addLine(to: CGPoint(x: 11.2, y: 3.8)) }
                        .stroke(Theme.onOrange, style: StrokeStyle(lineWidth: 1.7, lineCap: .square))
                } else {
                    Rectangle().fill(Theme.onOrange).frame(width: 7, height: 2)
                }
            }
        }
        .frame(width: 14, height: 14)
    }
}

// The list's heading: the section, Tick all and Untick all, what's in it, and the one thing to do.
struct ListTop: View {
    let tier: Level
    let setAll: (Bool) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(Theme.tierName(tier).uppercased()).font(Theme.bold(13)).foregroundColor(Theme.ink)
                Spacer()
                Button("Tick all") { setAll(true) }.buttonStyle(.plain).font(Theme.semi(12))
                Button("Untick all") { setAll(false) }.buttonStyle(.plain).font(Theme.semi(12)).padding(.leading, 14)
            }
            .padding(.horizontal, 18).padding(.top, 12)
            // what this section is, in one plain line
            Text(Theme.keepLastTwo(Theme.tierExplain(tier))).font(Theme.sans(12)).foregroundColor(Theme.muted)
                .frame(maxWidth: 820, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 18).padding(.top, 8)
            // the call to action: its own line, an orange bar and orange-deep words
            HStack(alignment: .center, spacing: 7) {
                Rectangle().fill(Theme.orange).frame(width: 3, height: 17)
                Text(Theme.tierCta(tier)).font(Theme.semi(13)).foregroundColor(Theme.orangeDeep).lineLimit(1)
            }
            .padding(.horizontal, 18).padding(.vertical, 8)
            Rectangle().fill(Theme.line).frame(height: 1).padding(.horizontal, 18)
        }
    }
}

struct CategoryList: View {
    @EnvironmentObject var state: AppState
    var body: some View {
        let idx = state.cats.indices.filter { state.cats[$0].level == state.tier }
        let full = idx.filter { !isEmpty(state.cats[$0]) }.sorted { state.cats[$0].bytes + state.cats[$0].heldBack > state.cats[$1].bytes + state.cats[$1].heldBack }
        let empty = idx.filter { isEmpty(state.cats[$0]) }
        ScrollViewReader { scroller in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ListTop(tier: state.tier) { on in setAll(on, idx) }
                .guidePart(12)
                ForEach(full, id: \.self) { i in Row(index: i, compact: false) }
                if !empty.isEmpty {
                    Text("Nothing to clean right now (\(empty.count))").font(Theme.sans(12)).foregroundColor(Theme.soft)
                        .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 6)
                    ForEach(empty, id: \.self) { i in Row(index: i, compact: true) }
                }
            }
            .padding(.bottom, 12)
        }
        // the opened row in view, also when a link at the top opened it
        .onChange(of: state.openID) { id in
            guard let i = state.cats.firstIndex(where: { $0.id == id }) else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { withAnimation(.easeOut(duration: 0.2)) { scroller.scrollTo(i) } }
        }
        }
        .background(Theme.chassis)
        .guidePart(11)
    }

    func isEmpty(_ c: Cat) -> Bool { c.refused == nil && c.scanned && c.bytes == 0 && c.files == 0 && !c.denied && c.picks.isEmpty && c.heldBack == 0 }
    func setAll(_ on: Bool, _ idx: [Int]) {
        let full: [Int] = idx.filter { !isEmpty(state.cats[$0]) }
        for i in (on ? state.forAll(full) : full) {
            state.cats[i].checked = on
            state.cats[i].picks = []; state.cats[i].pickBytes = -1; state.cats[i].pickFiles = 0
            state.save(state.cats[i])
        }
    }
}

struct Row: View {
    @EnvironmentObject var state: AppState
    let index: Int
    let compact: Bool
    @State private var hovering = false
    var body: some View {
        let c = state.cats[index]
        let empty = c.refused != nil || (c.scanned && c.bytes == 0 && c.files == 0 && !c.denied && c.picks.isEmpty && c.heldBack == 0)
        let isOpen = state.openID == c.id
        let small = compact && !isOpen
        let height: CGFloat? = isOpen ? nil : small ? 40 : 56
        HStack(alignment: isOpen ? .top : .center, spacing: 14) {
            // some files in it picked by hand: a dash, as on the tabs
            Check(on: c.checked, empty: empty, partial: c.partial)
                .contentShape(Rectangle())
                .onTapGesture {
                    if empty { return }
                    if c.onlyHeld && !c.included { state.openID = c.id } else { state.toggle(c.id) }   // all of it is held back: its panel has the choices
                }
                .padding(.top, isOpen ? 10 : 0)
            if isOpen { RowOpen(c: c) } else { RowClosed(c: c, small: small, empty: empty) }
            Chevron(color: isOpen || hovering ? Theme.ink : Theme.soft)
                .padding(.top, isOpen ? 12 : 0)
        }
        .padding(.vertical, isOpen ? 9 : 0)
        .padding(.horizontal, 18).frame(height: height)
        .background(isOpen ? Theme.selected : (hovering ? Theme.hover : Color.clear))
        .overlay(Rectangle().fill(isOpen ? Theme.ink : Color.clear).frame(width: 3), alignment: .leading)   // its panel is the one showing
        .overlay(Rectangle().fill(Theme.line).frame(height: 1).padding(.horizontal, 18), alignment: .bottom)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { state.openID = isOpen ? nil : c.id }
    }

    static func size(_ c: Cat) -> String {
        if !c.scanned { return "…" }
        if c.denied { return "unknown" }
        if c.partial { return c.pickBytes < 0 ? "…" : Engine.fmt(c.pickBytes) }
        if c.onlyHeld && c.picks.isEmpty { return Engine.fmt(c.held) }
        // nothing to clean, but something stays: say so
        if c.bytes == 0 && c.files == 0 && c.picks.isEmpty && c.stay >= 1_048_576 { return c.yours == 0 ? c.stayLine : Engine.fmt(c.stay) + " may be yours" }
        return Engine.fmt(c.checked ? c.cleanBytes : c.bytes)
    }
    static func files(_ c: Cat) -> String {
        if !c.scanned || c.denied { return "" }
        let n: Int64 = c.files + (c.picksGo ? c.pickFiles : 0)
        if c.onlyHeld && c.picks.isEmpty { return "held back" }
        if c.heldBack > 0 && !c.partial { return "+ " + Engine.fmt(c.held) + " held back" }
        return c.partial ? "ticked" : "\(n) file" + (n == 1 ? "" : "s")
    }
    static func about(_ c: Cat) -> String {
        var age = ""
        if c.ageChoice { age = c.ageMinutes > 0 ? "  ·  older than " + Engine.fmtAge(c.ageMinutes) : "  ·  everything" }
        else if c.kind == .contents || c.kind == .subfolders { age = c.stayLine.isEmpty ? "  ·  all of it" : "" }
        var stays = ""
        if c.plus { stays = "  ·  with " + (c.pickBytes < 0 ? "…" : Engine.fmt(c.pickBytes)) + " of yours" }
        if !c.stayLine.isEmpty { stays += "  ·  " + c.stayLine }
        if c.heldBack > 0 && c.kind != .frames {
            return c.onlyHeld ? c.heldLine : c.short + stays + "  ·  older than " + Engine.fmtAge(c.ageMinutes) + ", open to tick newer ones"
        }
        if c.heldBack > 0 && c.onlyHeld { return c.heldLine }
        return c.short + stays + age
    }
}

struct RowClosed: View {
    let c: Cat
    let small: Bool
    let empty: Bool
    var body: some View {
        HStack(alignment: .center, spacing: 14) {
        VStack(alignment: .leading, spacing: 3) {
            Text(c.name).font(Theme.semi(14)).foregroundColor(small ? Theme.soft : Theme.ink).lineLimit(1)
            if !small && c.partial {
                // the chip keeps its full width; the short text gives way
                HStack(spacing: 8) {
                    Text(c.byChat ? Chats.pickShort(c) : c.short).font(Theme.sans(11.5)).foregroundColor(Theme.soft).lineLimit(1)
                    PickChip(c: c).layoutPriority(1)
                }
            } else if !small {
                Text(Row.about(c)).font(Theme.sans(11.5)).foregroundColor(Theme.soft).lineLimit(1)
            }
        }
        Spacer(minLength: 12)
        VStack(alignment: .trailing, spacing: 3) {
            Text(Row.size(c)).font(Theme.semi(14)).foregroundColor(empty ? Theme.soft : Theme.ink)
            if !small { Text(Row.files(c)).font(Theme.sans(11)).foregroundColor(Theme.soft) }
        }
        }
    }
}

// The open row says what the item is and whether you'd miss it; its panel holds only the files.
struct RowOpen: View {
    @EnvironmentObject var state: AppState
    let c: Cat
    var body: some View {
        let others: Int64 = c.elsewhere.isEmpty ? 0 : state.cats.filter { $0.id == "aitemp" }.reduce(Int64(0)) { $0 + $1.bytes + $1.heldBack }
        let plain: String = c.plainLine + (others >= 1_048_576 ? " Another " + Engine.fmt(others) + " here is AI tools' working files: open Deep clean to choose." : "")
        let keep: String = c.keepLine
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(c.name).font(Theme.bold(14)).foregroundColor(Theme.ink).lineLimit(1)
                Spacer(minLength: 0)
                Text(Row.size(c)).font(Theme.semi(14)).foregroundColor(Theme.ink)
            }
            HStack(alignment: .bottom, spacing: 24) {
                VStack(alignment: .leading, spacing: 3) {
                    if !plain.isEmpty { Text(plain).font(Theme.sans(12)).foregroundColor(Theme.muted).fixedSize(horizontal: false, vertical: true) }
                    if !keep.isEmpty { Text(keep).font(Theme.semi(12.5)).foregroundColor(Theme.ink).fixedSize(horizontal: false, vertical: true) }
                    if !c.heldLine.isEmpty { Text(c.heldLine + ".").font(Theme.sans(12)).foregroundColor(Theme.orangeDeep).fixedSize(horizontal: false, vertical: true) }
                    if c.partial { PickChip(c: c) }
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(Row.files(c)).font(Theme.sans(11)).foregroundColor(Theme.soft)
                    LinkKey(text: state.notesOpen ? "Hide notes" : "More about this") { state.notesOpen.toggle() }
                }
                .fixedSize()
            }
        }
    }
}

// what's picked by hand: "25 of 312 files  ·  1.2 GB of 4.8 GB"
struct PickChip: View {
    let c: Cat
    var body: some View {
        Text(PickChip.says(c)).font(Theme.semi(11)).foregroundColor(Theme.screenInk).lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 3).fill(Theme.screen))
            .fixedSize()
    }
    static func says(_ c: Cat) -> String {
        if c.pickBytes < 0 { return "measuring your picks…" }
        if c.kind == .frames || c.picks.contains(where: { Chats.isNew($0) }) || c.pickBytes > c.bytes {   // not a part of what the item itself would take
            return "\(c.pickFiles) file" + (c.pickFiles == 1 ? "" : "s") + "  ·  " + Engine.fmt(c.pickBytes)
        }
        let files: String = c.pickFiles <= c.files ? "\(c.pickFiles) of \(c.files) files" : "\(c.pickFiles) file" + (c.pickFiles == 1 ? "" : "s")
        let size: String = c.pickBytes <= c.bytes ? Engine.fmt(c.pickBytes) + " of " + Engine.fmt(c.bytes) : Engine.fmt(c.pickBytes)
        return files + "  ·  " + size
    }
}

// a small underlined word to click
struct LinkKey: View {
    let text: String
    var size: CGFloat = 12
    let action: () -> Void
    var body: some View {
        Button(action: action) { Text(text).underline() }
            .buttonStyle(.plain).font(Theme.semi(size)).foregroundColor(Theme.ink)
    }
}

// The open item's files. What it is stands in its row, on the left.
struct DetailPanel: View {
    @EnvironmentObject var state: AppState
    let cat: Cat
    let most: CGFloat          // as wide as it can be drawn
    @State private var ageValue = 14
    @State private var unit = 2   // 0 minutes, 1 hours, 2 days

    var body: some View {
        let c: Cat = state.cats.first { $0.id == cat.id } ?? cat
        // every item that cleans folders shows what's in them (a single file you added has nothing inside)
        let roots: [String] = c.kind == .trash || c.kind == .frames ? [] : Engine.liveRoots(c)
        let canAge: Bool = c.ageChoice && c.refused == nil && (!c.partial || c.byChat)
        VStack(alignment: .leading, spacing: 0) {
            PanelHead(c: c, canAge: canAge && !roots.isEmpty, most: most)
            ScrollViewReader { scroller in
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Color.clear.frame(height: 1).id("top")
                        if let why = c.refused {
                            Text("Space Hunter won't clean this: \(why). Use \u{201C}Remove from cleanup list\u{201D} below.")
                                .font(Theme.sans(13)).foregroundColor(Theme.ink).fixedSize(horizontal: false, vertical: true).padding(.bottom, 6)
                        }
                        if state.notesOpen { PanelNotes(c: c) }
                        else if roots.isEmpty && c.kind != .trash && c.kind != .frames { PanelSummary(c: c) }
                        if canAge && (state.ageOpen || roots.isEmpty) {
                            AgeControls(c: c, older: c.ageMinutes > 0, ageValue: $ageValue, unit: $unit)
                        }
                        files(c, roots)
                        if c.isCustom {
                            Button("Remove from cleanup list") { remove(c) }.buttonStyle(KeyStyle()).padding(.top, 8)
                        }
                    }
                    .padding(.horizontal, 26).padding(.bottom, 20)
                }
                .onChange(of: state.notesOpen) { on in if on { scroller.scrollTo("top", anchor: .top) } }
            }
            .id(cat.id)   // a different item starts at the top; re-measuring the same one keeps the scroll where it is
        }
        .background(Theme.pane)
        .overlay(Rectangle().fill(Theme.line).frame(width: 1), alignment: .leading)
        .overlay(PanelEdge(most: most), alignment: .leading)
        .onAppear { load(c) }
        .onChange(of: cat.id) { _ in load(state.cats.first { $0.id == cat.id } ?? cat) }
    }

    @ViewBuilder
    func files(_ c: Cat, _ roots: [String]) -> some View {
        if c.kind == .trash {
            BinList(dir: c.roots.first?.path ?? "")
        } else if c.kind == .frames {
            FrameList(cat: c)
        } else if c.byChat && !roots.isEmpty {
            PileList(cat: c)
        } else if !roots.isEmpty {
            InsideList(cat: c, roots: roots)
        }
    }

    func remove(_ c: Cat) {
        for r in c.roots { Custom.remove(r.path) }
        state.openID = nil; state.reload()
        state.status = "Removed from the cleanup list: \(c.name)"
    }

    func load(_ c: Cat) {
        let m = c.ageMinutes > 0 ? c.ageMinutes : c.lastAge
        if m % Engine.day == 0 { unit = 2; ageValue = m / Engine.day }
        else if m % Engine.hour == 0 { unit = 1; ageValue = m / Engine.hour }
        else { unit = 0; ageValue = m }
    }
}

// What the last clean put in the Trash and is still there.
struct LastBin {
    let when: Date
    let bytes: Int64
    let names: [String]   // the biggest first
    var named: String {
        let n: Int = names.count
        return names.prefix(3).joined(separator: ", ") + (n > 3 ? " and \(n - 3) more" : "")
    }
}

// How wide the item's panel is: you drag its edge, and it stays that way.
enum PanelSize {
    static let least: CGFloat = 440
    static let list: CGFloat = 580              // the list never gets narrower than this
    private(set) static var shown: CGFloat = 440
    static var saved: CGFloat {
        let w: Double = TestHome.dir == nil ? UserDefaults.standard.double(forKey: "v4.panel") : 0
        return w >= 440 ? CGFloat(w) : least
    }
    static func most(_ window: CGFloat) -> CGFloat { max(least, window - list) }
    static func fit(_ w: CGFloat, _ window: CGFloat) -> CGFloat {
        shown = min(most(window), max(least, w))
        return shown
    }
    static func save(_ w: CGFloat) { if TestHome.dir == nil { UserDefaults.standard.set(Double(w), forKey: "v4.panel") } }
    static func flip(_ s: AppState, _ most: CGFloat) {
        withAnimation(.easeOut(duration: 0.2)) { s.panelWidth = s.panelWidth >= most ? least : most }
        save(s.panelWidth)
    }
}

// the panel's left edge: two short strokes to drag; a double-click makes it as wide as it goes, and back
struct PanelEdge: View {
    @EnvironmentObject var state: AppState
    let most: CGFloat
    @State private var from: CGFloat? = nil
    @State private var hot = false
    var body: some View {
        if most > PanelSize.least + 40 {
            HStack(spacing: 2) {
                Rectangle().frame(width: 1, height: 22)
                Rectangle().frame(width: 1, height: 22)
            }
            .foregroundColor(hot ? Theme.ink : Theme.soft)
            .frame(width: 14).frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { h in
                if h == hot { return }
                hot = h
                if h { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { v in
                    let w: CGFloat = from ?? PanelSize.shown
                    from = w
                    state.panelWidth = min(most, max(PanelSize.least, w - v.translation.width))
                }
                .onEnded { _ in from = nil; PanelSize.save(state.panelWidth) })
            .simultaneousGesture(TapGesture(count: 2).onEnded { PanelSize.flip(state, most) })
        }
    }
}

struct PanelArrow: View {
    let wide: Bool
    var body: some View {
        Path { p in
            let tip: CGFloat = wide ? 11 : 1, back: CGFloat = wide ? 7 : 5
            p.move(to: CGPoint(x: 1, y: 6)); p.addLine(to: CGPoint(x: 11, y: 6))
            p.move(to: CGPoint(x: back, y: 2)); p.addLine(to: CGPoint(x: tip, y: 6)); p.addLine(to: CGPoint(x: back, y: 10))
        }
        .stroke(Theme.ink, lineWidth: 1.5)
        .frame(width: 12, height: 12)
    }
}

// one line: whose files these are, how old they must be, Close
struct PanelHead: View {
    @EnvironmentObject var state: AppState
    let c: Cat
    let canAge: Bool
    let most: CGFloat
    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Text(c.shortName).font(Theme.bold(15)).foregroundColor(Theme.ink).lineLimit(1).layoutPriority(1)
            Spacer(minLength: 0)
            if canAge { LinkKey(text: PanelHead.age(c, open: state.ageOpen)) { state.ageOpen.toggle() }.fixedSize() }
            if most > PanelSize.least + 40 {
                Button { PanelSize.flip(state, most) } label: { PanelArrow(wide: state.panelWidth >= most) }.buttonStyle(KeyStyle()).fixedSize()
                    .help(state.panelWidth >= most ? "Make this narrower" : "Make this wider")
            }
            Button("Close") { state.openID = nil }.buttonStyle(KeyStyle()).fixedSize()
        }
        .padding(.horizontal, 26).padding(.top, 14).padding(.bottom, 10)
    }
    // the item's name is never cut for the sake of one word
    static func age(_ c: Cat, open: Bool) -> String {
        if open { return "Done" }
        if c.ageMinutes <= 0 { return "Any age  \u{25BE}" }
        let rest: String = "lder than " + Engine.fmtAge(c.ageMinutes) + "  \u{25BE}"
        let used: CGFloat = TextSize.width(c.shortName, "SchibstedGrotesk-Bold", 15) + TextSize.width("Only o" + rest, "SchibstedGrotesk-SemiBold", 12)
        return (used > PanelSize.shown - 52 - 28 - 76 - 56 ? "O" : "Only o") + rest
    }
}

struct PanelNotes: View {
    let c: Cat
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if c.isCustom, let root = c.roots.first { FolderAbout(root: root.path) } else { section("What is it?", c.what) }
            section("What gets cleaned", c.deletes)
            section("Is it safe?", c.safeText)
            section("What happens after", c.after)
        }
    }
    func section(_ h: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(h).font(Theme.semi(12)).foregroundColor(Theme.muted).padding(.top, 4)
            Text(body).font(Theme.sans(13)).foregroundColor(Theme.ink).fixedSize(horizontal: false, vertical: true)
        }.padding(.bottom, 8)
    }
}

// nothing to list: the short notes take the room
struct PanelSummary: View {
    let c: Cat
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            line("What it is", Cat.firstOf(c.what))
            line("What goes", goes)
            line("After", Cat.firstOf(c.after))
        }
        .padding(.bottom, 10)
    }
    var goes: String {
        if c.ageChoice { return c.ageMinutes > 0 ? "Files untouched for \(Engine.fmtAge(c.ageMinutes)) or more." : "Everything in it, whatever its age." }
        return Cat.firstOf(c.deletes)
    }
    func line(_ label: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(label).font(Theme.sans(12)).foregroundColor(Theme.muted).frame(width: 92, alignment: .leading)
            Text(text).font(Theme.sans(13)).foregroundColor(Theme.ink).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

// "Only older than N" vs "Everything" — the chosen one is lit, the other is overridden.
struct AgeControls: View {
    @EnvironmentObject var state: AppState
    let c: Cat
    let older: Bool
    @Binding var ageValue: Int
    @Binding var unit: Int
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("What to clean").font(Theme.semi(12)).foregroundColor(Theme.muted).padding(.top, 4)
            HStack(spacing: 4) {
                Button("Only older than") { if !older { state.setAge(c.id, c.lastAge) } }.buttonStyle(KeyStyle(toggled: older))
                Button("Everything") { if older { state.setAge(c.id, 0) } }.buttonStyle(KeyStyle(toggled: !older))
            }
            HStack(spacing: 4) {
                Button("−") { if ageValue > 1 { ageValue -= 1; commit() } }.buttonStyle(KeyStyle())
                Text("\(ageValue)").font(Theme.semi(17)).foregroundColor(older ? Theme.ink : Theme.disabled).frame(width: 44)
                Button("+") { if ageValue < 999 { ageValue += 1; commit() } }.buttonStyle(KeyStyle())
                Spacer().frame(width: 8)
                Button("min") { unit = 0; commit() }.buttonStyle(KeyStyle(toggled: older && unit == 0))
                Button("hours") { unit = 1; commit() }.buttonStyle(KeyStyle(toggled: older && unit == 1))
                Button("days") { unit = 2; commit() }.buttonStyle(KeyStyle(toggled: older && unit == 2))
            }
            .disabled(!older)
            Text(older ? "Files changed or added in the last \(Engine.fmtAge(c.ageMinutes)) stay." : "Every file, whatever its age.")
                .font(Theme.sans(12)).foregroundColor(Theme.muted).fixedSize(horizontal: false, vertical: true).padding(.bottom, 10)
        }
    }

    func commit() {
        let minutes = max(1, ageValue) * (unit == 2 ? Engine.day : unit == 1 ? Engine.hour : 1)
        state.setAge(c.id, minutes)
    }
}

// MARK: - Confirm and progress

struct ConfirmSheet: View {
    @EnvironmentObject var state: AppState
    @Binding var confirm: Bool
    @State private var toTrash = false
    @State private var chosen = false
    var body: some View {
        // frozen copies: an item with files picked by hand counts only those, named "… (your picks)"
        let sel = state.cleanSelection()
        let total = sel.reduce(Int64(0)) { $0 + $1.bytes }
        // tools' files come back, so they're deleted; anything that could be work starts on the Trash every time
        let onlySafe = sel.allSatisfy { !$0.work }
        let work: Bool = sel.contains { $0.work && $0.kind != .trash }
        let trashing: Bool = chosen ? toTrash : work
        // two amounts when there are two: what's free right away, and what waits in the Trash. Never one total for both.
        let later: Int64 = sel.filter { $0.goesToTrash(trashing, anyWork: work) }.reduce(Int64(0)) { $0 + $1.bytes }
        let now: Int64 = total - later
        let works: Int = sel.filter { ConfirmSheet.part($0) == 1 }.count
        VStack(alignment: .leading, spacing: 8) {
            Text(ConfirmSheet.title(now, later)).font(Theme.bold(24)).foregroundColor(Theme.ink)
            Text(ConfirmSheet.split(now, later)).font(Theme.semi(13.5)).foregroundColor(Theme.muted).padding(.top, -4)
            // what comes back, what doesn't, and what can't be undone
            ForEach([0, 1, 2], id: \.self) { part in
                let items: [Cat] = sel.filter { ConfirmSheet.part($0) == part }.sorted { $0.bytes > $1.bytes }
                if !items.isEmpty {
                    ConfirmHead(text: ConfirmSheet.heading(part, trashing, work))
                    // what won't come back is named in full; when it's tight, the caches share a line, not your work
                    let most: Int = part == 1 ? 12 : part == 0 && works > 7 ? 1 : 4
                    let rest: [Cat] = Array(items.dropFirst(most))
                    ForEach(Array(items.prefix(most))) { c in ConfirmRow(name: c.name, bytes: c.bytes, level: c.level) }
                    if let first = rest.first {
                        ConfirmRow(name: part == 1 ? "+ " + rest.map { $0.name }.joined(separator: ", ") : "+ \(rest.count) more", bytes: rest.reduce(Int64(0)) { $0 + $1.bytes }, level: first.level)
                    }
                }
            }
            Text(work ? "What can't be rebuilt" : "How to clean").font(Theme.semi(13)).foregroundColor(Theme.muted).padding(.top, 8)
            HStack(spacing: 4) {
                Button("Permanently delete") { toTrash = false; chosen = true }.buttonStyle(KeyStyle(toggled: !trashing))
                Button("Move to Trash") { toTrash = true; chosen = true }.buttonStyle(KeyStyle(toggled: trashing))
            }
            Text(ConfirmSheet.hint(trashing, work, onlySafe))
                .font(Theme.sans(12)).foregroundColor(Theme.soft).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { confirm = false }.buttonStyle(KeyStyle()).keyboardShortcut(.cancelAction)
                // the key says what will actually happen
                Button(ConfirmSheet.key(trashing, now, later)) {
                    confirm = false
                    let trash = trashing
                    let chosenSel = AppState.freeze(sel)   // exactly what this sheet showed
                    // let the confirm sheet finish closing before the progress sheet opens
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { state.clean(toTrash: trash, sel: chosenSel) }
                }.buttonStyle(KeyStyle(primary: true)).disabled(state.scanning > 0 || sel.isEmpty)
            }
        }
        .padding(26).frame(width: 560).frame(minHeight: 320).background(Theme.chassis)
        .onAppear { toTrash = false; chosen = false }   // the usual choice, every time
    }
    static func hint(_ trashing: Bool, _ work: Bool, _ onlySafe: Bool) -> String {
        if trashing && work { return "What can't be rebuilt goes to the Trash, and one click puts it all back afterwards." }
        if trashing { return "Everything goes to the Trash, and one click puts it all back afterwards." }
        let rest: String = "Everything is deleted permanently and can't be restored."
        return onlySafe ? "These are caches and leftovers that rebuild. " + rest : rest
    }
    static func title(_ now: Int64, _ later: Int64) -> String {
        if later > 0 && now == 0 { return "Move " + Engine.fmt(later) + " to the Trash?" }
        return now > 0 ? "Free " + Engine.fmt(now) + " now?" : "Clean these?"
    }
    static func split(_ now: Int64, _ later: Int64) -> String {
        if later == 0 { return now > 0 ? "All of it is free right away" : "They take up next to nothing" }
        return now == 0 ? "That space is free when you empty the Trash" : "+ " + Engine.fmt(later) + " more when you empty the Trash"
    }
    // the key says what will actually happen
    static func key(_ trashing: Bool, _ now: Int64, _ later: Int64) -> String {
        if !trashing { return now > 0 ? "Permanently delete " + Engine.fmt(now) : "Clean" }
        if now == 0 { return "Move " + Engine.fmt(later) + " to Trash" }
        return later == 0 ? "Clean " + Engine.fmt(now) : "Free " + Engine.fmt(now) + ", trash " + Engine.fmt(later)
    }
    static func part(_ c: Cat) -> Int { !c.work ? 0 : c.kind == .trash ? 2 : 1 }
    static func heading(_ part: Int, _ trashing: Bool, _ work: Bool) -> String {
        switch part {
        case 0: return work ? "Comes back · deleted" : "Comes back"
        case 1: return "Can't be rebuilt · " + (trashing ? "to the Trash" : "deleted for good")
        default: return "Can't be undone · deleted for good"
        }
    }
}

struct ConfirmHead: View {
    let text: String
    var body: some View {
        Text(text.uppercased())
            .font(Theme.bold(11)).foregroundColor(Theme.muted).padding(.top, 6)
    }
}

// Before the last clean's own things are emptied from the Trash: it can't be undone, so the safe answer is the orange one.
struct OnlyTheseSheet: View {
    @EnvironmentObject var state: AppState
    @Binding var shown: Bool
    var body: some View {
        let b: LastBin? = state.lastBin
        let size: String = Engine.fmt(b?.bytes ?? 0)
        VStack(alignment: .leading, spacing: 12) {
            Text("Delete \(size) for good?").font(Theme.bold(22)).foregroundColor(Theme.ink)
            Text("What your last clean put in the Trash: " + (b?.named ?? "nothing") + ".").font(Theme.sans(13)).foregroundColor(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text("It can't be put back after this. Everything else in your Trash stays.").font(Theme.sans(13)).foregroundColor(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer()
                Button("Permanently delete") { shown = false; state.emptyLast() }.buttonStyle(KeyStyle())
                Button("Keep it") { shown = false }.buttonStyle(KeyStyle(primary: true)).keyboardShortcut(.cancelAction)
            }
            .padding(.top, 8)
        }
        .padding(26).frame(width: 480).background(Theme.chassis)
    }
}

// The mark for each section, readable without colour: Safe none, Review a hatched bar, Caution a solid bar.
struct LevelMark: View {
    let level: Level
    var ink = Theme.ink
    var ground = Theme.chassis
    var body: some View {
        switch level {
        case .safe: Color.clear
        case .review: Hatch(ink: ink, ground: ground)
        case .caution: Rectangle().fill(ink)
        }
    }
}

struct ConfirmRow: View {
    let name: String
    let bytes: Int64
    let level: Level
    var body: some View {
        HStack(spacing: 10) {
            LevelMark(level: level).frame(width: 5, height: 18)
            Text(name).font(Theme.semi(14)).lineLimit(1).truncationMode(.tail)
            Spacer()
            Text(Engine.fmt(bytes)).font(Theme.semi(14)).fixedSize()
        }
        .foregroundColor(Theme.ink)
        .padding(.vertical, 3)
        .overlay(Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, 15), alignment: .bottom)
    }
}

// The cleaning bar's shown width, gliding toward the real fraction each frame (not observed: it only changes while drawing).
final class BarGlide {
    var shown: CGFloat = 0
    var last: Date?
    func step(_ target: CGFloat, at now: Date) -> CGFloat {
        let dt = last.map { min(0.5, max(0, now.timeIntervalSince($0))) } ?? 0
        last = now
        if target < shown { shown = target }   // snap down
        else { shown += (target - shown) * CGFloat(1 - exp(-dt / 0.12)) }
        return shown
    }
}

// The finish, in milliseconds from the moment a clean is done (about 2.5 s; the same beats as the Windows version):
// the display grows over the log, the bar gives way to the disk drawn as a ring, the freed wedge lifts out and
// crumbles, the free figure counts up, one "Done" pulse, then the list of what went.
enum FinishBeat {
    static let grow = 420.0, ringAt = 250.0, ringMs = 520.0, liftAt = 820.0, liftMs = 300.0, crumbleAt = 1120.0, crumbleMs = 520.0
    static let closeAt = 1250.0, closeMs = 520.0, doneAt = 1820.0, pulseMs = 650.0, listAt = 2150.0, listMs = 320.0
    static var total: Double { listAt + listMs }
    static func ease(_ t: Double) -> Double { let x = max(0, min(1, t)); return 1 - pow(1 - x, 3) }

    // the freed wedge's dust: made once, the same every time
    struct Speck { let a: Double, r: Double, vx: Double, vy: Double, s: Double, delay: Double }
    static let specks: [Speck] = {
        var seed: UInt64 = 7
        func next() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / 9007199254740992.0
        }
        var out: [Speck] = []
        for _ in 0..<90 {
            let a = next(), r = next() - 0.5, vx = next() * 1.6 + 0.4, vy = -next() * 1.4 - 0.2, s = next() * 3 + 2, d = next() * 180
            out.append(Speck(a: a, r: r, vx: vx, vy: vy, s: s, delay: d))
        }
        return out
    }()

    // an arc as short straight pieces: degrees, 0 = 3 o'clock, -90 = 12 o'clock, positive = clockwise on screen
    static func arc(_ c: CGPoint, _ r: CGFloat, _ startDeg: Double, _ extDeg: Double) -> Path {
        var p = Path()
        let n = max(2, Int(abs(extDeg) / 2) + 1)
        for k in 0...n {
            let a = (startDeg + extDeg * Double(k) / Double(n)) * Double.pi / 180
            let pt = CGPoint(x: c.x + r * CGFloat(cos(a)), y: c.y + r * CGFloat(sin(a)))
            if k == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        return p
    }

    // The bar while cleaning; at the end it fades and the disk appears as a ring (measured before and after).
    static func draw(_ ctx: inout Sketch, size: CGSize, ms: Double, bar: CGFloat, details: Bool, binOnly: Bool,
                     before: Int64, after: Int64, total: Int64, disk: String) {
        let W = size.width, pad: CGFloat = 20
        let fin = ms >= 0
        let by: CGFloat = 126, bh: CGFloat = 12
        if !fin || details || ms < ringAt + 200 {
            let a: Double = fin && !details ? 1 - ease(ms / (ringAt + 200)) : 1
            let bw = W - 2 * pad
            ctx.fill(Path(CGRect(x: pad, y: by, width: bw, height: bh)), with: .color(Theme.track.opacity(a)))
            ctx.fill(Path(CGRect(x: pad, y: by, width: bw * (fin ? 1 : bar), height: bh)), with: .color(Theme.orange.opacity(a)))
            if !fin || details { return }
        }
        guard total > 0, after >= 0 else { return }
        var usedAfter = min(1, max(0, 1 - Double(after) / Double(total)))
        var slice: Double = binOnly ? 0 : max(0, Double(after - before) / Double(total))
        // a small clean still shows a wedge (at least 5 degrees for 1 MB or more); the numbers stay exact
        if slice > 0 && slice * 360 < 5 { slice = after - before >= Int64(1 << 20) ? 5.0 / 360 : 0 }
        if usedAfter + slice > 1 { usedAfter = 1 - slice }
        let R: CGFloat = 104, sw: CGFloat = 26
        // centred while it plays; it moves to the right when the list arrives
        let cxEnd = W - pad - R - sw / 2 - 40, cxMid = W / 2
        let c = CGPoint(x: cxMid + (cxEnd - cxMid) * CGFloat(ease((ms - listAt) / 380)), y: 214)
        let box = CGRect(x: c.x - R, y: c.y - R, width: 2 * R, height: 2 * R)
        let sweep = ease((ms - ringAt) / ringMs)                                     // the ring draws itself round
        let lift = slice > 0 ? ease((ms - liftAt) / liftMs) : 0                       // the freed wedge lifts out...
        let crumble = slice > 0 ? max(0, min(1, (ms - crumbleAt) / crumbleMs)) : 1    // ...turns to dust...
        let close = slice > 0 ? ease((ms - closeAt) / closeMs) : 1                    // ...and free space grows into the gap
        let gap = slice * (1 - close)
        func deg(_ f: Double) -> Double { -90 + 360 * f }
        let butt = StrokeStyle(lineWidth: sw, lineCap: .butt)
        // free space: from the end of the gap round to the top
        let fExt = 360 * (1 - usedAfter - gap)
        if sweep > 0 && fExt > 0.3 {
            ctx.stroke(arc(c, R, deg(usedAfter + gap), fExt), with: .color(Theme.track.opacity(min(1, sweep * 2))), style: butt)
        }
        // used space, sweeping round; the freed wedge sits at its end in orange until it lifts out
        let drawn = (usedAfter + slice) * sweep
        let used = 360 * min(drawn, usedAfter)
        if used > 0.3 { ctx.stroke(arc(c, R, -90, used), with: .color(Theme.used), style: butt) }
        let start = deg(usedAfter)
        if slice > 0 && crumble < 1 && drawn > usedAfter {
            let ext = 360 * min(slice, drawn - usedAfter)
            let mid = (start + ext / 2) * Double.pi / 180, off = 16 * lift
            let wc = CGPoint(x: c.x + CGFloat(cos(mid) * off), y: c.y + CGFloat(sin(mid) * off))
            let wa = 1 - ease(crumble * 1.4)
            if ext > 0.3 && wa > 0 { ctx.stroke(arc(wc, R, start, ext), with: .color(Theme.orange.opacity(wa)), style: butt) }
        }
        if slice > 0 && ms >= crumbleAt {   // the wedge turns to dust and falls away
            for sp in specks {
                let tt = (ms - crumbleAt - sp.delay) / 1000
                if tt <= 0 { continue }
                let pa = max(0, 1 - tt / 0.75)
                if pa <= 0 { continue }
                let an = (start + 360 * slice * sp.a) * Double.pi / 180
                let rr = Double(R) + sp.r * Double(sw)
                let mx = cos(an), my = sin(an)
                let px = Double(c.x) + mx * (rr + 16) + mx * sp.vx * 90 * tt
                let py = Double(c.y) + my * (rr + 16) + sp.vy * 90 * tt + 260 * tt * tt
                ctx.fill(Path(CGRect(x: px, y: py, width: sp.s, height: sp.s)), with: .color(Theme.orange.opacity(pa)))
            }
        }
        if slice > 0 && close > 0 {   // what you gained stays marked: an orange edge on the outer rim of the newly free span
            let ee = 360 * (slice - gap)
            if ee > 0.3 { ctx.stroke(arc(c, R + sw / 2 - 2, deg(usedAfter + gap), ee), with: .color(Theme.orange), style: StrokeStyle(lineWidth: 4, lineCap: .butt)) }
        }
        if ms >= doneAt {   // done: the whole ring flashes orange once and settles
            let pt = (ms - doneAt) / pulseMs
            if pt < 1 {
                ctx.stroke(Path(ellipseIn: box), with: .color(Theme.orange.opacity(150.0 / 255 * (1 - pt) * (1 - pt))), lineWidth: sw + 2)
            }
        }
        if sweep > 0 {   // in the middle: free space, counting up as the ring closes, and what you gained
            let ca = min(1, sweep * 1.5)
            let shown = before + Int64(Double(after - before) * close)
            ctx.draw(Text(Engine.fmt(shown)).font(Theme.display(30)).foregroundColor(Theme.screenInk.opacity(ca)),
                     at: CGPoint(x: c.x, y: c.y - 34), anchor: .top)
            let sub = "free of \(Engine.fmt(total)) on \(disk)"
            var gainY = c.y + 22
            if sub.count <= 28 {
                ctx.draw(Text(sub).font(Theme.sans(12)).foregroundColor(Theme.screenMuted.opacity(ca)), at: CGPoint(x: c.x, y: c.y + 2), anchor: .top)
            } else {   // a long disk name: two lines, so it stays inside the ring
                ctx.draw(Text("free of \(Engine.fmt(total))").font(Theme.sans(12)).foregroundColor(Theme.screenMuted.opacity(ca)), at: CGPoint(x: c.x, y: c.y + 2), anchor: .top)
                ctx.draw(Text("on \(disk)").font(Theme.sans(12)).foregroundColor(Theme.screenMuted.opacity(ca)), at: CGPoint(x: c.x, y: c.y + 17), anchor: .top)
                gainY = c.y + 37
            }
            let gain = after - before
            if gain > 0 && close > 0 {
                ctx.draw(Text("+ " + Engine.fmt(gain)).font(Theme.monoSemi(12.5)).foregroundColor(Theme.orange.opacity(close)),
                         at: CGPoint(x: c.x, y: gainY), anchor: .top)
            }
        }
    }
}

struct DottedRule: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path(); p.move(to: CGPoint(x: r.minX, y: r.midY)); p.addLine(to: CGPoint(x: r.maxX, y: r.midY)); return p
    }
}

struct ProgressSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var finishStart: Date?     // the finish is playing
    @State private var settled = false        // the finish has played (or was skipped)
    @State private var grown = false          // the log has sunk away
    @State private var doneBeat = false       // the Done key is up
    @State private var listShown = false      // "What was cleaned" is up
    @State private var details = false        // the log back under a small display
    @State private var asking = false         // about emptying what this clean put in the Trash
    @State private var gen = 0
    @State private var glide = BarGlide()
    private let baseH: CGFloat = 158

    var finished: Bool { state.cleanDone && !state.cleanStopped }
    var canClose: Bool { state.cleanDone && (state.cleanStopped || doneBeat) }
    var windowTitle: String { !state.cleanDone ? "Cleaning" : state.cleanStopped ? "Stopped" : doneBeat ? "Done" : "Cleaning" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .top) {
                logView
                    .padding(.top, baseH + 10)
                    .offset(y: finished && grown && !details ? 360 : 0)   // sinks away as the display grows
                    .opacity(finished && grown && !details ? 0 : 1)
                // redrawn every frame while cleaning (the bar glides) and during the finish; still once it has settled
                Ticker(paused: state.cleanDone && finishStart == nil) { now in
                    GeometryReader { g in
                        let ms = msNow(now)
                        let grow: CGFloat = !finished || details ? 0 : settled ? 1 : CGFloat(FinishBeat.ease(ms / FinishBeat.grow))
                        display(ms: ms, date: now, width: g.size.width)
                            .frame(width: g.size.width, height: baseH + max(0, g.size.height - baseH) * grow)
                    }
                }
                .allowsHitTesting(false)
            }
            .clipped()

            HStack(spacing: 16) {
                if finished && listShown {
                    Button { details.toggle() } label: { Text(details ? "Back to the summary" : "What was cleaned").underline() }
                        .buttonStyle(.plain).font(Theme.semi(13)).foregroundColor(Theme.ink)
                }
                if state.cleanDone && (state.cleanStopped || listShown) && state.trashed > 0 {
                    if state.binBusy { Text(state.binBack ? "Putting it back\u{2026}" : "Emptying\u{2026}").font(Theme.semi(13)).foregroundColor(Theme.muted) }
                    else if let b = state.lastBin {
                        LinkKey(text: "Put the \(Engine.fmt(b.bytes)) back", size: 13) { state.putBack() }.fixedSize()
                        LinkKey(text: "Empty only that from the Trash", size: 13) { asking = true }.fixedSize()
                    }
                }
                if state.cleanDone && (state.cleanStopped || details) && (state.trashed == 0 || state.lastBin == nil) {
                    Button("Open log file") { NSWorkspace.shared.open(Engine.logURL) }.buttonStyle(KeyStyle())
                }
                Spacer()
                if !state.cleanDone {
                    Button("Minimise") { NSApp.keyWindow?.miniaturize(nil) }.buttonStyle(KeyStyle())
                    Button("Stop") { state.stop() }.buttonStyle(KeyStyle())
                } else if state.cleanStopped {
                    Button("Close") { close() }.buttonStyle(KeyStyle()).keyboardShortcut(.defaultAction)
                } else if !doneBeat {
                    Button("Finishing") { }.buttonStyle(KeyStyle()).disabled(true)
                } else {
                    // Done closes the window; it's the one orange key once a clean has finished
                    Button("Done") { close() }.buttonStyle(KeyStyle(primary: true)).keyboardShortcut(.defaultAction)
                }
            }
            .frame(minHeight: 34)
        }
        .padding(20)
        .frame(minWidth: 680, minHeight: 480)
        .background(Theme.chassis)
        // Esc closes it too, once it's done
        .background(Button("") { if canClose { close() } }.keyboardShortcut(.cancelAction).opacity(0).allowsHitTesting(false))
        .navigationTitle(windowTitle)
        .sheet(isPresented: $asking) { OnlyTheseSheet(shown: $asking).environmentObject(state) }
        .onChange(of: windowTitle) { t in AppWindows.shared.setTitle("cleaning", t) }
        .onAppear {
            // opened again after the clean ended (it was closed while cleaning): straight to the end
            if state.cleanDone { if state.cleanStopped { settled = true } else { settle() } }
            AppWindows.shared.setTitle("cleaning", windowTitle)
        }
        .onChange(of: state.cleanRunning) { r in
            if r { gen += 1; finishStart = nil; settled = false; grown = false; doneBeat = false; listShown = false; details = false }
        }
        .onChange(of: state.cleanDone) { d in if d { beginFinish() } }
        .onDisappear { if state.cleanDone { state.finishCleaning() } }
        .onReceive(NotificationCenter.default.publisher(for: AppWindows.willClose)) { n in
            if n.object as? String == "cleaning", state.cleanDone { state.finishCleaning() }
        }
    }

    func close() { state.finishCleaning(); AppWindows.shared.close("cleaning") }

    func msNow(_ d: Date) -> Double {
        if !finished { return -1 }                  // cleaning, or stopped
        if settled { return FinishBeat.total }
        guard let s = finishStart else { return 0 }
        return max(0, d.timeIntervalSince(s) * 1000)
    }

    func settle() {
        gen += 1
        finishStart = nil; grown = true; doneBeat = true; listShown = true; settled = true
    }

    func beginFinish() {
        if state.cleanStopped { settled = true; return }   // stopped: no finish; the log stays, so you can see where it stopped
        if reduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { settle(); return }
        gen += 1
        let g = gen
        finishStart = Date()
        withAnimation(.easeOut(duration: FinishBeat.grow / 1000)) { grown = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + FinishBeat.doneAt / 1000) { if gen == g { doneBeat = true } }
        DispatchQueue.main.asyncAfter(deadline: .now() + FinishBeat.listAt / 1000) { if gen == g { listShown = true } }
        DispatchQueue.main.asyncAfter(deadline: .now() + FinishBeat.total / 1000 + 0.1) {   // stop redrawing once it has settled
            if gen == g { settled = true; finishStart = nil }
        }
    }

    @ViewBuilder
    func display(ms: Double, date: Date, width W: CGFloat) -> some View {
        let fin = ms >= 0
        let beat = fin && ms >= FinishBeat.doneAt
        let binOnly = state.freed == 0 && state.trashed > 0
        let total = binOnly ? state.trashed : state.freed
        let p = Engine.parts(total)   // the real total the whole time: no count-up
        let fraction = min(1, CGFloat(Double(state.freed + state.trashed) / Double(max(1, state.expected))))
        let barFraction: CGFloat = state.cleanDone ? fraction : glide.step(fraction, at: date)
        let label: String = !state.cleanDone ? "Cleaning  ·  " + state.currentItem
            : state.cleanStopped ? "Stopped  ·  nothing else will be cleaned"
            : !beat ? "Finishing"
            : !state.binSaid.isEmpty ? "Done  ·  " + state.binSaid
            : binOnly ? "Done  ·  moved to the Trash"
            : state.skipped > 0 ? "Done  ·  cleaned, except \(state.skipped) file" + (state.skipped == 1 ? "" : "s") + " in use or too new" : "Done  ·  everything you ticked is cleaned"
        let showDetails = details
        let before = state.freeBefore, after = state.freeAfter, diskTotal = state.diskTotal, disk = state.diskName
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 7).fill(Theme.screen)
            SketchView { ctx, size in
                FinishBeat.draw(&ctx, size: size, ms: ms, bar: barFraction, details: showDetails, binOnly: binOnly,
                                before: before, after: after, total: diskTotal, disk: disk)
            }
            VStack(alignment: .leading, spacing: 4) {
                if beat {
                    // "DONE" at the size of "GB FREED", then what it means, small
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("DONE").font(Theme.display(24)).foregroundColor(Theme.screenInk)
                        Text(label.replacingOccurrences(of: "Done  ·  ", with: "·  ")).font(Theme.semi(12)).foregroundColor(Theme.screenMuted).lineLimit(1)
                    }
                    .frame(height: 20, alignment: .bottomLeading)
                } else {
                    Text(label).font(Theme.semi(12)).foregroundColor(Color(hex: 0xB4B1AA)).lineLimit(1)
                        .frame(height: 20, alignment: .bottomLeading)
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(p.0).font(Theme.display(60)).padding(.leading, -5)   // side bearing
                    Text(p.1 + (binOnly ? " TO TRASH" : " FREED")).font(Theme.display(24))
                    Spacer()
                    if !fin || showDetails {   // while cleaning: files and skipped
                        VStack(alignment: .trailing, spacing: 4) {
                            Text("\(state.cleanedFiles) files  ·  \(state.skipped) skipped").font(Theme.semi(13)).foregroundColor(Theme.screenInk)
                            if state.trashed > 0 && !binOnly { Text("+ \(Engine.fmt(state.trashed)) moved to the Trash").font(Theme.sans(12)).foregroundColor(Theme.screenMuted) }
                            if binOnly && state.cleanDone { Text("Empty the Trash to get this space back").font(Theme.sans(12)).foregroundColor(Theme.screenMuted) }
                        }
                    }
                }.foregroundColor(Theme.orange)
            }
            .padding(.horizontal, 20).padding(.top, 22)
            if fin && ms >= FinishBeat.listAt && !showDetails {
                resultList(width: W, binOnly: binOnly, total: total)
                    .opacity(FinishBeat.ease((ms - FinishBeat.listAt) / FinishBeat.listMs))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 7))
    }

    // The list of what went, beside the ring: the biggest items, the rest, and at the bottom the total, like a slip.
    func resultList(width W: CGFloat, binOnly: Bool, total: Int64) -> some View {
        let items = state.freedItems.filter { $0.bytes + $0.trashed > 0 }.sorted { $0.bytes + $0.trashed > $1.bytes + $1.trashed }
        let show = items.count > 5 ? 4 : items.count
        let rest = Array(items.dropFirst(show))
        let restBytes = rest.reduce(Int64(0)) { $0 + $1.bytes + $1.trashed }
        let colW = max(140, W - 334 - 20)
        let secs = max(1, Int(ceil(state.cleanSeconds)))   // never 0:00
        let time = String(format: "%ld:%02ld", secs / 60, secs % 60)
        let kept = state.skipped
        // a program that still holds a deleted file keeps its space until it closes
        let rose: Int64 = max(0, state.freeAfter - state.freeBefore)
        let lags: Bool = !binOnly && state.binSaid.isEmpty && state.freeAfter > 0 && total > rose + total / 5 + 209_715_200
        let files = "\(state.cleanedFiles) file" + (state.cleanedFiles == 1 ? "" : "s") + (lags ? "  ·  some space returns when open apps close" : kept > 0 ? "  ·  \(kept) kept (in use or too new)" : "")
        let mono = Theme.mono(12.5)
        let undone: Bool = !state.binSaid.isEmpty
        let inTrash: String = !undone ? "  Trash" : state.binBack ? "  back" : ""
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<show, id: \.self) { i in
                slipLine(items[i].name, Engine.fmt(items[i].bytes + items[i].trashed) + (items[i].trashed > 0 && items[i].bytes == 0 ? inTrash : ""), Theme.screenInk, mono)
            }
            if !rest.isEmpty { slipLine("+ \(rest.count) more", Engine.fmt(restBytes), Theme.screenMuted, mono) }
            if items.isEmpty { slipLine("Nothing needed cleaning", "", Theme.screenMuted, mono) }
            Spacer(minLength: 6)
            DottedRule().stroke(Theme.track, style: StrokeStyle(lineWidth: 1, dash: [1, 2])).frame(height: 1).padding(.bottom, 4)
            slipLine(binOnly ? "MOVED TO THE TRASH" : "FREED", Engine.fmt(total), Theme.orange, Theme.monoSemi(12.5))
            if undone { slipLine(state.binBack ? "Put back where it was" : "Emptied from the Trash", "", Theme.screenMuted, mono) }
            else if state.trashed > 0 && !binOnly { slipLine("+ waiting in the Trash", Engine.fmt(state.trashed), Theme.screenMuted, mono) }
            if binOnly && !undone { slipLine("Empty the Trash to get this space back", "", Theme.screenMuted, mono) }
            slipLine(files, time, Theme.screenMuted, mono)
        }
        .frame(width: colW, alignment: .leading)
        .padding(.leading, 20).padding(.top, 132).padding(.bottom, 18)
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    func slipLine(_ l: String, _ r: String, _ ink: Color, _ font: Font) -> some View {
        HStack(spacing: 12) {
            Text(l).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            Text(r).lineLimit(1).fixedSize()
        }
        .font(font).foregroundColor(ink).frame(height: 22)
    }

    var logView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array((state.cleanDone && !state.results.isEmpty ? ["What was cleaned", ""] + state.results + ["", "Every file:"] + state.log : state.log).enumerated()), id: \.offset) { i, line in
                        Text(line).font(Theme.mono(11)).foregroundColor(Theme.ink).lineLimit(1).truncationMode(.middle).id(i)
                    }
                }.padding(12)
            }
            .background(Theme.pane)
            .onChange(of: state.log.count) { n in if n > 0 { proxy.scrollTo(n - 1, anchor: .bottom) } }
            .onChange(of: state.cleanDone) { d in if d { proxy.scrollTo(0, anchor: .top) } }   // the summary sits on top
        }
    }
}

// MARK: - First-run guide
// The window dims, a lit cut-out sits on the real part, and a small display-style card explains it. The cut-out
// glides from one part to the next. Skip on every step; "?" replays it.

struct GuideAnchors: PreferenceKey {
    static var defaultValue: [Int: Anchor<CGRect>] = [:]
    static func reduce(value: inout [Int: Anchor<CGRect>], nextValue: () -> [Int: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

extension View {
    // marks a part the guide can light (0 display, 2 Storage map, 3 Clean, 5 Protected folders, 6 Back to recommended,
    // 9 top-right keys, 10 section rail, 11 list, 12 list header, 13 item panel)
    func guidePart(_ i: Int) -> some View { anchorPreference(key: GuideAnchors.self, value: .bounds) { [i: $0] } }
}

// Finds the window a view is in (the guide only starts when the main window is the one in front).
struct WindowReader: NSViewRepresentable {
    let found: (NSWindow?) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { [weak v] in found(v?.window) }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        let w = nsView.window
        if w != nil { DispatchQueue.main.async { found(w) } }
    }
}

final class GuideModel: ObservableObject {
    static let steps: [(title: String, body: String)] = [
        ("This is what you can free", "The big number is what's ticked right now. Each bar is one of your disks: orange is ticked, hatched is what you could still free. Beside it, the space you have now and after cleaning."),
        ("Three sections, by how careful to be", "Quick clean is safe and ticked for you. Big caches come back when they're needed. Deep clean may include your work. The small box ticks or unticks a whole section."),
        ("Each row is one thing to clean", "Tick a row to include it; the size is what it would free. Click the row itself to see what it is."),
        ("What's in it, right beside it", "The row you open says what it is and whether you'd miss it. Here are its files: untick what should stay, or tick just a few to clean only those. Click a folder to look inside. The age at the top decides how old files must be."),
        ("See what fills your disk", "Storage map shows every folder by size, on any drive. Nothing there deletes anything; you can add a folder to your cleanup list."),
        ("Protect folders, or start over", "Protected folders are never cleaned, whatever is ticked; your own files already are. Back to recommended ticks only Quick clean again."),
        ("Clean always asks first", "You see the list of what goes and choose Permanently delete or Trash. When it's done, a ring shows the space you got back."),
        ("Your look, and this guide", "Light, dark or your Mac's setting. The ? key shows this guide again whenever you want."),
    ]
    // what a step does before it points (open or close the item panel); set by the main window
    var enter: ((Int) -> Void)?
    static let seenKey = "guideSeen"
    static var seen: Bool { UserDefaults.standard.bool(forKey: seenKey) }
    // a test or screenshot run (CI): the guide never starts by itself. "--test-run" as an argument
    // (open … --args --test-run), or SH_TEST_RUN / CI / GITHUB_ACTIONS in the environment.
    static var testRun: Bool {
        let env = ProcessInfo.processInfo.environment
        return CommandLine.arguments.contains("--test-run") || env["SH_TEST_RUN"] != nil || env["CI"] != nil || env["GITHUB_ACTIONS"] != nil
    }

    @Published var step: Int? = nil
    @Published var shown = false   // the veil, faded in
    weak var window: NSWindow?
    private var closing = false
    private var keyMonitor: Any?
    private var waitObserver: NSObjectProtocol?

    func start() {
        guard step == nil else { return }
        closing = false
        enter?(0)
        step = 0
        DispatchQueue.main.async { withAnimation(.easeOut(duration: 0.18)) { self.shown = true } }
        // Esc skips; Enter, Space and the right arrow go on; the left arrow goes back. The window behind gets no keys.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self = self, self.step != nil else { return e }
            if e.modifierFlags.contains(.command) { return e }
            if let w = self.window, e.window !== w { return e }
            switch e.keyCode {
            case 53: self.finish()
            case 36, 76, 49, 124: self.next()
            case 123: self.back()
            default: break
            }
            return nil
        }
    }

    func go(_ n: Int) {
        guard step != nil, !closing, n >= 0 else { return }
        if n >= GuideModel.steps.count { finish(); return }
        enter?(n)   // e.g. the panel opens first; the cut-out then glides to where the part is now
        withAnimation(.easeOut(duration: 0.3)) { step = n }
    }
    func next() { go((step ?? 0) + 1) }
    func back() { if let s = step, s > 0 { go(s - 1) } }

    // skipped or finished: remembered, so it starts by itself only once
    func finish() {
        guard step != nil, !closing else { return }
        closing = true
        UserDefaults.standard.set(true, forKey: GuideModel.seenKey)
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        withAnimation(.easeOut(duration: 0.18)) { shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self = self else { return }
            self.step = nil; self.closing = false
        }
    }

    // Once, the first time a scan finishes: now if this window is the one in front, else when it next is.
    func autoStart(when ok: @escaping () -> Bool, before: @escaping () -> Void) {
        guard !GuideModel.testRun, !GuideModel.seen, step == nil, waitObserver == nil else { return }
        if NSApp.isActive, let w = window, w.isKeyWindow {
            if ok() { before(); start() }
            return
        }
        waitObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            if let w = self.window, (note.object as? NSWindow) !== w { return }
            if let o = self.waitObserver { NotificationCenter.default.removeObserver(o); self.waitObserver = nil }
            if !GuideModel.seen, self.step == nil, ok() { before(); self.start() }
        }
    }
}

// The veil with a rounded cut-out (veil: true), or just the cut-out's outline. The cut-out glides between steps.
struct GuideShape: Shape {
    var hole: CGRect
    var veil: Bool
    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(AnimatablePair(hole.minX, hole.minY), AnimatablePair(hole.width, hole.height)) }
        set { hole = CGRect(x: newValue.first.first, y: newValue.first.second, width: newValue.second.first, height: newValue.second.second) }
    }
    func path(in rect: CGRect) -> Path {
        var p = Path()
        if veil { p.addRect(rect) }
        p.addRoundedRect(in: hole, cornerSize: CGSize(width: 6, height: 6))
        return p
    }
}

struct GuideCardHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct GuideOverlay: View {
    @ObservedObject var guide: GuideModel
    let targets: [CGRect?]
    let size: CGSize
    @State private var cardH: CGFloat = 170
    private let cardW: CGFloat = 320

    var body: some View {
        let step = min(max(guide.step ?? 0, 0), GuideModel.steps.count - 1)
        let fallback = CGRect(x: size.width / 2 - 80, y: size.height / 2 - 40, width: 160, height: 80)
        let target: CGRect = (step < targets.count ? targets[step] : nil) ?? fallback
        let spot = target.insetBy(dx: -6, dy: -6)
        let o = cardOrigin(spot)
        let last = step == GuideModel.steps.count - 1
        ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle()).onTapGesture { }   // the window behind waits
            GuideShape(hole: spot, veil: true).fill(Color(hex: 0x121212).opacity(0.58), style: FillStyle(eoFill: true))
            GuideShape(hole: spot, veil: false).stroke(Theme.orange, lineWidth: 2)
            VStack(alignment: .leading, spacing: 0) {
                Text(GuideModel.steps[step].title).font(Theme.bold(16.5)).foregroundColor(Theme.screenInk)
                    .fixedSize(horizontal: false, vertical: true)   // a long title wraps and pushes the body down
                Text(GuideModel.steps[step].body).font(Theme.sans(13)).foregroundColor(Theme.screenInk.opacity(0.82))
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 8)
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    Text("\(step + 1) / \(GuideModel.steps.count)").font(Theme.mono(11.5)).foregroundColor(Theme.screenMuted)
                    Spacer(minLength: 8)
                    if step > 0 {
                        Button { guide.back() } label: { Text("Back").underline() }
                            .buttonStyle(.plain).font(Theme.semi(12)).foregroundColor(Theme.screenInk)
                    }
                    if !last {
                        Button { guide.finish() } label: { Text("Skip").underline() }
                            .buttonStyle(.plain).font(Theme.semi(12)).foregroundColor(Theme.screenInk)
                    }
                    Button(last ? "Got it" : "Next") { guide.next() }.buttonStyle(KeyStyle(primary: true))
                }
                .padding(.top, 14)
            }
            .padding(14)
            .frame(width: cardW, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 5).fill(Theme.screen))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(hex: 0x5A564F), lineWidth: 1))
            .shadow(color: Color.black.opacity(0.3), radius: 10, x: 3, y: 6)
            .background(GeometryReader { p in Color.clear.preference(key: GuideCardHeight.self, value: p.size.height) })
            .offset(x: o.x, y: o.y)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .opacity(guide.shown ? 1 : 0)
        .onPreferenceChange(GuideCardHeight.self) { h in if h > 0 { cardH = h } }
    }

    // under the lit part if there's room, else above it; always inside the window
    func cardOrigin(_ spot: CGRect) -> CGPoint {
        let x = max(16, min(size.width - cardW - 16, spot.midX - cardW / 2))
        var y = spot.maxY + 14 + cardH < size.height - 12 ? spot.maxY + 14 : spot.minY - 14 - cardH
        if y < 12 { y = min(size.height - cardH - 12, spot.minY + 24) }
        return CGPoint(x: x, y: y)
    }
}

// MARK: - Protected folders

struct ProtectView: View {
    @EnvironmentObject var state: AppState
    @State private var tick = 0
    let always = ["Documents, Desktop, Pictures, Movies, Music, Public and iCloud Drive",
                  "Downloads (only old installers and archives can be cleaned, and only if you tick that item)",
                  "Your code and project folders (Projects, Developer)",
                  "Keys and sign-in settings (.ssh, .gnupg, .aws, .kube, .docker)",
                  "AI agents' memory folders (for example Claude Code's memory)",
                  "macOS and installed apps",
                  "Anything reached through a link (links are never followed)",
                  "Space Hunter itself: the app, its settings and its log"]
    var body: some View {
        let mine = Keep.all
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Protected folders  ·  never cleaned, whatever is ticked").font(Theme.semi(12)).foregroundColor(Color(hex: 0xB4B1AA))
                // never "0 folders": the built-in protection is always there, even before you add your own
                Text("\(always.count) BUILT IN + \(mine.count) YOURS").font(Theme.display(33)).foregroundColor(Theme.screenInk)
                Text("The places Space Hunter never touches, plus any folder you add.").font(Theme.sans(13)).foregroundColor(Theme.screenMuted)
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading).background(RoundedRectangle(cornerRadius: 7).fill(Theme.screen))
            HStack {
                Button("Add folder") { pick() }.buttonStyle(KeyStyle())
                Text("Anything inside a protected folder is skipped by every item, every time.").font(Theme.sans(12)).foregroundColor(Theme.muted)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Your protected folders").font(Theme.semi(14)).padding(.top, 8)
                    if mine.isEmpty { Text("None yet. Press Add folder above.").font(Theme.sans(13)).foregroundColor(Theme.soft) }
                    ForEach(mine, id: \.self) { p in
                        HStack(spacing: 10) {
                            Button("Remove") { Keep.remove(p); tick += 1; state.scan() }.buttonStyle(KeyStyle())
                            Text(p.replacingOccurrences(of: Engine.home.path, with: "~")).font(Theme.sans(13)).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Text("Built in").font(Theme.semi(14)).padding(.top, 12)
                    // one row each, a line under it, like the main list
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(always, id: \.self) { t in
                            Text(t).font(Theme.sans(13)).foregroundColor(Theme.muted).fixedSize(horizontal: false, vertical: true)
                                .padding(.leading, 2).padding(.vertical, 9)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .overlay(Rectangle().fill(Theme.line).frame(height: 1), alignment: .bottom)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(tick)
        }
        .padding(18).frame(minWidth: 560, minHeight: 420).background(Theme.chassis)
    }

    func pick() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.prompt = "Protect"
        if panel.runModal() == .OK, let url = panel.url { Keep.add(url.path); tick += 1; state.scan() }
    }
}

// MARK: - Storage map

final class FolderNode: Identifiable {
    let id = UUID()
    let name: String, path: String
    weak var parent: FolderNode?
    var kids: [FolderNode] = []
    var size: Int64 = 0, files: Int64 = 0, ownSize: Int64 = 0, ownFiles: Int64 = 0
    var denied = false   // couldn't look inside
    init(name: String, path: String, parent: FolderNode?) { self.name = name; self.path = path; self.parent = parent }
}

final class Scanner: ObservableObject {
    @Published var scanned: Int64 = 0
    @Published var scannedBytes: Int64 = 0
    @Published var running = false
    @Published var root: FolderNode?
    @Published var grew: [Growth] = []     // since the last time it was measured the same way
    @Published var grewSince = Date.distantPast
    var cancel = false
    var lastTick = Date()   // the file count last moved; a long pause means macOS is asking for access
    private var count: Int64 = 0, bytes: Int64 = 0
    private let lock = NSLock()

    func start(_ path: String) {
        running = true; root = nil; grew = []; scanned = 0; scannedBytes = 0; count = 0; bytes = 0; cancel = false; lastTick = Date()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            self.lock.lock(); let c = self.count, b = self.bytes; self.lock.unlock()
            if c != self.scanned { self.lastTick = Date() }
            self.scanned = c; self.scannedBytes = b
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let node = FolderNode(name: path, path: path, parent: nil)
            self.fill(node)
            self.total(node)
            let more = self.cancel ? nil : Grew.since(node)   // only a scan that ran to its end is compared, or noted
            DispatchQueue.main.async {
                timer.invalidate(); self.root = node; self.running = false
                if let m = more { self.grew = m.list; self.grewSince = m.when }
                self.lock.lock(); self.scanned = self.count; self.scannedBytes = self.bytes; self.lock.unlock()
            }
        }
    }

    // Reads each folder with plain directory calls (much faster than asking for URL properties one file at a
    // time) and measures the first two levels' folders in parallel, as SSDs answer several reads at once.
    private func fill(_ n: FolderNode, depth: Int = 0) {
        if cancel { return }
        guard let dir = opendir(n.path) else { n.denied = true; return }
        let fd = dirfd(dir)
        var addCount: Int64 = 0, addBytes: Int64 = 0
        var st = stat()
        while let ent = readdir(dir) {
            let name = withUnsafeBytes(of: ent.pointee.d_name) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            if name == "." || name == ".." { continue }
            if fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) != 0 { continue }
            let mode = st.st_mode & S_IFMT
            if mode == S_IFDIR {
                let p = n.path == "/" ? "/" + name : n.path + "/" + name
                if p == "/System/Volumes" || p == "/Volumes" || p == "/dev" { continue }
                n.kids.append(FolderNode(name: name, path: p, parent: n))
            } else if mode == S_IFREG {
                let size = Int64(st.st_blocks) * 512
                n.ownSize += size; n.ownFiles += 1; addCount += 1; addBytes += size
            }
        }
        closedir(dir)
        lock.lock(); count += addCount; bytes += addBytes; lock.unlock()
        let kids = n.kids
        if depth < 2 && kids.count > 1 {
            DispatchQueue.concurrentPerform(iterations: kids.count) { i in fill(kids[i], depth: depth + 1) }
        } else {
            for k in kids { fill(k, depth: depth + 1) }
        }
    }

    private func total(_ n: FolderNode) {
        n.size = n.ownSize; n.files = n.ownFiles
        for k in n.kids { total(k); n.size += k.size; n.files += k.files }
        n.kids.sort { $0.size > $1.size }
    }
}

// The places the Storage map can measure: your home folder, then every disk (internal and external).
struct VolumeChoice: Identifiable, Equatable {
    let id: String          // the path measured
    let name: String
    let total: Int64, free: Int64
    let removable: Bool

    static let keys: [URLResourceKey] = [.volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeIsRemovableKey, .volumeIsInternalKey]
    static func home() -> VolumeChoice {
        let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: Set(keys))
        return VolumeChoice(id: Engine.home.path, name: "Home folder", total: Int64(v?.volumeTotalCapacity ?? 0),
                            free: Int64(v?.volumeAvailableCapacity ?? 0), removable: false)
    }

    // Called off the main thread: a network folder that's offline takes long to answer.
    static func all() -> [VolumeChoice] {
        var out: [VolumeChoice] = [home()]
        for u in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? [] {
            guard let v = try? u.resourceValues(forKeys: Set(keys)), let total = v.volumeTotalCapacity, total > 0 else { continue }
            out.append(VolumeChoice(id: u.path, name: v.volumeName ?? u.lastPathComponent, total: Int64(total),
                                    free: Int64(v.volumeAvailableCapacity ?? 0), removable: v.volumeIsInternal == false || v.volumeIsRemovable == true))
        }
        return out
    }
}

struct DriveKeyStyle: ButtonStyle {
    var open = false
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed || open
        return configuration.label
            .foregroundColor(enabled ? Theme.ink : Theme.disabled)
            .padding(.horizontal, 14).frame(width: 300, height: 32)
            .background(RoundedRectangle(cornerRadius: 4).fill(enabled ? Theme.key : Theme.keyOff))
            .background(RoundedRectangle(cornerRadius: 4).fill(enabled ? Theme.keyShadow : Theme.line).offset(y: pressed ? 0 : 2))
            .offset(y: pressed ? 2 : 0)
            .contentShape(Rectangle())
    }
}

struct DriveKeyAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

// The list the drive key opens. The window behind it dims until a place is picked or the list is dismissed.
struct DriveList: View {
    let choices: [VolumeChoice]
    let current: String?
    let pick: (VolumeChoice) -> Void
    @State private var hover: String?
    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(choices.enumerated()), id: \.element.id) { i, c in
                let sel = c.id == current
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(c.name + (c.removable ? "   EXTERNAL" : "")).font(Theme.semi(14)).foregroundColor(Theme.ink).lineLimit(1)
                        Text("\(Engine.fmt(c.free)) free of \(Engine.fmt(c.total))").font(Theme.sans(12)).foregroundColor(Theme.muted)
                    }
                    Spacer(minLength: 12)
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Theme.line)
                            Rectangle().fill(sel ? Theme.orange : Theme.used)
                                .frame(width: g.size.width * CGFloat(c.total > 0 ? Double(c.total - c.free) / Double(c.total) : 0))
                        }
                    }.frame(width: 180, height: 8)
                }
                .padding(.horizontal, 20).frame(height: 56)
                .background(hover == c.id ? Theme.hover : Color.clear)
                .overlay(Group { if sel { Rectangle().fill(Theme.orange).frame(width: 4).padding(.vertical, 6) } }, alignment: .leading)
                .overlay(Group { if i < choices.count - 1 { Rectangle().fill(Theme.line).frame(height: 1).padding(.horizontal, 16) } }, alignment: .bottom)
                .contentShape(Rectangle())
                .onHover { inside in if inside { hover = c.id } else if hover == c.id { hover = nil } }
                .onTapGesture { pick(c) }
            }
        }
        .padding(.vertical, 8)
        .frame(width: 520)
        .background(RoundedRectangle(cornerRadius: 5).fill(Theme.key))
        .shadow(color: .black.opacity(0.25), radius: 10, x: 3, y: 6)
    }
}

struct FinderView: View {
    @EnvironmentObject var state: AppState
    @StateObject private var scanner = Scanner()
    @State private var current: FolderNode?
    @State private var added: Set<String> = []
    @State private var target: Int64 = 0
    @State private var place: VolumeChoice?
    @State private var listOpen = false
    @State private var choices: [VolumeChoice] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            FinderHeader(scanner: scanner, current: current, target: target)
            HStack(spacing: 8) {
                Button {
                    DispatchQueue.global(qos: .userInitiated).async {
                        let all: [VolumeChoice] = VolumeChoice.all()
                        DispatchQueue.main.async {
                            choices = all
                            withAnimation(.easeOut(duration: 0.16)) { listOpen = true }
                        }
                    }
                } label: {
                    HStack(spacing: 10) {
                        Text(place?.name ?? "Home folder").font(Theme.bold(13)).lineLimit(1)
                        if let p = place { Text("·  \(Engine.fmt(p.free)) free").font(Theme.sans(13)).lineLimit(1) }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold))
                    }
                }
                .buttonStyle(DriveKeyStyle(open: listOpen))
                .disabled(scanner.running)
                .anchorPreference(key: DriveKeyAnchor.self, value: .bounds) { $0 }
                if current != nil && !scanner.grew.isEmpty {
                    GrewLine(list: scanner.grew, since: scanner.grewSince, open: { n in current = n }, forget: { Grew.forget(); scanner.grew = [] })
                        .padding(.leading, 12)
                }
                Spacer(minLength: 0)
            }
            if let c = current {
                let isAdded = added.contains(c.path) || Custom.all.contains(c.path)
                PathBar(node: c, canAdd: Engine.canAdd(c.path) == nil, isAdded: isAdded, toggle: {
                    if isAdded { Custom.remove(c.path); added.remove(c.path) } else { Custom.add(c.path); added.insert(c.path) }
                    state.reload()
                }) { n in current = n }
                if c.kids.filter({ $0.size > 0 }).count + (c.ownSize > 0 ? 1 : 0) + ((c.parent == nil && place?.id == c.path) ? 1 : 0) > 1 {
                TreeMap(node: c, free: (c.parent == nil && place?.id == c.path) ? (place?.free ?? 0) : 0, added: added) { k in current = k }
                    .frame(height: 240)
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(c.kids.filter { $0.size > 0 }) { k in
                            FolderRow(node: k, parentSize: max(1, c.size), isAdded: added.contains(k.path),
                                      open: { if !k.kids.isEmpty { current = k } },
                                      add: { Custom.add(k.path); added.insert(k.path); state.reload() })
                        }
                        FileRows(path: c.path, parentSize: max(1, c.size))
                    }
                }
            } else {
                Spacer()
            }
            Text("\u{201C}Add to list\u{201D} puts a folder or file in Deep clean, unticked. Nothing here deletes anything.")
                .font(Theme.sans(12)).foregroundColor(Theme.muted)
        }
        .padding(18).frame(minWidth: 760, minHeight: 520).background(Theme.chassis)
        .overlayPreferenceValue(DriveKeyAnchor.self) { anchor in
            GeometryReader { g in
                if listOpen, let a = anchor {
                    let r = g[a]
                    ZStack(alignment: .topLeading) {
                        Color.black.opacity(0.42).contentShape(Rectangle())
                            .onTapGesture { withAnimation(.easeOut(duration: 0.12)) { listOpen = false } }
                        DriveList(choices: choices, current: place?.id ?? Engine.home.path) { c in
                            withAnimation(.easeOut(duration: 0.12)) { listOpen = false }
                            if c.id != scanner.root?.path { place = c; start(c.id) }
                        }
                        .offset(x: r.minX, y: r.maxY + 6)
                    }
                    .transition(.opacity)
                }
            }
        }
        .onExitCommand { withAnimation(.easeOut(duration: 0.12)) { listOpen = false } }
        .onAppear { if scanner.root == nil { place = VolumeChoice.home(); start(Engine.home.path) } }
        .onDisappear { scanner.cancel = true }   // closing the map stops its scan
        .onReceive(NotificationCenter.default.publisher(for: AppWindows.willClose)) { n in
            if n.object as? String == "finder" { scanner.cancel = true }
        }
        .onChange(of: scanner.root?.id) { _ in current = scanner.root }
    }

    func start(_ path: String) {
        guard !scanner.running else { return }
        let dk = Engine.disk()
        if let p = place, p.id == path, path != Engine.home.path { target = p.total - p.free } else { target = path == "/" ? dk.total - dk.free : 0 }
        current = nil; scanner.start(path)
    }
}

struct FinderHeader: View {
    @ObservedObject var scanner: Scanner
    let current: FolderNode?
    let target: Int64
    // at a disk's top level the map shows that disk's used space; deeper, the size of the folder you're in
    var idleLabel: String {
        guard let c = current else { return "Storage map  ·  nothing is deleted here" }
        let atDisk = c.parent == nil && c.path != Engine.home.path
        let disk = c.path == "/" ? Engine.diskName() : (c.path as NSString).lastPathComponent
        return "Storage map  ·  " + (atDisk ? "used on \(disk)" : "size of this folder") + "  ·  nothing is deleted here"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Ticker(every: 1) { now in
                let stalled = scanner.running && now.timeIntervalSince(scanner.lastTick) > 3
                Text(stalled ? "Storage map  ·  waiting for macOS: if it asks to access a folder, click Allow"
                     : scanner.running ? "Storage map  ·  counting files" : idleLabel)
                    .font(Theme.semi(12)).foregroundColor(stalled ? Theme.screenInk : Color(hex: 0xB4B1AA))
            }
            if scanner.running {
                Text("\(scanner.scanned) FILES").font(Theme.display(52)).foregroundColor(Theme.orange)
                ScanBar(done: scanner.scannedBytes, target: target).frame(height: 14)
                Text(target > 0 ? "Measured \(Engine.fmt(scanner.scannedBytes)) of \(Engine.fmt(target)) used" : "Measured \(Engine.fmt(scanner.scannedBytes)) so far")
                    .font(Theme.semi(13)).foregroundColor(Theme.screenInk)
            } else if let c = current {
                let p = Engine.parts(c.size)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(p.0).font(Theme.display(52)).padding(.leading, -5)   // side bearing
                    Text(p.1).font(Theme.display(22))
                }.foregroundColor(Theme.orange)
                Text(c.path.replacingOccurrences(of: Engine.home.path, with: "~")).font(Theme.sans(15)).foregroundColor(Theme.screenInk).lineLimit(1).truncationMode(.middle)
                Text("\(c.files) files").font(Theme.sans(12)).foregroundColor(Theme.screenMuted)
            }
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 150)
        .background(RoundedRectangle(cornerRadius: 7).fill(Theme.screen))
    }
}

// The Clean key while it waits on a scan: a faint orange fill to the share of items measured, and a soft light band
// passing over every 1.6 s, moved by the clock.
struct KeySheen: View {
    let progress: Double
    @State private var start = Date()
    var body: some View {
        GeometryReader { g in
            Ticker { now in
                let w = g.size.width, band = w * 0.35
                let t = (now.timeIntervalSince(start)).truncatingRemainder(dividingBy: 1.6) / 1.6
                let x = -band + (w + band) * (1 - (1 - t) * (1 - t))
                ZStack(alignment: .leading) {
                    Rectangle().fill(Theme.orange.opacity(0.16)).frame(width: w * min(1, max(0, progress)))
                        .animation(.easeOut(duration: 0.4), value: progress)
                    LinearGradient(gradient: Gradient(colors: [Color.white.opacity(0), Color.white.opacity(0.28), Color.white.opacity(0)]), startPoint: .leading, endPoint: .trailing)
                        .frame(width: band).offset(x: x)
                }
                .frame(width: w, height: g.size.height, alignment: .leading)
            }
        }
    }
}

// A turning ring beside the number while the items are measured.
struct SpinRing: View {
    var width: CGFloat = 5
    @State private var start = Date()
    var body: some View {
        // driven by time at the display's frame rate (300° a second), so a late frame never jumps
        Ticker { now in
            let angle = (max(0, now.timeIntervalSince(start)) * 300).truncatingRemainder(dividingBy: 360)
            ZStack {
                Circle().stroke(Theme.track, lineWidth: width)
                Circle().trim(from: 0, to: 0.3).stroke(Theme.orange, style: StrokeStyle(lineWidth: width, lineCap: .round))
                    .rotationEffect(.degrees(angle))
            }
        }
    }
}

// Where you are in the Storage map: a Back key, then every folder from the top down, each one clickable.
struct PathBar: View {
    let node: FolderNode
    var canAdd = false
    var isAdded = false
    var toggle: () -> Void = {}
    let go: (FolderNode) -> Void
    var body: some View {
        let chain = trail()
        HStack(spacing: 10) {
            Button { if let p = node.parent { go(p) } } label: {
                HStack(spacing: 6) { Image(systemName: "chevron.left").font(.system(size: 11, weight: .bold)); Text("Back") }
            }
            .buttonStyle(KeyStyle()).disabled(node.parent == nil)
            .keyboardShortcut(.leftArrow, modifiers: .command)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(chain.enumerated()), id: \.offset) { i, n in
                            if i > 0 { Chevron(color: Theme.soft).scaleEffect(0.7) }
                            Button(name(n)) { go(n) }
                                .buttonStyle(.plain)
                                .font(i == chain.count - 1 ? Theme.bold(13) : Theme.sans(13))
                                .foregroundColor(i == chain.count - 1 ? Theme.ink : Theme.muted)
                                .disabled(i == chain.count - 1)
                                .id(i)
                        }
                    }
                }
                .onAppear { proxy.scrollTo(chain.count - 1, anchor: .trailing) }
                .onChange(of: node.id) { _ in proxy.scrollTo(trail().count - 1, anchor: .trailing) }
            }
            // add the folder you've opened, so you don't have to go back to add it
            if canAdd || isAdded {
                Button(isAdded ? "Added  ·  remove" : "+ Add this folder") { toggle() }.buttonStyle(KeyStyle(toggled: isAdded))
            }
            // open the folder you're looking at, beside its name in the trail
            Button("Show in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: node.path)) }.buttonStyle(KeyStyle())
        }
    }
    func trail() -> [FolderNode] { var c: [FolderNode] = []; var n: FolderNode? = node; while let x = n { c.insert(x, at: 0); n = x.parent }; return c }
    func name(_ n: FolderNode) -> String {
        if n.parent != nil { return n.name }
        return n.path == "/" ? "Disk" : n.path == Engine.home.path ? "Home" : (n.path as NSString).lastPathComponent
    }
}

// The line over a file list: what to do here, and Tick all / Untick all when they'd do something.
struct ListBar: View {
    @EnvironmentObject var state: AppState
    let cat: Cat
    let text: String
    let hint: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(text).font(Theme.bold(13)).foregroundColor(Theme.ink).lineLimit(1).fixedSize()
            Text(hint).font(Theme.sans(11)).foregroundColor(Theme.soft).lineLimit(1)
            Spacer(minLength: 4)
            if !cat.checked { LinkKey(text: "Tick all") { set(true) }.fixedSize() }
            if cat.checked || cat.partial { LinkKey(text: "Untick all") { set(false) }.fixedSize().padding(.leading, 8) }
        }
        .padding(.vertical, 7)
        .overlay(Rectangle().fill(Theme.line).frame(height: 1), alignment: .bottom)
    }
    // what you chose to always keep stays kept
    func set(_ on: Bool) {
        guard let i = state.cats.firstIndex(where: { $0.id == cat.id }) else { return }
        state.cats[i].checked = on; state.cats[i].picks = []
        state.picksChanged(cat.id)
    }
}

enum InsideLine: Identifiable {
    case head(Int)
    case row(InsideEntry)
    case foot(InsideEntry)          // under an open folder: show the rest, open in Finder
    case tail(Int, Int, Int64)      // a group's small ones: group, how many, how much
    case note(String)
    var id: String {
        switch self {
        case .head(let g): return "head|\(g)"
        case .row(let e): return "row|" + e.path
        case .foot(let e): return "foot|" + e.path
        case .tail(let g, _, _): return "tail|\(g)"
        case .note(let t): return "note|" + t
        }
    }
}

// The rows of an item's file list. Folders are measured off the main thread; everything here changes on it.
final class InsideModel: ObservableObject {
    @Published private(set) var lines: [InsideLine] = []
    @Published private(set) var rules: InsideRules?
    @Published private(set) var sorted = false
    @Published private(set) var groups = 0
    private(set) var opened = Set<Int>()       // groups whose small ones are shown
    private var rows: [InsideEntry] = []
    private var order: [Int: [InsideEntry]] = [:]
    private var roots: [String] = []
    private var token = 0
    private var hovering = false
    private var wantSort = false
    private var shifted = Date.distantPast
    private var folded = false
    private var leave = Set<String>()          // folders that have a row of their own on the list

    // what's in a group, for the link on its heading
    func inGroup(_ g: Int) -> [InsideEntry] { order[g] ?? [] }

    // rows just moved: a click meant for another row is ignored
    var settled: Bool { Date().timeIntervalSince(shifted) > 0.5 }

    func open(_ cat: Cat, _ roots: [String]) {
        token += 1
        let my: Int = token
        self.roots = roots
        rows = []; order = [:]; opened = []; sorted = false; wantSort = false; groups = 0
        lines = [InsideLine.note("looking inside\u{2026}")]
        leave = cat.exclude
        update(cat)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var cat: Cat = cat
            cat.exclude = cat.leave()
            let out: Set<String> = cat.exclude
            DispatchQueue.main.async { if let s = self, s.token == my { s.leave = out } }
            var found: [InsideEntry] = []
            for r in roots { found += InsideEntry.list(r, cat, depth: 0, up: nil) ?? [] }
            let first: [InsideEntry] = found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            DispatchQueue.main.async {
                guard let self = self, self.token == my else { return }
                self.rows = first; self.flat()
            }
            self?.measure(first, cat, top: true, my)
            DispatchQueue.main.async {
                guard let self = self, self.token == my else { return }
                self.settle()
            }
        }
    }

    func close() { token += 1 }

    // On a background queue: sizes arrive a few at a time.
    private func measure(_ list: [InsideEntry], _ cat: Cat, top: Bool, _ my: Int) {
        var batch: [(InsideEntry, FolderSize)] = []
        var last = Date()
        func send() {
            let ready = batch
            batch = []
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.token == my else { return }
                for (e, m) in ready { e.m = m; e.timed = true }
                self.refresh()
            }
        }
        for e in list where e.dir {
            guard let m = FolderSize.measure(e.path, cat, top: top, stop: { [weak self] in self?.token != my }) else { return }
            batch.append((e, m))
            if Date().timeIntervalSince(last) > 0.4 { send(); last = Date() }
        }
        send()
    }

    // the item changed (a tick, a keep): every row reads anew; they're grouped again once the pointer has left
    func update(_ cat: Cat) {
        rules = makeRules(cat)
        if sorted { settle() }
    }
    private func refresh() { if let r = rules { rules = makeRules(r.cat) } }
    private func makeRules(_ cat: Cat) -> InsideRules {
        var tops: [String: Date] = [:]
        for e in rows where e.dir && e.timed { tops[e.path] = e.m.newest }
        var cat: Cat = cat
        cat.exclude = leave
        return InsideRules(cat: cat, roots: roots, skip: Custom.skip, tops: tops)
    }

    func hover(_ on: Bool) {
        hovering = on
        if !on && wantSort { sort() }
    }
    private func settle() {
        if hovering && sorted { wantSort = true } else { sort() }
    }

    private func sort() {
        guard let r = rules else { return }
        wantSort = false
        var by: [Int: [InsideEntry]] = [:]
        for e in rows where !e.isEmptyFolder {
            e.group = r.group(e)
            by[e.group, default: []].append(e)
        }
        for g in by.keys { by[g]?.sort { $0.m.size > $1.m.size } }
        order = by; groups = by.count; sorted = true
        shifted = Date()
        flat()
        if !folded, let n = TestRun.number("--fold") {   // test hook: open the first N folders
            folded = true
            for e in (order[0] ?? []).filter({ $0.dir }).prefix(n) { unfold(e) }
        }
    }

    private func flat() {
        var out: [InsideLine] = []
        if !sorted {
            for e in rows.prefix(300) { add(e, &out) }
            if rows.isEmpty { out = [InsideLine.note("looking inside\u{2026}")] }
            lines = out
            return
        }
        for g in [0, 1, 3, 2] {
            guard let list = order[g], !list.isEmpty else { continue }
            if order.count > 1 { out.append(.head(g)) }
            let show: Int = shown(g, list.count)
            for e in list.prefix(show) { add(e, &out) }
            if list.count > show {
                let rest: Int64 = list.dropFirst(show).reduce(Int64(0)) { $0 + $1.m.size }
                out.append(.tail(g, list.count - show, rest))
            }
        }
        let bare: Int = rows.filter { $0.isEmptyFolder }.count
        if bare > 0 { out.append(.note("+ \(bare) empty folder" + (bare == 1 ? "" : "s"))) }
        if out.isEmpty { out.append(.note("Nothing in it to clean")) }
        lines = out
    }

    private func shown(_ g: Int, _ n: Int) -> Int {
        if opened.contains(g) { return min(n, 300) }
        var most = 300
        if g == 0 || g == 3 { most = InsideRules.first }
        if g == 1 && rules?.whole == true { most = 3 }
        if g == 1 && rules?.cat.sessions == true { most = 12 }
        return n <= most + 2 ? n : most
    }

    private func add(_ e: InsideEntry, _ out: inout [InsideLine]) {
        out.append(.row(e))
        guard e.opened, let kids = e.kids else { return }
        for k in kids.prefix(e.shown) { add(k, &out) }
        out.append(.foot(e))
    }

    func showAll(_ group: Int) { opened.insert(group); flat() }
    func showAll(in e: InsideEntry) { e.all = true; flat() }

    // A folder opens under its own row, read again each time; its files are measured first, so nothing jumps.
    func unfold(_ e: InsideEntry) {
        if e.opened { e.opened = false; e.kids = nil; e.all = false; flat(); return }
        guard let cat = rules?.cat else { return }
        e.opened = true; e.kids = nil
        flat()
        let my: Int = token
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found: [InsideEntry]? = InsideEntry.list(e.path, cat, depth: e.depth + 1, up: e)
            var kids: [InsideEntry] = []
            for k in found ?? [] {
                if k.dir {
                    guard let m = FolderSize.measure(k.path, cat, top: false, stop: { [weak self] in self?.token != my }) else { return }
                    k.m = m; k.timed = true
                }
                kids.append(k)
            }
            let ready: [InsideEntry] = kids.sorted { $0.m.size > $1.m.size }
            let denied: Bool = found == nil
            DispatchQueue.main.async {
                guard let self = self, self.token == my, e.opened else { return }
                e.kids = ready
                if denied { e.m.denied = true; e.m.holds = "Couldn't look inside" }
                self.shifted = Date()
                self.flat()
            }
        }
    }
}

// What's in an item: its files and folders, biggest first. In a ticked item everything ticked is cleaned (unticking
// keeps it always); in an unticked one only what you tick here goes, in the next clean.
struct InsideList: View {
    @EnvironmentObject var state: AppState
    let cat: Cat
    let roots: [String]
    @StateObject private var model = InsideModel()
    struct Ticks: Equatable { let checked: Bool; let picks: Set<String> }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ListBar(cat: cat, text: barText, hint: barHint)
            if let r = model.rules {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.lines) { l in line(l, r) }
                }
            }
        }
        .padding(.bottom, 12)
        .onHover { h in model.hover(h) }
        .onAppear { model.open(current, roots) }
        .onDisappear { model.close() }
        .onChange(of: Ticks(checked: cat.checked, picks: cat.picks)) { _ in model.update(current) }
        .onChange(of: cat.ageMinutes) { _ in model.open(current, roots) }
        .onChange(of: state.cleanDone) { done in if done { model.open(current, roots) } }
    }

    var current: Cat { state.cats.first { $0.id == cat.id } ?? cat }

    var barText: String {
        let onlyYours: Bool = cat.yours > 0 && cat.bytes == 0 && cat.files == 0   // nothing goes unless you tick it
        if cat.checked && !cat.plus && !onlyYours { return "Untick what should always stay" }
        if cat.picks.isEmpty { return "Tick what to delete" }
        return "\(cat.picks.count)" + (cat.plus ? " of yours ticked" : " ticked") + (cat.pickBytes >= 0 ? "  ·  " + Engine.fmt(cat.pickBytes) : "")
    }
    var barHint: String {
        if cat.partial { return cat.ageChoice && cat.ageMinutes > 0 ? "whatever their age" : "" }
        return !cat.checked && model.sorted && model.groups == 1 ? "biggest first" : ""
    }

    @ViewBuilder
    func line(_ l: InsideLine, _ r: InsideRules) -> some View {
        switch l {
        case .head(let g): InsideHead(text: r.heading(g), warn: g == 1 && (!r.whole || cat.sessions), link: linkText(g, r)) { tapGroup(g) }
        case .row(let e): InsideRow(e: e, text: InsideText.of(e, r), opened: e.opened, tick: { tap(e) }, open: { if model.settled { model.unfold(e) } })
        case .foot(let e): InsideFoot(e: e, left: (e.kids?.count ?? 0) - e.shown, all: e.all) { model.showAll(in: e) }
        case .tail(let g, let n, let size): InsideTail(count: n, rest: tailText(g, size, r), opened: model.opened.contains(g)) { model.showAll(g) }
        case .note(let t): Text(t).font(Theme.sans(11.5)).foregroundColor(Theme.soft).padding(.vertical, 9).padding(.leading, 30)
        }
    }

    // "Tick these 4 · 20.8 GB": exactly what it ticks, never what's in use
    func linkText(_ g: Int, _ r: InsideRules) -> String? {
        if g == 2 { return "Tick these" }
        if g != 1 || !cat.sessions { return nil }
        let mine: [InsideEntry] = r.free(model.inGroup(1)).filter { $0.m.size > 0 }
        if mine.isEmpty { return nil }
        if mine.allSatisfy({ r.on($0) }) { return "Untick these" }
        return "Tick these \(mine.count)  ·  " + Engine.fmt(mine.reduce(Int64(0)) { $0 + $1.m.size })
    }
    func tapGroup(_ g: Int) {
        guard model.settled, let r = model.rules, let i = state.cats.firstIndex(where: { $0.id == cat.id }) else { return }
        if g == 2 { Custom.release(model.inGroup(2).map { $0.path }) }
        else {
            let mine: [InsideEntry] = r.free(model.inGroup(1)).filter { $0.m.size > 0 }
            let all: Bool = mine.allSatisfy { r.on($0) }
            var p: Set<String> = state.cats[i].picks
            for e in mine {
                p = p.filter { !$0.hasPrefix(e.path + "/") }
                if all { p.remove(e.path) } else { p.insert(e.path) }
            }
            state.cats[i].picks = p
        }
        state.picksChanged(cat.id)
        model.update(state.cats[i])
    }

    func tailText(_ g: Int, _ size: Int64, _ r: InsideRules) -> String {
        let s: String = size < 1024 ? "under 1 KB" : Engine.fmt(size)
        if !r.whole || (g == 1 && cat.sessions) { return "  ·  " + s + " together" }
        return "  ·  " + s + (g == 0 ? ", also cleaned" : ", also staying")
    }

    // A row's box
    func tap(_ e: InsideEntry) {
        guard model.settled, !e.m.busy, let r = model.rules, let i = state.cats.firstIndex(where: { $0.id == cat.id }) else { return }
        if r.skip.contains(e.path) {   // you kept it: a click stops keeping it, and never picks it in the same go
            if r.byHand(e) && r.inheritedPick(e.path) {   // its folder is ticked: once let go, it must not go with the folder unasked
                guard r.leavable(e) else { return }
                state.cats[i].picks = r.leave(e)
            }
            Custom.setSkipped(e.path, false)
        } else if r.canLeave(e) {
            state.cats[i].picks = r.leave(e)
        } else if r.locked(e) || (!r.byHand(e) && r.ageOf(e) == 0) {
            return   // the folder around it, or the age, decides
        } else if !r.byHand(e) {   // unticking in a ticked item: always keep it
            Custom.setSkipped(e.path, true)
        } else {
            var p: Set<String> = state.cats[i].picks
            if p.contains(e.path) { p.remove(e.path) }
            else { p = p.filter { !$0.hasPrefix(e.path + "/") }; p.insert(e.path) }   // now covered by the folder
            state.cats[i].picks = p
        }
        state.picksChanged(cat.id)
        model.update(state.cats[i])
    }
}

struct InsideHead: View {
    let text: String
    let warn: Bool
    var link: String? = nil
    var tap: () -> Void = {}
    var body: some View {
        HStack(spacing: 12) {
            Text(text).font(Theme.semi(11.5)).foregroundColor(warn ? Theme.orangeDeep : Theme.muted).lineLimit(1)
            Spacer(minLength: 0)
            if let l = link { LinkKey(text: l, size: 11.5, action: tap).fixedSize() }
        }
            .padding(.top, 10).padding(.bottom, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(Rectangle().fill(Theme.line).frame(height: 1), alignment: .bottom)
    }
}

struct InsideRow: View {
    let e: InsideEntry
    let text: InsideText
    let opened: Bool
    let tick: () -> Void
    let open: () -> Void
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Button(action: tick) { Check(on: text.on, partial: text.part, locked: text.locked).contentShape(Rectangle()) }.buttonStyle(.plain)
                .opacity(text.boxed ? 1 : 0).disabled(!text.boxed)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(text.title).font(Theme.semi(12.5)).foregroundColor(text.dim ? Theme.soft : Theme.ink).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(text.size).font(Theme.semi(12)).foregroundColor(text.dim ? Theme.soft : Theme.ink).fixedSize()
                }
                Text(text.sub).font(Theme.sans(11)).foregroundColor(text.warn ? Theme.orangeDeep : Theme.soft).lineLimit(1)
            }
            Chevron(color: e.dir ? Theme.soft : Color.clear).rotationEffect(.degrees(opened ? 90 : 0))
        }
        .padding(.leading, InsideText.indent(e.depth))
        .frame(height: 43)
        .overlay(Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, 29 + InsideText.indent(e.depth)), alignment: .bottom)
        .contentShape(Rectangle())
        .onTapGesture { if e.dir { open() } }
        .help(e.path)
    }
}

struct InsideFoot: View {
    let e: InsideEntry
    let left: Int
    let all: Bool
    let more: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            if e.kids?.isEmpty ?? true {
                Text("Nothing in it to clean").font(Theme.sans(11.5)).foregroundColor(Theme.soft)
            } else if left > 0 && all {
                Text("+ \(left) smaller").font(Theme.sans(11.5)).foregroundColor(Theme.soft)
            } else if left > 0 {
                LinkKey(text: "Show the other \(left)", size: 11.5, action: more)
            }
            Spacer(minLength: 8)
            LinkKey(text: "Open in Finder", size: 11.5) { NSWorkspace.shared.open(URL(fileURLWithPath: e.path)) }
        }
        .padding(.leading, 29 + InsideText.indent(e.depth + 1)).frame(height: 32)
        .overlay(Rectangle().fill(Theme.line).frame(height: 1), alignment: .bottom)
    }
}

struct InsideTail: View {
    let count: Int
    let rest: String
    let opened: Bool
    let more: () -> Void
    var body: some View {
        HStack(spacing: 0) {
            if opened { Text("+ \(count) smaller").font(Theme.sans(11.5)).foregroundColor(Theme.soft) }
            else { LinkKey(text: "Show the other \(count)", size: 11.5, action: more) }
            Text(rest).font(Theme.sans(11.5)).foregroundColor(Theme.soft).lineLimit(1)
        }
        .padding(.leading, 29).frame(height: 32)
    }
}

// Old AI chats by name, in piles sorted by what you'd lose.
// What is newer than the item's age sits in piles of its own, never ticked for you; a chat in use can't be ticked.
struct Heap: Hashable {
    let pile: Pile
    let fresh: Bool
    var token: String { Chats.token(pile, fresh: fresh) }
    func has(_ r: ChatRow) -> Bool { r.pile == pile && r.fresh == fresh }
}

final class PileModel: ObservableObject {
    @Published private(set) var rows: [ChatRow]?
    @Published private(set) var live = 0
    @Published var open: Set<Heap> = [Heap(pile: .chats, fresh: false), Heap(pile: .chats, fresh: true)]   // the names are what needs checking, so they're in view
    @Published var all: Set<Heap> = []
    private(set) var order: [Heap] = []         // the old ones, then the recent ones; sorted when the panel opens, never while you're in it
    private(set) var keptFirst = Set<String>()
    private var token = 0
    static let most = 300

    func read(_ cat: Cat) {
        token += 1
        let my: Int = token
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let stop: () -> Bool = { [weak self] in self?.token != my }
            let got = Chats.read(cat, stop: stop)
            if stop() { return }
            let codex: [String: String] = Chats.codexNames()
            // the chats themselves first, since theirs are the names you check
            guard let first = PileModel.names(got.rows, [.chats], codex, stop) else { return }
            DispatchQueue.main.async {
                guard let self = self, self.token == my else { return }
                PileModel.set(first)
                if self.order.isEmpty {
                    let skip: [String] = Custom.skip
                    self.keptFirst = Set(got.rows.compactMap { $0.path }.filter { Custom.isSkipped($0, skip) })
                    for fresh in [false, true] {
                        let heaps: [Heap] = Pile.allCases.map { Heap(pile: $0, fresh: fresh) }
                        self.order += heaps.sorted { PileModel.sum(got.rows, $0) > PileModel.sum(got.rows, $1) }
                    }
                }
                self.live = got.live
                self.rows = got.rows
            }
            guard let rest = PileModel.names(got.rows, [.helpers, .extras], codex, stop) else { return }
            DispatchQueue.main.async {
                guard let self = self, self.token == my else { return }
                PileModel.set(rest)
                self.objectWillChange.send()
            }
        }
    }
    func close() { token += 1 }

    static func sum(_ rows: [ChatRow], _ h: Heap) -> Int64 { rows.filter { h.has($0) }.reduce(Int64(0)) { $0 + $1.old } }
    private static func names(_ rows: [ChatRow], _ piles: [Pile], _ codex: [String: String], _ stop: () -> Bool) -> [(ChatRow, String, String)]? {
        var out: [(ChatRow, String, String)] = []
        for p in piles {
            for r in rows.filter({ $0.pile == p && !$0.fresh }).prefix(most) + rows.filter({ $0.pile == p && $0.fresh }).prefix(most) {
                if stop() { return nil }
                let n = Chats.nameOf(r, codex: codex)
                out.append((r, n.title, n.place))
            }
        }
        return out
    }
    private static func set(_ named: [(ChatRow, String, String)]) {
        for (r, title, place) in named { r.title = title; r.place = place }
    }

    // biggest first; the ones you had kept come after the rest
    func list(_ h: Heap) -> [ChatRow] {
        let mine: [ChatRow] = (rows ?? []).filter { h.has($0) }
        func early(_ r: ChatRow) -> Bool { !keptFirst.contains(r.path ?? "") }
        return mine.filter { early($0) } + mine.filter { !early($0) }
    }
}

struct PileList: View {
    @EnvironmentObject var state: AppState
    let cat: Cat
    @StateObject private var model = PileModel()
    @State private var skip: [String] = []

    var body: some View {
        let heaps: [Heap] = model.order.filter { !model.list($0).isEmpty }
        let piles: [Heap] = heaps.filter { !$0.fresh }
        let recent: [Heap] = heaps.filter { $0.fresh }
        VStack(alignment: .leading, spacing: 0) {
            ListBar(cat: cat, text: barText, hint: !cat.included && piles.count > 1 ? "biggest first" : "")
            if model.rows == nil {
                note("Reading your chats' names\u{2026}")
            } else {
                ForEach(piles, id: \.self) { p in pile(p) }
                if piles.isEmpty { note(cat.ageMinutes > 0 ? "No chat here is older than " + Engine.fmtAge(cat.ageMinutes) + "." : "Nothing here to clean.") }
                if !recent.isEmpty {
                    InsideHead(text: "Used in the last " + Engine.fmtAge(max(cat.ageMinutes, 60)) + ". Tick only what you're done with", warn: true).padding(.top, 8)
                    ForEach(recent, id: \.self) { p in pile(p) }
                }
            }
        }
        .padding(.bottom, 12)
        .onAppear { skip = Custom.skip; model.read(cat) }
        .onDisappear { model.close() }
        .onChange(of: cat.ageMinutes) { _ in model.read(current) }
        .onChange(of: state.cleanDone) { done in if done { model.read(current) } }
    }

    var current: Cat { state.cats.first { $0.id == cat.id } ?? cat }
    var barText: String {
        if cat.checked && !cat.plus { return "Untick what should always stay" }
        if cat.picks.isEmpty { return "Tick what to delete" }
        return cat.pickBytes < 0 ? "Measuring\u{2026}" : Engine.fmt(cat.pickBytes) + " ticked"
    }
    func note(_ t: String) -> some View {
        Text(t).font(Theme.sans(11.5)).foregroundColor(Theme.soft).padding(.vertical, 8)
    }

    func isKept(_ r: ChatRow) -> Bool { r.path.map { Custom.isSkipped($0, skip) } ?? false }
    func pileOn(_ h: Heap) -> Bool { (cat.checked && !h.fresh) || cat.picks.contains(h.token) }
    func rowOn(_ r: ChatRow) -> Bool {
        !isKept(r) && !r.busy && (pileOn(Heap(pile: r.pile, fresh: r.fresh)) || (r.pick.map { cat.picks.contains($0) } ?? false))
    }

    @ViewBuilder
    func pile(_ p: Heap) -> some View {
        let mine: [ChatRow] = model.list(p)
        let going: [ChatRow] = mine.filter { !isKept($0) && !$0.busy }
        let kept: [ChatRow] = mine.filter { isKept($0) && !$0.busy }
        let busy: Int = mine.filter { $0.busy }.count
        let isOn: Bool = pileOn(p)
        let part: Bool = isOn ? !kept.isEmpty : mine.contains { rowOn($0) }
        PileHead(heap: p, count: going.count, busy: busy, size: PileModel.sum(going, p), on: isOn && !part && !going.isEmpty, part: part && !going.isEmpty,
                 opened: model.open.contains(p), tick: { tapPile(p) }, fold: { fold(p) })
        if model.open.contains(p) {
            let full: Bool = model.all.contains(p)
            let show: Int = min(mine.count, full ? PileModel.most : 5)
            ForEach(Array(mine.prefix(show))) { r in
                PileRow(title: r.title ?? "\u{2026}", sub: sub(r), size: Engine.fmt(r.old), on: rowOn(r), dim: isKept(r) || r.busy, box: hasBox(r)) { tapRow(r) }
            }
            if !kept.isEmpty && pileOn(p) {
                LinkKey(text: "Tick the \(kept.count) you unticked", size: 11.5) { release(kept) }.padding(.leading, 53).frame(height: 32)
            }
            if mine.count > show {
                if full { note("+ \(mine.count - show) smaller ones").padding(.leading, 53) }
                else { LinkKey(text: moreText(mine, show), size: 11.5) { model.all.insert(p) }.padding(.leading, 53).frame(height: 32) }
            }
        }
    }

    func release(_ rows: [ChatRow]) {
        Custom.release(rows.compactMap { $0.path })
        skip = Custom.skip
        state.picksChanged(cat.id)
    }
    func fold(_ p: Heap) { if model.open.contains(p) { model.open.remove(p) } else { model.open.insert(p) } }
    func moreText(_ mine: [ChatRow], _ show: Int) -> String {
        if mine.count > PileModel.most { return "Show the biggest \(PileModel.most)" }
        let held: Int = mine.dropFirst(show).filter { isKept($0) }.count
        return "Show all \(mine.count)" + (held > 0 ? ", with \(held) you unticked" : "")
    }
    // a folder around it is kept: that decides, so it has no box of its own
    func hasBox(_ r: ChatRow) -> Bool {
        guard let p = r.path, !r.busy else { return false }
        return !isKept(r) || skip.contains(p)
    }
    func sub(_ r: ChatRow) -> String {
        var s = ""
        if r.busy { s = "In use, stays  ·  " }
        else if isKept(r) { s = hasBox(r) ? "Unticked by you, stays  ·  " : "You unticked its whole folder  ·  " }
        return s + (r.place ?? "Claude Code") + "  ·  used " + FolderSummary.ago(r.used)
    }

    func tapPile(_ p: Heap) {
        guard let i = state.cats.firstIndex(where: { $0.id == cat.id }) else { return }
        let t: String = p.token
        if state.cats[i].checked && !p.fresh {   // the whole item was ticked: leave this pile out, keep the others
            state.cats[i].checked = false
            state.cats[i].picks.formUnion(model.order.filter { $0 != p && !$0.fresh && !model.list($0).isEmpty }.map { $0.token })
        } else if state.cats[i].picks.contains(t) {
            state.cats[i].picks.remove(t)
        } else {
            let own: Set<String> = Set(model.list(p).compactMap { $0.pick })
            state.cats[i].picks.subtract(own)
            state.cats[i].picks.insert(t)
        }
        state.picksChanged(cat.id)
    }

    func tapRow(_ r: ChatRow) {
        guard let path = r.path, let p = r.pick, hasBox(r), let i = state.cats.firstIndex(where: { $0.id == cat.id }) else { return }
        let heap = Heap(pile: r.pile, fresh: r.fresh)
        if isKept(r) || (pileOn(heap) && !r.fresh) {   // in a ticked pile, unticking one keeps it for good; ticking it again undoes that
            Custom.setSkipped(path, !isKept(r))
            skip = Custom.skip
        } else if pileOn(heap) {   // recent ones are ticked for this clean only: the others stay ticked, one by one
            state.cats[i].picks.remove(heap.token)
            state.cats[i].picks.formUnion(model.list(heap).filter { $0.id != r.id && hasBox($0) && !isKept($0) }.compactMap { $0.pick })
        } else if state.cats[i].picks.contains(p) {
            state.cats[i].picks.remove(p)
        } else {
            state.cats[i].picks.insert(p)
        }
        state.picksChanged(cat.id)
    }
}

struct PileHead: View {
    let heap: Heap
    let count: Int
    let busy: Int
    let size: Int64
    let on: Bool
    let part: Bool
    let opened: Bool
    let tick: () -> Void
    let fold: () -> Void
    var name: String {
        switch heap.pile {
        case .helpers: return "Logs AI helpers made while working"
        case .extras: return "Undo history and saved results"
        case .chats: return "\(count) " + (heap.fresh ? "recent" : "old") + " chat" + (count == 1 ? "" : "s")
        }
    }
    var lose: String {
        switch heap.pile {
        case .helpers: return "Your chats stay. You'll hardly ever need these."
        case .extras: return heap.fresh ? "You can't undo AI's recent edits any more." : "Your chats stay. You lose undo for old AI edits."
        case .chats: return heap.fresh && busy > 0 ? "To the Trash. \(busy) more in use, stay" + (busy == 1 ? "s." : ".") : "They go to the Trash until you empty it."
        }
    }
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Button(action: tick) { Check(on: on, partial: part).contentShape(Rectangle()) }.buttonStyle(.plain)
                .opacity(count > 0 ? 1 : 0).disabled(count == 0)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(Theme.semi(13.5)).foregroundColor(Theme.ink).lineLimit(1)
                Text(lose).font(Theme.sans(11)).foregroundColor(heap.pile == .chats ? Theme.orangeDeep : Theme.soft).lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(Engine.fmt(size)).font(Theme.semi(13.5)).foregroundColor(Theme.ink).fixedSize()
            Chevron(color: Theme.soft).rotationEffect(.degrees(opened ? 90 : 0))
        }
        .frame(height: 48)
        .overlay(Rectangle().fill(Theme.line).frame(height: 1), alignment: .bottom)
        .contentShape(Rectangle())
        .onTapGesture { fold() }
    }
}

struct PileRow: View {
    let title: String
    let sub: String
    let size: String
    let on: Bool
    let dim: Bool
    let box: Bool
    let tick: () -> Void
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Button(action: tick) { Check(on: on).contentShape(Rectangle()) }.buttonStyle(.plain).opacity(box ? 1 : 0).disabled(!box)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(title).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(size).fixedSize()
                }
                .font(Theme.semi(12.5)).foregroundColor(dim ? Theme.soft : Theme.ink)
                Text(sub).font(Theme.sans(11)).foregroundColor(Theme.soft).lineLimit(1)
            }
        }
        .padding(.leading, 29).frame(height: 43)
        .overlay(Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, 29), alignment: .bottom)
        .contentShape(Rectangle())
        .onTapGesture { if box { tick() } }
    }
}

// What's in the Trash: to look at. What the last clean put there can go back, or go for good, in one click.
struct BinList: View {
    @EnvironmentObject var state: AppState
    let dir: String
    @State private var items: [BinItem] = []
    @State private var ready = false
    @State private var denied = false
    @State private var all = false
    @State private var asking = false

    var body: some View {
        let show: Int = all ? min(items.count, 300) : items.count <= 14 ? items.count : 12
        let left: ArraySlice<BinItem> = items.dropFirst(show)
        let rest: String = Engine.fmt(left.reduce(Int64(0)) { $0 + $1.size })
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("What's in it").font(Theme.bold(13)).foregroundColor(Theme.ink)
                Text(items.count > 1 ? "biggest first" : "").font(Theme.sans(11)).foregroundColor(Theme.soft)
                Spacer(minLength: 4)
                LinkKey(text: "Open to restore") { NSWorkspace.shared.open(URL(fileURLWithPath: dir)) }
            }
            .padding(.vertical, 7)
            .overlay(Rectangle().fill(Theme.line).frame(height: 1), alignment: .bottom)
            if let b = state.lastBin { last(b) } else if !state.binSaid.isEmpty { note(state.binSaid + ".") }
            if !ready { note("looking inside\u{2026}") }
            else if denied { note("macOS won't let Space Hunter look inside. To allow it, turn on Full Disk Access for Space Hunter in your Mac's privacy settings.") }
            else if items.isEmpty { note("Your Trash is empty.") }
            ForEach(Array(items.prefix(show))) { i in BinRow(item: i) }
            if !left.isEmpty && all { note("+ \(left.count) more, \(rest)") }
            else if !left.isEmpty { LinkKey(text: "Show the other \(left.count), \(rest)", size: 11.5) { all = true }.frame(height: 32) }
        }
        .padding(.bottom, 12)
        .onAppear { load() }
        .onChange(of: state.cleanDone) { done in if done { load() } }
        .onChange(of: state.binBusy) { busy in if !busy { load() } }
        .sheet(isPresented: $asking) { OnlyTheseSheet(shown: $asking).environmentObject(state) }
    }

    func last(_ b: LastBin) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("From your last clean, \(BinList.day(b.when))  ·  \(Engine.fmt(b.bytes))").font(Theme.semi(12.5)).foregroundColor(Theme.ink).lineLimit(1)
            if state.binBusy { Text(state.binBack ? "Putting it back\u{2026}" : "Emptying\u{2026}").font(Theme.sans(12)).foregroundColor(Theme.muted) }
            else {
                HStack(spacing: 18) {
                    LinkKey(text: "Put it back") { state.putBack() }
                    LinkKey(text: "Empty only this") { asking = true }
                }
            }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(Rectangle().fill(Theme.line).frame(height: 1), alignment: .bottom)
    }
    static func day(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "d MMM"
        return f.string(from: d)
    }

    func note(_ t: String) -> some View {
        Text(t).font(Theme.sans(11.5)).foregroundColor(Theme.soft).fixedSize(horizontal: false, vertical: true).padding(.vertical, 9)
    }

    func load() {
        let d: String = dir
        DispatchQueue.global(qos: .userInitiated).async {
            let got: [BinItem]? = Bin.read(d)
            DispatchQueue.main.async { items = got ?? []; denied = got == nil; ready = true }
        }
    }
}

struct BinRow: View {
    let item: BinItem
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(item.size < 1024 ? "under 1 KB" : Engine.fmt(item.size)).fixedSize()
            }
            .font(Theme.semi(12.5)).foregroundColor(Theme.ink)
            Text(sub).font(Theme.sans(11)).foregroundColor(Theme.soft).lineLimit(1)
        }
        .frame(height: 43)
        .overlay(Rectangle().fill(Theme.line).frame(height: 1), alignment: .bottom)
    }
    var sub: String {
        var s: [String] = item.dir ? ["Folder"] : []
        if let d = item.added { s.append((item.dir ? "deleted " : "Deleted ") + FolderSummary.ago(d)) }
        return s.joined(separator: "  ·  ")
    }
}

// Progress while measuring: a filling bar when the total is known, a moving block when it isn't.
struct ScanBar: View {
    let done: Int64
    let target: Int64
    @State private var start = Date()
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Rectangle().fill(Theme.track)
                if target > 0 {
                    Rectangle().fill(Theme.orange).frame(width: g.size.width * min(1, CGFloat(Double(done) / Double(target))))
                } else {
                    // 150 pt a second by the clock, wrapped round the track and the block's own width
                    Ticker { now in
                        let block = g.size.width * 0.22
                        let span = Double(max(1, g.size.width + block))
                        let x = (max(0, now.timeIntervalSince(start)) * 150).truncatingRemainder(dividingBy: span)
                        Rectangle().fill(Theme.orange)
                            .frame(width: block)
                            .offset(x: CGFloat(x) - block)
                    }
                }
            }
            .clipped()
        }
    }
}

struct FolderRow: View {
    @EnvironmentObject var state: AppState
    let node: FolderNode
    let parentSize: Int64
    let isAdded: Bool
    let open: () -> Void
    let add: () -> Void
    var body: some View {
        let cov = Engine.coverage(node.path, state.cats)
        let refusal = Engine.canAdd(node.path)
        let sub: String = {
            if let name = cov.0 { return (cov.1 ? "Cleaned by: " : "Has cleanup items: ") + name }
            if let r = refusal, !isAdded { return Engine.calm(r) + "  ·  \(node.files) file" + (node.files == 1 ? "" : "s") }
            return "\(node.files) file" + (node.files == 1 ? "" : "s")
        }()
        let frac = Double(node.size) / Double(parentSize)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(node.name).font(Theme.semi(14)).foregroundColor(Theme.ink).lineLimit(1)
                Text(sub).font(Theme.sans(11.5)).foregroundColor(Theme.soft).lineLimit(1)
            }
            .frame(width: 250, alignment: .leading)
            if isAdded || cov.1 {
                Text(isAdded ? "ADDED" : "ALREADY INCLUDED").font(Theme.semi(11)).foregroundColor(Theme.screenInk)
                    .frame(width: 180, height: 26).background(RoundedRectangle(cornerRadius: 4).fill(Theme.screen))
            } else if refusal == nil {
                Button("+ Add to list") { add() }.buttonStyle(KeyStyle()).frame(width: 200, alignment: .leading)
            } else {
                Spacer().frame(width: 180)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Theme.line)
                    Rectangle().fill(Theme.ink).frame(width: max(2, g.size.width * CGFloat(frac)))
                }
            }.frame(height: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(Engine.fmt(node.size)).font(Theme.semi(14))
                Text(frac < 0.01 ? "<1%" : String(format: "%.0f%%", 100.0 * frac)).font(Theme.sans(11)).foregroundColor(Theme.soft)
            }.frame(width: 90, alignment: .trailing)
            Chevron(color: node.kids.isEmpty ? Color.clear : Theme.soft)
        }
        .padding(.horizontal, 12).frame(height: 52)
        .overlay(Rectangle().fill(Theme.line).frame(height: 1), alignment: .bottom)
        .contentShape(Rectangle())
        .onTapGesture { open() }
    }
}


// The block chart: each folder is a block sized by its share of the folder you're in; at the top of a disk, free
// space is a hatched block. An orange corner: part of it is already a cleanup item. Click a block to go in.
struct TreeMap: View {
    @EnvironmentObject var state: AppState
    let node: FolderNode
    let free: Int64
    let added: Set<String>
    let open: (FolderNode) -> Void
    @State private var hover: Int? = nil

    struct Block { let node: FolderNode?; let name: String; let size: Int64; let free: Bool; let marked: Bool; let rest: Bool; var rect: CGRect = .zero }

    // the blocks in size order (the order doesn't depend on the space they're drawn in)
    func blocks() -> [Block] {
        var all: [Block] = node.kids.filter { $0.size > 0 }.map { k in
            Block(node: k, name: k.name, size: k.size, free: false,
                  marked: added.contains(k.path) || Custom.all.contains(k.path) || Engine.coverage(k.path, state.cats).0 != nil, rest: false)
        }
        if node.ownSize > 0 { all.append(Block(node: nil, name: "Files here", size: node.ownSize, free: false, marked: false, rest: false)) }
        let total = all.reduce(Int64(0)) { $0 + $1.size } + free
        guard total > 0 else { return [] }
        all.sort { $0.size > $1.size }
        // tiny folders become one "smaller" block, so every block stays big enough to point at
        var keep: [Block] = [], rest: [Block] = []
        for b in all { if Double(b.size) >= Double(total) * 0.012 && keep.count < 24 { keep.append(b) } else { rest.append(b) } }
        if !rest.isEmpty {
            keep.append(Block(node: nil, name: "\(rest.count) smaller", size: rest.reduce(Int64(0)) { $0 + $1.size }, free: false, marked: rest.contains { $0.marked }, rest: true))
            keep.sort { $0.size > $1.size }
        }
        if free > 0 { keep.append(Block(node: nil, name: "Free space", size: free, free: true, marked: false, rest: false)) }   // always last: the empty end of the disk
        return keep
    }

    // squarified layout: blocks as close to square as the space allows
    func layout(_ size: CGSize) -> [Block] {
        var keep = blocks()
        guard !keep.isEmpty, size.width > 40, size.height > 30 else { return [] }
        let scale = Double(size.width * size.height) / Double(keep.reduce(Int64(0)) { $0 + $1.size })
        var rect = CGRect(origin: .zero, size: size), i = 0
        func worst(_ row: [Double], _ side: Double) -> Double {
            let s = row.reduce(0, +), mx = row.max() ?? 0, mn = row.min() ?? 1
            return max(side * side * mx / (s * s), s * s / (side * side * mn))
        }
        while i < keep.count {
            let side = Double(min(rect.width, rect.height)); if side <= 0 { break }
            var row: [Double] = [], prev = Double.greatestFiniteMagnitude; let start = i
            while i < keep.count {
                row.append(Double(keep[i].size) * scale)
                let w = worst(row, side)
                if row.count > 1 && w > prev { row.removeLast(); break }
                prev = w; i += 1
            }
            let sum = row.reduce(0, +)
            if rect.width >= rect.height {
                let cw = CGFloat(sum / Double(rect.height)); var y = rect.minY
                for k in 0..<row.count { let h = CGFloat(row[k]) / cw; keep[start + k].rect = CGRect(x: rect.minX, y: y, width: cw, height: h); y += h }
                rect = CGRect(x: rect.minX + cw, y: rect.minY, width: rect.width - cw, height: rect.height)
            } else {
                let rh = CGFloat(sum / Double(rect.width)); var x = rect.minX
                for k in 0..<row.count { let w = CGFloat(row[k]) / rh; keep[start + k].rect = CGRect(x: x, y: rect.minY, width: w, height: rh); x += w }
                rect = CGRect(x: rect.minX, y: rect.minY + rh, width: rect.width, height: rect.height - rh)
            }
        }
        return keep
    }

    var caption: String {
        let bs = blocks()
        if let h = hover, h < bs.count {
            let b = bs[h]
            return b.name + "  ·  " + Engine.fmt(b.size) + (b.marked ? "  ·  part of it is already a cleanup item" : "") + (!(b.node?.kids.isEmpty ?? true) ? "  ·  click to go inside" : "")
        }
        return "Click a block to go inside it  ·  orange corner: part of it is already a cleanup item" + (free > 0 ? "  ·  dashed outline: free space" : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { g in
                let bs = layout(g.size)
                ZStack(alignment: .topLeading) {
                    ForEach(bs.indices, id: \.self) { i in
                        let b = bs[i]
                        let r = b.rect.insetBy(dx: 1.5, dy: 1.5)
                        let canOpen = !(b.node?.kids.isEmpty ?? true)
                        let hot = hover == i && canOpen
                        ZStack(alignment: .topLeading) {
                            if b.free { Rectangle().strokeBorder(Theme.soft, style: StrokeStyle(lineWidth: 1, dash: [3, 3])) }   // plain: free space has nothing in it
                            else { Rectangle().fill(hot ? Theme.screen : b.rest ? Theme.hover : Theme.key) }
                            if r.width >= 46 && r.height >= 34 {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(b.name).font(Theme.semi(12)).foregroundColor(b.free ? Theme.muted : hot ? Theme.screenInk : Theme.ink).lineLimit(1)
                                    Text(Engine.fmt(b.size)).font(Theme.sans(11)).foregroundColor(hot ? Theme.screenMuted : Theme.soft).lineLimit(1)
                                }.padding(.horizontal, 8).padding(.vertical, 6).padding(.trailing, b.marked ? 8 : 0)
                            }
                            if b.marked {
                                let c = min(14, min(r.width, r.height) / 2)
                                Path { p in p.move(to: CGPoint(x: r.width - c, y: 0)); p.addLine(to: CGPoint(x: r.width, y: 0)); p.addLine(to: CGPoint(x: r.width, y: c)); p.closeSubpath() }
                                    .fill(Theme.orange)
                            }
                        }
                        .frame(width: max(0, r.width), height: max(0, r.height)).clipped()
                        .contentShape(Rectangle())
                        .onHover { h in if h { hover = i } else if hover == i { hover = nil } }
                        .onTapGesture { if canOpen, let n = b.node { open(n) } }
                        .offset(x: r.minX, y: r.minY)
                    }
                }
            }
            Text(caption).font(Theme.sans(11.5)).foregroundColor(Theme.muted).lineLimit(1)
        }
    }
}


// A folder you added: what's actually in it, in plain words (worked out here; nothing is sent anywhere).
struct FolderAbout: View {
    let root: String
    @State private var text = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("What is it?").font(Theme.semi(12)).foregroundColor(Theme.muted).padding(.top, 4)
            Text(text.isEmpty ? "Looking inside \((root as NSString).lastPathComponent)…" : text)
                .font(Theme.sans(13)).foregroundColor(Theme.ink).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 8)
        .onAppear { load() }
        .onChange(of: root) { _ in text = ""; load() }
    }
    func load() {
        let r = root
        DispatchQueue.global(qos: .userInitiated).async {
            let d = FolderSummary.describe(r)
            DispatchQueue.main.async { if r == root { text = d } }
        }
    }
}

enum FolderSummary {
    static let kinds: [(String, [String])] = [
        ("videos", ["mp4", "mov", "mkv", "avi", "wmv", "webm", "m4v", "mts"]),
        ("photos and images", ["jpg", "jpeg", "png", "gif", "heic", "webp", "bmp", "tif", "tiff", "raw", "cr2", "nef", "arw", "dng", "psd", "svg"]),
        ("music and audio", ["mp3", "wav", "flac", "aac", "m4a", "ogg", "aiff"]),
        ("documents", ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "md", "odt", "csv", "rtf", "pages", "key", "numbers"]),
        ("3D and CAD files", ["stl", "3mf", "obj", "fbx", "blend", "step", "stp", "iges", "igs", "sldprt", "sldasm", "slddrw", "dwg", "dxf", "f3d", "gcode"]),
        ("archives and installers", ["zip", "rar", "7z", "tar", "gz", "iso", "dmg", "pkg", "exe", "msi", "deb", "appimage"]),
        ("code", ["swift", "js", "ts", "tsx", "jsx", "py", "java", "c", "cpp", "h", "go", "rs", "kt", "html", "css", "json", "ipynb", "m", "cs"]),
    ]

    static let kindOf: [String: String] = {
        var k: [String: String] = [:]
        for (name, exts) in kinds { for e in exts { k[e] = name } }
        return k
    }()

    // What a folder holds, in a few words: "Mostly images and code"
    struct Tally {
        private var bytes: [String: Int64] = [:]
        private var total: Int64 = 0
        private var project = false
        static let short: [String: String] = ["photos and images": "images", "music and audio": "audio", "archives and installers": "installers or zips"]

        mutating func add(_ name: String, _ size: Int64, near: Bool) {
            let ext: String = (name as NSString).pathExtension.lowercased()
            let k: String = FolderSummary.kindOf[ext] ?? ""
            bytes[k, default: 0] += size
            total += size
            if near && (["package.json", "Cargo.toml", "pyproject.toml"].contains(name) || ext == "sln") { project = true }
        }

        func say() -> String? {
            if bytes.isEmpty { return nil }
            let words: String = mix()
            if !project { return words }
            return words == "code" ? "code project" : "code project, " + words
        }
        private func mix() -> String {
            func share(_ b: Int64) -> Int64 { b * 100 / max(1, total) }
            var top: [(name: String, part: Int64)] = []
            for (k, b) in bytes where !k.isEmpty && share(b) >= 15 { top.append((name: Tally.short[k] ?? k, part: share(b))) }
            top.sort { $0.part > $1.part }
            guard let first = top.first else { return bytes.count == 1 && bytes[""] != nil ? "other files" : "mixed files" }
            if first.part >= 85 { return first.name }
            if top.count > 1 && first.part + top[1].part >= 85 { return first.name + " and " + top[1].name }
            return first.part > 50 ? "mostly " + first.name : first.name + " and other files"
        }
    }

    static func describe(_ root: String) -> String {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: root, isDirectory: &isDir), !isDir.boolValue {
            let a = try? FileManager.default.attributesOfItem(atPath: root)
            let size = (a?[.size] as? NSNumber)?.int64Value ?? 0, t = (a?[.modificationDate] as? Date) ?? .distantPast
            let e = (root as NSString).pathExtension.uppercased()
            return "A single file: " + (e.isEmpty ? "" : "a \(e) file of ") + Engine.fmt(size) + ", last changed " + ago(t) + "."
        }
        var bytes: [String: Int64] = [:], files: [String: Int64] = [:]
        var total: Int64 = 0, count: Int64 = 0, old30: Int64 = 0, old365: Int64 = 0
        var newest = Date.distantPast
        var signs: [String] = []
        let kept = Keep.all + Keep.builtIn + Custom.skip
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey, .addedToDirectoryDateKey]
        guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) else { return "" }
        func sign(_ s: String) { if !signs.contains(s) { signs.append(s) } }
        for case let url as URL in e {
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if v.isSymbolicLink == true { continue }
            if Keep.isKept(url.path, kept) { if v.isDirectory == true { e.skipDescendants() }; continue }
            if v.isDirectory == true {
                switch url.lastPathComponent.lowercased() {
                case ".git": sign("a code project (its history is in a .git folder)")
                case "node_modules": sign("JavaScript packages (node_modules) that reinstall with npm install")
                case "cache", "caches", ".cache": sign("cache folders that apps rebuild")
                case "venv", ".venv": sign("a Python environment (venv) that can be recreated")
                case "build", "dist", "target", "deriveddata": sign("build output that is made again on the next build")
                default: break
                }
                continue
            }
            guard v.isRegularFile == true else { continue }
            let len = Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0), t = Engine.ageDate(v)
            let k = kindOf[url.pathExtension.lowercased()] ?? "other files"
            bytes[k, default: 0] += len; files[k, default: 0] += 1
            total += len; count += 1
            if t > newest { newest = t }
            let days = Date().timeIntervalSince(t) / 86400
            if days > 30 { old30 += len }; if days > 365 { old365 += len }
            if count >= 400_000 { break }
        }
        if count == 0 { return "It's empty right now." }
        var s = "\(Engine.fmt(total)) in \(count) files" + (count >= 400_000 ? " (counted the first 400,000)" : "") + ". "
        let top = bytes.sorted { $0.value > $1.value }.prefix(3)
        s += (top.first!.value * 100 / max(1, total) >= 60 ? "Mostly " : "Mainly ")
        s += top.map { "\($0.key) (\(Engine.fmt($0.value)), \(files[$0.key] ?? 0))" }.joined(separator: ", ") + ". "
        if newest > .distantPast { s += "Last changed " + ago(newest) + ". " }
        if old30 > 0 { s += "\(Engine.fmt(old30)) hasn't been touched for over a month" + (old365 > 0 ? ", \(Engine.fmt(old365)) for over a year" : "") + ". " }
        if !signs.isEmpty { s += "It has " + signs.joined(separator: "; ") + "." }
        return s.trimmingCharacters(in: .whitespaces)
    }

    static func ago(_ t: Date) -> String {
        let h = Date().timeIntervalSince(t) / 3600
        if h < 1 { return "within the last hour" }
        if h < 24 { return Int(h) == 1 ? "an hour ago" : "\(Int(h)) hours ago" }
        let d = h / 24
        if d < 2 { return "a day ago" }
        if d < 60 { return "\(Int(d)) days ago" }
        if d < 730 { return "\(Int(d / 30)) months ago" }
        return "\(Int(d / 365)) years ago"
    }
}


// The files directly in the open folder, one row each, under its folders (read only for this folder).
struct FileRows: View {
    @EnvironmentObject var state: AppState
    let path: String
    let parentSize: Int64
    @State private var tick = 0
    @State private var files: [(name: String, path: String, size: Int64)] = []
    var body: some View {
        Group {
            ForEach(Array(files.prefix(400).enumerated()), id: \.offset) { _, f in
                let frac = Double(f.size) / Double(parentSize)
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(f.name).font(Theme.semi(14)).foregroundColor(Theme.ink).lineLimit(1).truncationMode(.middle)
                        Text(kind(f.name)).font(Theme.sans(11.5)).foregroundColor(Theme.soft)
                    }
                    .frame(width: 250, alignment: .leading)
                    let isAdded = Custom.all.contains(f.path)
                    if isAdded {
                        Button("Added  ·  remove") { Custom.remove(f.path); tick += 1; state.reload() }.buttonStyle(KeyStyle(toggled: true)).frame(width: 180, alignment: .leading)
                    } else if Engine.canAdd(f.path) == nil {
                        Button("+ Add to list") { Custom.add(f.path); tick += 1; state.reload() }.buttonStyle(KeyStyle()).frame(width: 180, alignment: .leading)
                    } else {
                        Spacer().frame(width: 180)
                    }
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Theme.line)
                            Rectangle().fill(Theme.ink).frame(width: max(2, g.size.width * CGFloat(frac)))
                        }
                    }.frame(height: 8)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(Engine.fmt(f.size)).font(Theme.semi(14))
                        Text(frac < 0.01 ? "<1%" : String(format: "%.0f%%", 100.0 * frac)).font(Theme.sans(11)).foregroundColor(Theme.soft)
                    }.frame(width: 90, alignment: .trailing)
                    Chevron(color: .clear)
                }
                .padding(.horizontal, 12).frame(height: 52)
                .overlay(Rectangle().fill(Theme.line).frame(height: 1), alignment: .bottom)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f.path)]) }
            }
            if files.count > 400 {
                Text("+ \(files.count - 400) smaller files").font(Theme.sans(12)).foregroundColor(Theme.soft).padding(12)
            }
        }
        .id(tick)
        .onAppear { load() }
        .onChange(of: path) { _ in load() }
    }
    func kind(_ n: String) -> String { let e = (n as NSString).pathExtension.uppercased(); return e.isEmpty ? "file" : e + " file" }
    func load() {
        let p: String = path
        DispatchQueue.global(qos: .userInitiated).async {
            let found = FileRows.list(p)
            DispatchQueue.main.async { files = found }
        }
    }
    static func list(_ path: String) -> [(name: String, path: String, size: Int64)] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        let items = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: keys)) ?? []
        var out: [(name: String, path: String, size: Int64)] = []
        for u in items {
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, v.isSymbolicLink != true else { continue }
            out.append((name: u.lastPathComponent, path: u.path, size: Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0)))
        }
        return out.sorted { $0.size > $1.size }
    }
}

// MARK: - Test hooks (never used in normal runs)

enum TestRun {
    static func has(_ name: String) -> Bool { CommandLine.arguments.contains(name) }
    static func value(_ name: String) -> String? {
        let a: [String] = CommandLine.arguments
        guard a.contains("--test-run"), let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
        return a[i + 1]
    }
    static func number(_ name: String) -> Int? { value(name).flatMap { Int($0) } }

    // Made-up files for screenshots and for --test-logic, in a throwaway folder only.
    static func newHome() -> String {
        let tmp: String = Paths.plain(FileManager.default.temporaryDirectory.path)
        let dir: String = tmp + "/SpaceHunterTest-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir + "/tmp", withIntermediateDirectories: true)
        TestHome.dir = dir
        TestHome.changedDatesOnly = true
        return dir
    }

    static func put(_ path: String, _ size: Int, days: Double, text: String? = nil) {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: Paths.parent(path), withIntermediateDirectories: true)
        let big: Bool = text == nil && size > 1_048_576
        _ = fm.createFile(atPath: path, contents: text.map { Data($0.utf8) } ?? Data(repeating: 0x20, count: big ? 1 : size))
        if big {   // room set aside without writing it, so a big example costs no time
            let fd: Int32 = open(path, O_RDWR)
            if fd >= 0 {
                var room = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: Int32(F_PEOFPOSMODE), fst_offset: 0, fst_length: off_t(size), fst_bytesalloc: 0)
                _ = fcntl(fd, F_PREALLOCATE, &room)
                _ = ftruncate(fd, off_t(size))
                _ = close(fd)
            }
        }
        age(path, days)
    }
    static func age(_ path: String, _ days: Double) {
        let d = Date().addingTimeInterval(-days * 86400)
        try? FileManager.default.setAttributes([.creationDate: d, .modificationDate: d], ofItemAtPath: path)
    }

    // 120 numbered pictures, and the video made from them
    static func frames(_ dir: String, video: String?) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var d = Data([0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52, 0, 0, 7, 128, 0, 0, 4, 56, 8, 6, 0, 0])
        d.append(Data(repeating: 0x20, count: 200_000))
        for i in 1...120 {
            let p: String = dir + String(format: "/shot_%04d.png", i)
            _ = FileManager.default.createFile(atPath: p, contents: d)
            age(p, 9)
        }
        if let v = video { put(v, 400_000, days: 8) }
    }

    static let chatA = "11111111-1111-4111-8111-111111111111", chatB = "22222222-2222-4222-8222-222222222222"

    static func example() {
        let h: String = newHome()
        let mb = 1_048_576
        put(h + "/tmp/playwright-artifacts-x1/trace.zip", 60 * mb, days: 3)
        put(h + "/tmp/render/frame.png", 24 * mb, days: 2)
        put(h + "/tmp/render/new.png", 2 * mb, days: 0)
        put(h + "/tmp/invoice.pdf", 3 * mb, days: 9)
        for i in 1...12 { put(h + "/tmp/tmpab12cd\(i).tmp", i * mb / 2, days: 4) }
        put(h + "/Library/Caches/com.example.player/data.bin", 90 * mb, days: 1)
        put(h + "/.cache/huggingface/hub/models--example--small-model/blobs/weights.bin", 300 * mb, days: 40)
        let vm: String = h + "/Library/Application Support/Claude/vm_bundles/claudevm.bundle"
        put(vm + "/rootfs.img", 400 * mb, days: 30)
        put(vm + "/sessiondata.img", 80 * mb, days: 12)
        let p: String = h + "/.claude/projects/-Users-me-garden-planner"
        put(p + "/" + chatA + ".jsonl", 0, days: 40, text: "{\"cwd\":\"/Users/me/garden-planner\"}\n{\"customTitle\":\"Plan the garden beds\"}\n")
        put(p + "/" + chatB + ".jsonl", 0, days: 60, text: "{\"cwd\":\"/Users/me/garden-planner\"}\n{\"aiTitle\":\"Fix the watering timer\"}\n")
        put(p + "/" + chatA + "/subagents/agent-1.jsonl", 40 * mb, days: 40)
        put(p + "/" + chatB + "/tool-results/out.txt", 12 * mb, days: 60)
        for (i, name) in ["Name the seed packets", "Draw the irrigation plan"].enumerated() {   // newer than the age, and one in use
            let c: String = p + "/3333333\(i)-3333-4333-8333-333333333333"
            put(c + ".jsonl", 0, days: i == 0 ? 2 : 0, text: "{\"cwd\":\"/Users/me/garden-planner\"}\n{\"customTitle\":\"" + name + "\"}\n")
            put(c + "/subagents/agent-1.jsonl", (9 + i) * mb, days: i == 0 ? 2 : 0)
        }
        frames(h + "/Movies/garden film/frames/opening", video: h + "/Movies/garden film/opening.mp4")
        frames(h + "/Movies/balcony film/frames/take 2", video: nil)
        put(h + "/Library/Application Support/Claude/scratch-workspaces/one/two/scratch-2026-01-02-ab12/report/page.html", 5 * mb, days: 50)
        put(h + "/Downloads/old-installer.dmg", 120 * mb, days: 90)
        put(h + "/.Trash/holiday-video.mov", 210 * mb, days: 1)
        put(h + "/.Trash/old project/model.stl", 30 * mb, days: 6)
        age(h + "/.Trash/old project", 6)
        for f in ["/tmp/playwright-artifacts-x1", "/tmp/render"] { age(h + f, 3) }
    }
}

// --test-logic: checks the cleaning rules on made-up files in a throwaway folder, then removes that folder.
enum LogicTest {
    private static var failed = 0
    private static func check(_ ok: Bool, _ what: String) {
        print((ok ? "ok    " : "FAIL  ") + what)
        if !ok { failed += 1 }
    }
    private static func item(_ id: String, _ roots: [String], age: Int = 0) -> Cat {
        Cat(id: id, name: id, level: .review, kind: .contents, roots: roots.map { URL(fileURLWithPath: $0) },
            defaultAge: age, ageMinutes: age, lastAge: age, checked: true)
    }
    private static func exists(_ p: String) -> Bool { FileManager.default.fileExists(atPath: p) }
    private static func measured(_ c: Cat) -> Counter {
        let n = Counter()
        if c.partial { Engine.processPicks(c, delete: false, toTrash: false, cnt: n) } else { Engine.process(c, delete: false, toTrash: false, cnt: n) }
        return n
    }
    private static func clean(_ c: Cat) { Engine.process(c, delete: true, toTrash: false, cnt: Counter()) }

    static func run() -> Int32 {
        let h: String = TestRun.newHome()
        guard h.contains("/SpaceHunterTest-"), Paths.plain(Engine.home.path) == h else { print("FAIL  the test folder isn't in use"); return 1 }
        defer { try? FileManager.default.removeItem(atPath: h) }
        keeps(h); picks(h); temp(h); roots(h); disks(h); chats(h); moved(h); bin(h); fast(h)
        recent(h); held(h); frames(h); back(h); grew(h); amounts()
        print(failed == 0 ? "LOGIC OK" : "LOGIC FAILED: \(failed)")
        return failed == 0 ? 0 : 1
    }

    private static func keeps(_ h: String) {
        let d: String = h + "/Library/Caches/keeps"
        for f in ["a.bin", "b.bin", "c.bin", "in/d.bin", "in/e.bin"] { TestRun.put(d + "/" + f, 4096, days: 3) }
        Custom.setSkipped(d + "/a.bin", true)
        Keep.add(d + "/in")
        let sel: [Cat] = AppState.freeze([item("keeps", [d])])   // you confirm: what's kept now is kept for this clean
        Custom.setSkipped(d + "/a.bin", false)
        Keep.remove(d + "/in")
        Custom.setSkipped(d + "/b.bin", true)
        check(measured(sel[0]).files == 1, "kept files aren't counted")
        clean(sel[0])
        check(exists(d + "/a.bin"), "a file kept when you confirmed stays, though unkept since")
        check(exists(d + "/in/d.bin"), "a protected folder at the confirm stays, though unprotected since")
        check(exists(d + "/b.bin"), "a file kept after the confirm stays too")
        check(!exists(d + "/c.bin"), "the rest is cleaned")
        Custom.setSkipped(d + "/b.bin", false)
    }

    private static func picks(_ h: String) {
        let d: String = h + "/Library/Caches/picks"
        for f in ["x/1.bin", "x/2.bin", "x/3.bin", "y.bin"] { TestRun.put(d + "/" + f, 4096, days: 3) }
        var c: Cat = item("picks", [d])
        c.checked = false; c.picks = [d + "/x"]
        Custom.setSkipped(d + "/x/1.bin", true)
        check(measured(c).files == 2, "a kept file inside a ticked folder isn't counted")
        clean(c)
        check(exists(d + "/x/1.bin") && !exists(d + "/x/2.bin") && exists(d + "/y.bin"), "a ticked folder goes without the kept file, and nothing else goes")
        Custom.setSkipped(d + "/x/1.bin", false)

        TestRun.put(d + "/x/2.bin", 4096, days: 3)
        let up = InsideEntry(path: d + "/x", dir: true, depth: 0, up: nil)
        up.kids = InsideEntry.list(d + "/x", c, depth: 1, up: up)
        let rules = InsideRules(cat: c, roots: [d], skip: [], tops: [:])
        if let one = up.kids?.first(where: { $0.name == "1.bin" }) {
            check(rules.canLeave(one) && rules.leave(one) == [d + "/x/2.bin"] && up.dir, "unticking one file in a ticked folder leaves ticks on the others")
        } else { check(false, "the folder's files are listed") }
    }

    private static func temp(_ h: String) {
        let d: String = h + "/tmp"
        let own: [String] = ["bill.pdf", "notes.TXT", "clip.webm", "old.wmv", "film.mpg", "photo.jpg"]
        let kept: [String] = own + ["sub/copy.pdf", "idea.py", "claude/p/s/scratchpad/a.json", "codex-x/ready", ".cursor/y.log", "site/.git/objects/ab", "site/src/Makefile", "site/x.tmp", "part.f3z", "Makefile", "npm-demo-app/src/app.js"]
        for f in kept + ["junk.tmp", "pip-install-9/mod.py"] { TestRun.put(d + "/" + f, 4096, days: 3) }
        var c: Cat = item("temp", [d])
        c.leftovers = TitleRule.leftovers(["*.tmp", "pip-install-*/", "npm-#-*/"])
        let refs: String = d + "/site/.git/refs"
        try? FileManager.default.createDirectory(atPath: refs, withIntermediateDirectories: true)
        check(measured(c).files == 2, "your own files in the temporary folder aren't counted")
        clean(c)
        check(kept.allSatisfy { exists(d + "/" + $0) }, "your files and AI tools' working folders in the temporary folder stay")
        check(exists(refs), "a git project in the temporary folder keeps its empty folders")
        check(!exists(d + "/junk.tmp") && !exists(d + "/pip-install-9/mod.py"), "the rest of the temporary folder is cleaned")
        // your own files, ticked while the item stays ticked
        TestRun.put(d + "/again.tmp", 4096, days: 3)
        c.checked = true
        let rules = InsideRules(cat: c, roots: [d], skip: [], tops: [:])
        let mine = InsideEntry(path: d + "/site", dir: true, depth: 0, up: nil), junk = InsideEntry(path: d + "/again.tmp", dir: false, depth: 0, up: nil)
        check(rules.byHand(mine) && !rules.locked(mine) && !rules.on(mine) && !rules.byHand(junk) && rules.on(junk), "in a ticked item your own folder has a box to tick, and leftovers are ticked")
        let all: Counter = measured(c)
        check(all.files == 1 && all.yours > 0, "what may be yours is measured, not counted")
        c.picks = [d + "/site"]
        let own1 = Counter(); Engine.processPicks(c, delete: false, toTrash: false, cnt: own1)
        c.bytes = all.bytes; c.files = all.files; c.pickBytes = own1.bytes; c.pickFiles = own1.files; c.comesBack = true; c.yours = all.yours
        check(own1.files > 0 && c.cleanBytes == all.bytes + own1.bytes && c.work, "both are counted once")
        Engine.process(c, delete: true, toTrash: false, cnt: Counter())
        check(!exists(d + "/again.tmp") && exists(d + "/site/src/Makefile"), "the item's own clean leaves your files")
        c.checked = false; clean(c)
        check(!exists(d + "/site") && exists(d + "/bill.pdf"), "your ticked folder goes, the rest stays")
        // what you kept is measured, and a list that can't be read stops the cleaning
        TestRun.put(d + "/mine/a.bin", 8192, days: 3); TestRun.put(d + "/more.tmp", 4096, days: 3)
        c.checked = true; c.picks = []
        Keep.add(d + "/mine")
        check(measured(c).kept > 0, "a protected folder's size is shown")
        let list: String = Store2.dir.appendingPathComponent("keep.txt").path
        try? FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: list)
        check(Keep.unread, "a list that can't be read is noticed")
        clean(c)
        check(exists(d + "/more.tmp") && exists(d + "/mine/a.bin"), "then nothing is cleaned")
        Keep.add(d + "/later")
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: list)
        check(!Keep.unread && Keep.all.contains(Paths.plain(d + "/mine")) && Keep.all.contains(Paths.plain(d + "/later")), "nothing on the list is lost, and the change made meanwhile joins it")
        Keep.remove(d + "/mine"); Keep.remove(d + "/later")
        workRules(h)
        c.titles = ["pip-build-*|Python installer leftovers", "npm-#-*|npm leftovers"].compactMap { TitleRule($0) }
        check(c.titleFor("pip-build-x") != nil && c.titleFor("npm-12-ab") != nil && c.titleFor("npm-x-ab") == nil, "known folders get their plain titles")
    }

    private static func workRules(_ h: String) {
        let defs: [ItemDef] = Cleaners.load()
        check(defs.allSatisfy { $0.level != "safe" || $0.comesBack == true }, "everything ticked for you comes back by itself")
        let work: [String] = ["transcripts", "scratch", "aitemp", "downloads", "android", "npx", "maven", "maildownloads", "iosbackups", "trash"]
        check(work.allSatisfy { id in defs.contains { $0.id == id && $0.comesBack != true } }, "what could be work is marked as work")
        var w: Cat = item("w", [h + "/x"]), t: Cat = item("t", [h + "/y"])
        t.comesBack = true; t.checked = true; w.checked = true
        check(w.goesToTrash(true, anyWork: true) && !t.goesToTrash(true, anyWork: true) && !w.remembered, "in one clean, work goes to the Trash and tools' files are deleted")
        let j: String = h + "/Library/Caches/JetBrains/IDEA"
        TestRun.put(j + "/LocalHistory/changes", 4096, days: 3); TestRun.put(j + "/idx", 4096, days: 3)
        t = item("caches", [j]); t.comesBack = true; t.keepInside = ["LocalHistory"]
        clean(t)
        check(exists(j + "/LocalHistory/changes") && !exists(j + "/idx"), "an editor's local history stays, its cache goes")
        for f in ["A/LocalHistory/x", "B/LocalHistory/x", "B/idx"] { TestRun.put(j + "/" + f, 4096, days: 3) }
        t.checked = false; t.picks = [j + "/A/LocalHistory", j + "/B"]
        clean(t)
        check(!exists(j + "/A/LocalHistory/x") && exists(j + "/B/LocalHistory/x") && !exists(j + "/B/idx"), "only the history you picked goes, not the one beside it")
        for n in [".local/share/muse/sessions", ".claude.json", ".openclaw/workspace", ".gemini/tmp", ".kiro/sessions", ".vscode-insiders"] { check(Engine.canAdd(h + "/" + n) != nil, n + " can't be added") }
    }

    private static func roots(_ h: String) {
        let doc: String = h + "/Documents/work", real: String = h + "/Library/Caches/real", link: String = h + "/Library/Caches/linked"
        TestRun.put(doc + "/thesis.bin", 4096, days: 3)
        TestRun.put(real + "/a.bin", 4096, days: 3)
        try? FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
        for (d, f, what) in [(doc, "thesis.bin", "a folder in Documents"), (link, "a.bin", "a linked folder")] {
            var c: Cat = item("roots", [d])
            check(Engine.liveRoots(c).isEmpty && measured(c).files == 0, what + " is neither listed nor counted")
            clean(c)
            c.checked = false; c.picks = [d + "/" + f]
            check(measured(c).files == 0, what + " can't be picked")
            clean(c)
            c.byChat = true
            check(Chats.read(c, stop: { false }).rows.isEmpty, what + " isn't read as chats")
            check(exists(d + "/" + f), what + " stays")
        }
    }

    private static func disks(_ h: String) {
        let d: String = h + "/Library/Caches/disks"
        for i in 1...5 { TestRun.put(d + "/\(i).bin", i * 8192, days: 3) }
        let n: Counter = measured(item("disks", [d]))
        check(n.bytes > 0 && n.on.values.reduce(Int64(0), +) == n.bytes, "the disks' parts add up to the total")
        check(!Disks.onNetwork(h), "this folder isn't on a network")

        let gb: Int64 = 1_073_741_824
        var c: Cat = item("many", [d])
        c.bytes = 9 * gb; c.on = [Disks.system: gb, 7: 8 * gb]; c.comesBack = true
        let two: [DriveInfo] = [DriveInfo(id: Disks.system, name: "Mac", free: 30 * gb, total: 500 * gb, removable: false),
                                DriveInfo(id: 7, name: "Work", free: 612 * gb, total: 900 * gb, removable: true),
                                DriveInfo(id: 8, name: "Stick", free: gb, total: 8 * gb, removable: true)]
        let lines: [DiskLine] = DiskLine.arrange(two, [c], busy: false)
        check(lines.map { $0.name } == ["Mac", "Work"], "a removable disk shows only when something on it is listed")
        check(lines.count == 2 && lines[1].says(scanning: false) == "612 GB free  \u{2192}  about 620 GB after cleaning", "a disk says what it will have after cleaning")
        c.comesBack = false
        let slow: [DiskLine] = DiskLine.arrange(two, [c], busy: false)
        check(slow.count == 2 && slow[1].says(scanning: false) == "612 GB free, + 8.0 GB when you empty the Trash", "what goes to the Trash isn't promised as free")
        var many: [DriveInfo] = [two[0]]
        for i in 1...8 { many.append(DriveInfo(id: Int32(20 + i), name: "Disk\(i)", free: gb, total: 2 * gb, removable: false)) }
        c.on = [28: 9 * gb]
        let part: [DiskLine] = DiskLine.arrange(many, [c], busy: false)
        check(part.count == 6 && part[0].id == Disks.system && part[5].more == 4 && part.contains { $0.id == 28 }, "past six disks, the ones with most to clean and the rest in one line")
    }

    private static func chats(_ h: String) {
        let p: String = h + "/.claude/projects/-Users-me-app"
        let a: String = p + "/" + TestRun.chatA, b: String = p + "/" + TestRun.chatB
        TestRun.put(a + ".jsonl", 0, days: 40, text: "{\"cwd\":\"/Users/me/app\"}\n{\"customTitle\":\"Old \\\"name\\\"\"}\n{\"customTitle\":\"Garden\"}\n")
        TestRun.put(b + ".jsonl", 0, days: 1, text: "{\"type\":\"user\",\"message\":{\"content\":\"Fix it\"}}\n")
        TestRun.put(a + "/subagents/agent.jsonl", 4096, days: 40)
        TestRun.put(b + "/subagents/agent.jsonl", 4096, days: 1)
        TestRun.put(b + "/custom-title.json", 0, days: 40, text: "{\"customTitle\":\"Named\"}")
        TestRun.put(a + "/tool-results/out.txt", 4096, days: 40)
        check(Chats.of(a + ".jsonl") == .chats && Chats.of(a + "/subagents/agent.jsonl") == .helpers && Chats.of(a + "/tool-results/out.txt") == .extras, "chat files go to the right piles")
        var c: Cat = item("transcripts", [h + "/.claude/projects"], age: 14 * Engine.day)
        c.byChat = true
        let got = Chats.read(c, stop: { false })
        check(got.live == 1 && got.rows.filter { !$0.fresh }.count == 3, "one chat is recent, three old rows are listed")
        check(got.rows.contains { $0.fresh && $0.path == b + ".jsonl" && !$0.busy }, "the recent chat is listed apart")
        check(Chats.named(a + ".jsonl")?.title == "Garden" && Chats.named(b + ".jsonl")?.title == "Named", "chats have their names")
        c.checked = false
        c.picks = [a + "/subagents"]
        check(Chats.pickName(c) == "AI chats: AI helpers' logs from 1 chat", "one picked log is named as a log, not a chat")
        c.picks = [Chats.token(.helpers)]
        clean(c)
        check(!exists(a + "/subagents/agent.jsonl") && exists(b + "/subagents/agent.jsonl"), "a ticked pile goes, except what's new")
        check(exists(a + ".jsonl") && exists(a + "/tool-results/out.txt"), "the other piles stay")
        c.checked = true; c.picks = []
        clean(c)
        check(!exists(a + ".jsonl") && exists(b + ".jsonl") && exists(b + "/custom-title.json"), "a live chat and its name stay")
    }

    // newer than the age: only a tick of its own takes it, and never what's in use
    private static func recent(_ h: String) {
        let all: String = h + "/.claude/projects", root: String = all + "/-Users-me-recent"
        try? FileManager.default.removeItem(atPath: all)
        let ids: [String] = ["44444444-4444-4444-8444-444444444444", "55555555-5555-4555-8555-555555555555", "66666666-6666-4666-8666-666666666666"]
        for (i, d) in [3.0, 0.0, 30.0].enumerated() {
            TestRun.put(root + "/" + ids[i] + ".jsonl", 2_000_000, days: d)
            TestRun.put(root + "/" + ids[i] + "/tool-results/out.txt", 4096, days: d)
        }
        TestRun.put(root + "/" + ids[1] + "/tool-results/old.txt", 4096, days: 30)   // old, but its chat is in use
        var c: Cat = item("transcripts", [all], age: 14 * Engine.day)
        c.byChat = true
        let m: Counter = measured(c)
        check(m.files == 2 && m.held >= 2_000_000 && m.held < 4_000_000, "recent chats are held back and counted apart, without the one in use")
        check(Chats.read(c, stop: { false }).rows.contains { $0.fresh && $0.path == root + "/" + ids[1] + ".jsonl" && $0.busy }, "the chat in use is known")
        c.checked = false
        c.picks = [Chats.token(.chats, fresh: true)]
        check(measured(c).files == 1, "ticking the recent pile counts only what can go")
        clean(c)
        check(!exists(root + "/" + ids[0] + ".jsonl") && exists(root + "/" + ids[1] + ".jsonl") && exists(root + "/" + ids[2] + ".jsonl"), "a ticked recent chat goes; the one in use and the old one stay")
        c.picks = ["new:" + root + "/" + ids[1] + ".jsonl"]
        clean(c)
        check(exists(root + "/" + ids[1] + ".jsonl"), "a chat in use stays even when it's picked")
        c.checked = true; c.picks = []
        clean(c)
        check(!exists(root + "/" + ids[2] + ".jsonl") && exists(root + "/" + ids[1] + "/tool-results/old.txt"), "nothing of a chat in use goes, not even its old files")
    }

    private static func held(_ h: String) {
        let root: String = h + "/Library/Caches/sessions"
        for (n, d) in [("old", 30.0), ("new", 3.0), ("live", 0.0)] { TestRun.put(root + "/" + n + "/a.bin", 2_000_000, days: d); TestRun.age(root + "/" + n, d) }
        var c = Cat(id: "scratch", name: "s", level: .caution, kind: .subfolders, roots: [URL(fileURLWithPath: root)], defaultAge: 14 * Engine.day, ageMinutes: 14 * Engine.day, lastAge: 14 * Engine.day, checked: true)
        c.sessions = true
        let m: Counter = measured(c)
        c.bytes = m.bytes; c.files = m.files; c.held = m.held
        check(m.files == 1 && c.heldBack >= 2_000_000 && c.heldBack < 4_000_000, "newer session folders are held back, without the one in use")
        let e = InsideEntry(path: root + "/new", dir: true, depth: 0, up: nil)
        if let size = FolderSize.measure(e.path, c, top: true, stop: { false }) { e.m = size; e.timed = true }
        let r = InsideRules(cat: c, roots: [root], skip: [], tops: [root + "/new": Date().addingTimeInterval(-3 * 86400), root + "/old": Date().addingTimeInterval(-30 * 86400)])
        check(r.byHand(e) && !r.on(e) && r.group(e) == 1, "a newer one has a box of its own, unticked")
        c.checked = false; c.picks = [root + "/new", root + "/live"]
        clean(c)
        check(!exists(root + "/new") && exists(root + "/live/a.bin") && exists(root + "/old/a.bin"), "a picked one goes, except what's in use")
        var k: Cat = item("kept", [root])
        k.keepLike = try? NSRegularExpression(pattern: "/live/")
        clean(k)
        check(exists(root + "/live/a.bin") && !exists(root + "/old/a.bin"), "what an item says stays, stays")
        // one file with two names: only the last name frees its space
        let a: String = h + "/Library/Caches/linkstore/a.bin", other: String = h + "/linked-project/a.bin"
        TestRun.put(a, 2_000_000, days: 9)
        try? FileManager.default.createDirectory(atPath: Paths.parent(other), withIntermediateDirectories: true)
        try? FileManager.default.linkItem(atPath: a, toPath: other)
        var l: Cat = item("store", [Paths.parent(a)]); l.linked = true
        check(measured(l).bytes == 0, "a file your project still uses isn't counted as space you get")
        let gone: Counter = swept(l, false)
        check(gone.files == 1 && gone.bytes == 0 && exists(other), "nor said to be freed once it's cleaned")
    }

    private static func frames(_ h: String) {
        let one: String = h + "/films/one", two: String = h + "/films/two"
        TestRun.frames(one + "/frames", video: one + "/one.mp4")
        TestRun.frames(two + "/frames", video: nil)
        TestRun.put(one + "/frames/notes.txt", 4096, days: 9)
        Frames.forget()
        var c = Cat(id: "frames", name: "f", level: .caution, kind: .frames, roots: [], defaultAge: 0, ageMinutes: 0, lastAge: 0, checked: true)
        let m: Counter = measured(c)
        c.runs = m.runs
        let a: FrameRun? = m.runs.first { $0.dir.hasSuffix("/one/frames") }, b: FrameRun? = m.runs.first { $0.dir.hasSuffix("/two/frames") }
        check(a != nil && a?.why == nil && a?.video != nil && b != nil && b?.why != nil && b?.firm == false, "pictures with a finished video are offered, the others are held back")
        check(m.files == 120 && m.held > 20_000_000, "and counted apart")
        // a folder you added around them, with another folder and a file you added inside it
        for f in ["/films/loose.txt", "/films/mine.txt", "/films/sub/x.txt"] { TestRun.put(h + f, 4096, days: 9) }
        var hub: Cat = item("custom:films", [h + "/films"]); hub.isCustom = true
        let (rows, files) = (Engine.ownRows, Engine.ownFiles)
        Engine.ownRows = rows + [h + "/films", h + "/films/sub"]; Engine.ownFiles = [h + "/films/mine.txt"]
        check(measured(hub).files == 2, "in a folder you added, what has a row of its own isn't counted again")   // loose.txt and the video
        try? FileManager.default.copyItem(atPath: one + "/one.mp4", toPath: h + "/one.mp4")
        clean(hub)
        check(!exists(h + "/films/loose.txt") && exists(h + "/films/mine.txt") && exists(h + "/films/sub/x.txt") && exists(one + "/frames/shot_0001.png"), "and isn't cleaned with it either")
        try? FileManager.default.copyItem(atPath: h + "/one.mp4", toPath: one + "/one.mp4")
        Engine.ownRows = rows; Engine.ownFiles = files
        clean(c)
        check(!exists(one + "/frames/shot_0001.png") && exists(one + "/frames/notes.txt") && exists(one + "/one.mp4") && exists(two + "/frames/shot_0001.png"), "only the pictures go: the video, other files and what's held back stay")
        c.checked = false; c.picks = [b?.key ?? ""]
        clean(c)
        check(!exists(two + "/frames"), "what you tick yourself goes")
        Frames.forget()
    }

    // to the real Trash, on files of this test only, and back
    private static func back(_ h: String) {
        let tag: String = "sh-" + UUID().uuidString, d: String = h + "/Library/Caches/back"
        for f in ["-dir/a.bin", "-dir/b.bin", "-one.bin", "-two.bin"] { TestRun.put(d + "/" + tag + f, 8192, days: 9) }
        Sweep.trashed = []
        LastClean.begin()
        let n: Counter = swept(item("back", [d]), true)
        LastClean.end()
        check(n.files == 4 && LastClean.still().count == 3, "what went to the Trash is on record")
        TestRun.put(d + "/" + tag + "-one.bin", 100, days: 0, text: "newer")
        let o = LastClean.putBack()
        print("      " + o.said)
        check(o.back == 2 && o.left == 1 && exists(d + "/" + tag + "-dir/b.bin") && exists(d + "/" + tag + "-two.bin"), "one click puts it back")
        check((try? String(contentsOfFile: d + "/" + tag + "-one.bin", encoding: .utf8)) == "newer", "and never over a newer file")
        let freed: Int64 = LastClean.emptyThese()
        check(freed > 0 && LastClean.still().isEmpty && exists(d + "/" + tag + "-two.bin"), "the rest of that clean can be emptied by itself")
        for u in Sweep.trashed ?? [] where u.lastPathComponent.contains(tag) { try? FileManager.default.removeItem(at: u) }
        Sweep.trashed = nil
    }

    private static func grew(_ h: String) {
        let gb: Int64 = 1_073_741_824
        func node(_ name: String, _ up: FolderNode?, _ size: Int64) -> FolderNode {
            let n = FolderNode(name: name, path: up == nil ? "/r" : (up?.path ?? "") + "/" + name, parent: up)
            n.size = size; up?.kids.append(n)
            return n
        }
        let r = node("r", nil, 40 * gb), a = node("a", r, 20 * gb)
        let deep: FolderNode = node("deep", a, 18 * gb)
        _ = node("renamed", r, 9 * gb); _ = node("shut", r, 8 * gb)
        let was: [String: Grew.Was] = ["/r": .init(size: 24 * gb, denied: false), "/r/a": .init(size: 10 * gb, denied: false), "/r/a/deep": .init(size: 8 * gb, denied: false),
                                       "/r/before": .init(size: 9 * gb, denied: false), "/r/shut": .init(size: gb, denied: true)]
        let g: [Growth] = Grew.compare(r, was)
        check(g.count == 1 && g[0].node === deep && g[0].more == 10 * gb, "growth is said once, where it is; a renamed or unreadable folder isn't growth")
    }

    private static func amounts() {
        let gb: Int64 = 1_073_741_824
        check(ConfirmSheet.title(3 * gb, 8 * gb) == "Free 3.0 GB now?" && ConfirmSheet.split(3 * gb, 8 * gb) == "+ 8.0 GB more when you empty the Trash", "the clean window says two amounts")
        check(ConfirmSheet.title(0, 8 * gb) == "Move 8.0 GB to the Trash?" && ConfirmSheet.key(false, 11 * gb, 0) == "Permanently delete 11.0 GB", "and never one for both")
    }

    private static func moved(_ h: String) {
        let box: String = h + "/ai-things", cfg: String = box + "/claude"
        TestRun.put(cfg + "/projects/-Users-me-app/" + TestRun.chatA + ".jsonl", 4096, days: 40)
        TestRun.put(cfg + "/settings.json", 4096, days: 40)
        setenv("CLAUDE_CONFIG_DIR", cfg, 1)
        TestRun.put(h + "/mine/projects/My thesis/a.txt", 4096, days: 40)
        Moved.reset()
        check(Moved.of("CLAUDE") == cfg, "a moved Claude folder is found")
        check(Chats.of(cfg + "/projects/-Users-me-app/" + TestRun.chatA + ".jsonl") == .chats, "chats in it are chats")
        check(Engine.canAdd(cfg) != nil && Engine.canAdd(box) != nil && Engine.canAdd(cfg + "/projects") != nil, "a moved AI folder, what's in it and what holds it can't be added")
        check(Engine.canAdd(h + "/mine") == nil, "another folder can be added")
        setenv("CLAUDE_CONFIG_DIR", h + "/mine", 1); Moved.reset()
        check(Moved.of("CLAUDE") == nil, "a folder that isn't Claude's is never taken for it")
        unsetenv("CLAUDE_CONFIG_DIR"); Moved.reset()
    }

    private static func bin(_ h: String) {
        let d: String = h + "/.Trash"
        TestRun.put(d + "/small.txt", 4096, days: 2)
        TestRun.put(d + "/folder/a.bin", 400_000, days: 2)
        let got: [BinItem] = Bin.read(d) ?? []
        check(got.map { $0.name } == ["folder", "small.txt"] && got[0].dir && got[0].size >= 400_000, "the Trash is listed, biggest first")
        check(exists(d + "/small.txt") && exists(d + "/folder/a.bin"), "listing it changes nothing")
    }
    // both ways of cleaning: what stays, the counts, whole folders, Stop
    private static func fast(_ h: String) {
        let tag: String = "sh-" + UUID().uuidString   // in every name that goes to the Trash
        let out: String = h + "/outside.bin"
        TestRun.put(out, 4096, days: 30)
        Sweep.trashed = []
        for toTrash in [false, true] {
            let way: String = toTrash ? "to the Trash: " : "permanently: "
            let d: String = h + "/Library/Caches/fast-\(toTrash)"
            let p: String = d + "/" + tag
            let old: [String] = ["-whole/a.bin", "-whole/b.bin", "-whole/in/c.bin", "-mixed/\(tag)-1.bin", "-mixed/kept.bin", "-linked/\(tag)-2.bin",
                                 "-fresh/\(tag)-3.bin", "-fresh/\(tag)-4.bin", "-loose.bin"]
            for f in old { TestRun.put(p + f, 4096, days: 30) }
            TestRun.put(p + "-mixed/new.bin", 4096, days: 0)
            TestRun.put(d + "/skipme/a.bin", 4096, days: 30)
            try? FileManager.default.createDirectory(atPath: p + "-fresh/empty", withIntermediateDirectories: true)
            try? FileManager.default.createSymbolicLink(atPath: p + "-linked/link", withDestinationPath: out)
            Custom.setSkipped(p + "-mixed/kept.bin", true)
            var c: Cat = item("fast", [d], age: 14 * Engine.day)
            c.exclude = ["skipme"]
            let m: Counter = measured(c)
            let from: Int = Sweep.trashed?.count ?? 0
            let n: Counter = swept(c, toTrash)
            Custom.setSkipped(p + "-mixed/kept.bin", false)
            let link: String? = try? FileManager.default.destinationOfSymbolicLink(atPath: p + "-linked/link")
            let stay: [String] = ["\(p)-mixed/kept.bin", "\(p)-mixed/new.bin", "\(d)/skipme/a.bin", "\(p)-fresh/empty", out]
            check(link != nil && stay.allSatisfy { exists($0) }, way + "kept, new, excluded and linked things stay")
            let gone: [String] = ["-whole", "-mixed/\(tag)-1.bin", "-linked/\(tag)-2.bin", "-fresh/\(tag)-3.bin", "-fresh/\(tag)-4.bin", "-loose.bin"]
            check(gone.allSatisfy { !exists(p + $0) }, way + "the rest goes")
            let bytes: Int64 = toTrash ? n.trashedBytes : n.bytes
            check(m.files == 8 && n.files == m.files && bytes == m.bytes && n.skipped == 1, way + "the counts are the measured ones")
            if toTrash {
                let moves: [String] = (Sweep.trashed ?? []).dropFirst(from).map { $0.lastPathComponent }
                check(moves.count == 6 && moves.contains(tag + "-whole"), way + "a whole folder is moved as one")
            }
            pickAndChat(h, tag, toTrash, way)
            stops(h, tag, toTrash, way)
        }
        for u in Sweep.trashed ?? [] where u.lastPathComponent.contains(tag) { try? FileManager.default.removeItem(at: u) }   // only what this test put there
        Sweep.trashed = nil

        let d: String = h + "/Library/Caches/many"
        for i in 0..<3000 { TestRun.put(d + "/\(i % 30)/\(i).bin", 4096, days: 30) }
        let start = Date()
        let n: Counter = swept(item("many", [d]), false)
        print("time  \(n.files) small files deleted permanently in " + String(format: "%.2f s", Date().timeIntervalSince(start)))
        check(n.files == 3000 && n.skipped == 0, "every small file goes")
    }
    private static func swept(_ c: Cat, _ toTrash: Bool) -> Counter {
        let n = Counter()
        Engine.process(c, delete: true, toTrash: toTrash, cnt: n)
        return n
    }

    private static func pickAndChat(_ h: String, _ tag: String, _ toTrash: Bool, _ way: String) {
        let d: String = h + "/Library/Caches/pick-\(toTrash)", dir: String = d + "/" + tag + "-pick"
        for f in ["/a.bin", "/b.bin"] { TestRun.put(dir + f, 4096, days: 0) }
        var c: Cat = item("pick", [d])
        c.checked = false; c.picks = [dir]
        let from: Int = Sweep.trashed?.count ?? 0
        let n: Counter = swept(c, toTrash)
        check(n.files == 2 && !exists(dir) && exists(d), way + "a picked folder goes, whatever its age")
        if toTrash { check((Sweep.trashed?.count ?? 0) == from + 1, way + "a picked folder is moved as one") }

        let chat: String = h + "/.claude/projects/-Users-me-fast-\(toTrash)/" + tag + "-chat"
        TestRun.put(chat + ".jsonl", 4096, days: 40)
        TestRun.put(chat + "/custom-title.json", 4096, days: 40)
        TestRun.put(chat + "/tool-results/x.txt", 4096, days: 40)
        var t: Cat = item("chats", [h + "/.claude/projects/-Users-me-fast-\(toTrash)"], age: 14 * Engine.day)
        t.byChat = true
        let k: Counter = swept(t, toTrash)
        check(k.files == 3 && !exists(chat + ".jsonl") && !exists(chat), way + "a chat goes, then its name")
    }

    private static func stops(_ h: String, _ tag: String, _ toTrash: Bool, _ way: String) {
        let d: String = h + "/Library/Caches/stop-\(toTrash)"
        for i in 0..<600 { TestRun.put("\(d)/\(tag)-stop\(i % 6)/\(i).bin", 4096, days: 30) }
        let n = Counter()
        n.onItem = { _, _, _, _ in n.cancel = true }
        Engine.process(item("stop", [d]), delete: true, toTrash: toTrash, cnt: n)
        n.onItem = nil
        let left: Counter = measured(item("stop", [d]))
        check(n.files > 0 && n.files < 600 && left.files == 600 - n.files, way + "Stop stops, and the rest is untouched")
    }
}
