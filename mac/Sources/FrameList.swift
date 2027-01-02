// Copyright (c) 2026 Blesson Reji (knox-101). Space Hunter is free software under the GNU GPL v3 or later; see LICENSE.
// SPDX-License-Identifier: GPL-3.0-or-later
// Render leftovers by project: tick a whole project, or single folders in it. What's held back comes after, with why.

import SwiftUI

struct FrameList: View {
    @EnvironmentObject var state: AppState
    let cat: Cat
    @State private var shut = Set<String>()

    var body: some View {
        let ready: [FrameRun] = cat.runs.filter { $0.why == nil }
        let held: [FrameRun] = cat.runs.filter { $0.why != nil && !$0.firm }
        let firm: [FrameRun] = cat.runs.filter { $0.firm }
        VStack(alignment: .leading, spacing: 0) {
            ListBar(cat: cat, text: barText, hint: "")
            if !cat.scanned && cat.runs.isEmpty { note("Looking through your project folders\u{2026}") }
            else if cat.runs.isEmpty { note("No render leftovers found.") }
            projects(ready)
            if !held.isEmpty {
                InsideHead(text: "Held back. Tick only what you're done with", warn: true).padding(.top, 8)
                projects(held)
            }
            if !firm.isEmpty {
                InsideHead(text: "These stay", warn: false).padding(.top, 8)
                projects(firm)
            }
            if Frames.partly { note("Desktop, Documents and Downloads weren't searched, as macOS would ask you first. Turn on Full Disk Access for Space Hunter to include them.") }
            if Frames.early { note("The search took too long on this disk, so there may be more.") }
        }
        .padding(.bottom, 12)
    }

    var barText: String {
        if cat.picks.isEmpty { return cat.checked ? "All of these are ticked" : "Tick what to delete" }
        return cat.pickBytes < 0 ? "Measuring\u{2026}" : Engine.fmt(cat.cleanBytes) + " ticked"
    }
    func note(_ t: String) -> some View {
        Text(t).font(Theme.sans(11.5)).foregroundColor(Theme.soft).fixedSize(horizontal: false, vertical: true).padding(.vertical, 9)
    }

    func on(_ r: FrameRun) -> Bool { !r.firm && (cat.picks.contains(r.key) || (cat.checked && r.why == nil)) }

    // the projects of these runs, the biggest first
    func groups(_ runs: [FrameRun]) -> [[FrameRun]] {
        let by: [String: [FrameRun]] = Dictionary(grouping: runs) { $0.project }
        func sum(_ l: [FrameRun]) -> Int64 { l.reduce(Int64(0)) { $0 + $1.bytes } }
        return by.values.sorted { sum($0) != sum($1) ? sum($0) > sum($1) : $0[0].project < $1[0].project }
    }

    func projects(_ runs: [FrameRun]) -> some View {
        ForEach(groups(runs), id: \.[0].key) { l in
            let id: String = l[0].project + (l[0].why == nil ? "" : l[0].firm ? "|firm" : "|held")
            let ticked: Int = l.filter { on($0) }.count
            let open: Bool = !shut.contains(id)
            HStack(alignment: .center, spacing: 12) {
                Button { tap(l) } label: { Check(on: ticked == l.count, partial: ticked > 0 && ticked < l.count).contentShape(Rectangle()) }
                    .buttonStyle(.plain).opacity(l[0].firm ? 0 : 1).disabled(l[0].firm)
                VStack(alignment: .leading, spacing: 2) {
                    Text(l[0].projectName).font(Theme.semi(13.5)).foregroundColor(Theme.ink).lineLimit(1).truncationMode(.middle)
                    Text(Paths.mid(l[0].project, 52)).font(Theme.sans(11)).foregroundColor(Theme.soft).lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(Engine.fmt(l.reduce(Int64(0)) { $0 + $1.bytes })).font(Theme.semi(13.5)).foregroundColor(Theme.ink).fixedSize()
                Chevron(color: Theme.soft).rotationEffect(.degrees(open ? 90 : 0))
            }
            .frame(height: 48)
            .overlay(Rectangle().fill(Theme.line).frame(height: 1), alignment: .bottom)
            .contentShape(Rectangle())
            .onTapGesture { if open { shut.insert(id) } else { shut.remove(id) } }
            if open { ForEach(l, id: \.key) { r in row(r) } }
        }
    }

    func row(_ r: FrameRun) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Button { tap([r]) } label: { Check(on: on(r)).contentShape(Rectangle()) }
                .buttonStyle(.plain).opacity(r.firm ? 0 : 1).disabled(r.firm)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(r.inside).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(Engine.fmt(r.bytes)).fixedSize()
                }
                .font(Theme.semi(12.5)).foregroundColor(r.firm ? Theme.soft : Theme.ink)
                Text(about(r)).font(Theme.sans(11)).foregroundColor(Theme.soft).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.leading, 29).frame(height: 43)
        .overlay(Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, 29), alignment: .bottom)
        .contentShape(Rectangle())
        .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: r.dir)) }
        .help("Open " + r.dir)
    }
    func about(_ r: FrameRun) -> String {
        let n: String = "\(r.count) pictures, " + FolderSummary.ago(r.newest)
        if let why = r.why { return why + "  ·  " + n }
        return "Made into " + (r.video.map { Paths.name($0) } ?? "a video") + "  ·  " + n
    }

    func tap(_ runs: [FrameRun]) {
        guard let i = state.cats.firstIndex(where: { $0.id == cat.id }) else { return }
        let all: Bool = runs.allSatisfy { on($0) }
        var p: Set<String> = state.cats[i].picks
        if state.cats[i].checked && runs[0].why == nil {   // the whole item was ticked: now each of the others is
            state.cats[i].checked = false
            p.formUnion(cat.runs.filter { $0.why == nil }.map { $0.key })
        }
        for r in runs { if all { p.remove(r.key) } else { p.insert(r.key) } }
        state.cats[i].picks = p
        state.picksChanged(cat.id)
    }
}
