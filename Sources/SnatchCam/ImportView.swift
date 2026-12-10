import SnatchCore
import SwiftUI

/// Shown while a camera card is mounted: what's on it for this project.
struct CardBanner: View {
    @Bindable var model: AppModel
    var body: some View {
        let all = model.importSuggestions
        let fresh = all.filter { !$0.imported }
        let matched = fresh.filter { $0.take != nil }
        let cameras = Set(model.cards.map(\.camera)).sorted().joined(separator: ", ")
        HStack(spacing: 8) {
            Image(systemName: "sdcard").foregroundStyle(Theme.blue)
            Text(cameras).font(Theme.ui(12, .medium))
            Text(matched.isEmpty ? "\(fresh.count) clips not imported · none match a take in this project"
                                 : "\(matched.count) clip\(matched.count == 1 ? "" : "s") match takes · \(fresh.count) not imported")
                .font(Theme.ui(12)).foregroundStyle(Theme.muted)
            Spacer()
            if let p = model.importProgress {
                ProgressView(value: p.values.reduce(0, +) / Double(max(p.count, 1))).frame(width: 120)
                Text("Importing \(model.importDone.count + 1) of \(p.count)").font(Theme.ui(11)).foregroundStyle(Theme.muted)
            } else {
                Button("Review…") { model.showImport = true }.controlSize(.small)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Theme.panel)
        .overlay(alignment: .top) { Theme.line.frame(height: 1) }
    }
}

/// Pick clips to copy in. Clips that overlap a take are checked; everything else is grouped by day, unchecked.
struct ImportView: View {
    @Bindable var model: AppModel
    @State private var chosen: Set<String> = []
    @State private var suggestions: [ExternalMedia.Suggestion] = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "sdcard").foregroundStyle(Theme.blue)
                Text("Import from \(Set(model.cards.map(\.camera)).sorted().joined(separator: ", "))").font(Theme.ui(14, .semibold))
                Spacer()
                Text("Copies only. Nothing on the card is changed or deleted.").font(Theme.ui(11)).foregroundStyle(Theme.muted)
            }
            .padding(14)
            Theme.line.frame(height: 1)
            List {
                let matched = suggestions.filter { $0.take != nil }
                if !matched.isEmpty {
                    Section("Recorded during a take in \(model.project?.name ?? "this project")") {
                        ForEach(matched) { row($0) }
                    }
                }
                ForEach(days, id: \.self) { day in
                    Section(day.formatted(date: .complete, time: .omitted)) {
                        ForEach(suggestions.filter { $0.take == nil && Calendar.current.isDate($0.clip.start ?? .distantPast, inSameDayAs: day) }) { row($0) }
                    }
                }
            }
            .listStyle(.inset)
            Theme.line.frame(height: 1)
            HStack {
                let bytes = suggestions.filter { chosen.contains($0.id) }.map(\.clip.size).reduce(0, +)
                Text("\(chosen.count) selected · \(Scene.formatBytes(Double(bytes)))").font(Theme.ui(12)).foregroundStyle(Theme.muted)
                Text("Matched clips go into their take (as another angle); others into \(model.project?.name ?? "the project")/external.")
                    .font(Theme.ui(11)).foregroundStyle(Theme.faint)
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Import") {
                    model.importClips(suggestions.filter { chosen.contains($0.id) })
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).disabled(chosen.isEmpty)
            }
            .padding(14)
        }
        .frame(width: 760, height: 560)
        .onAppear {
            suggestions = model.importSuggestions.sorted { ($0.clip.start ?? .distantPast) > ($1.clip.start ?? .distantPast) }
            chosen = Set(suggestions.filter { $0.take != nil && !$0.imported }.map(\.id))
        }
    }

    var days: [Date] {
        let starts = suggestions.filter { $0.take == nil }.compactMap(\.clip.start).map { Calendar.current.startOfDay(for: $0) }
        return Array(Set(starts)).sorted(by: >)
    }

    func row(_ s: ExternalMedia.Suggestion) -> some View {
        HStack(spacing: 10) {
            Toggle("", isOn: Binding(get: { chosen.contains(s.id) }, set: { on in if on { chosen.insert(s.id) } else { chosen.remove(s.id) } }))
                .labelsHidden().disabled(s.imported)
            Text(s.clip.start?.formatted(date: .omitted, time: .shortened) ?? "—").font(Theme.mono(11)).frame(width: 64, alignment: .leading)
            Text(s.clip.name).font(Theme.mono(11)).foregroundStyle(s.imported ? Theme.faint : Theme.text)
            if let d = s.clip.duration {
                Text(String(format: "%d:%02d", Int(d) / 60, Int(d) % 60)).font(Theme.mono(11)).foregroundStyle(Theme.muted)
            }
            Text(Scene.formatBytes(Double(s.clip.size))).font(Theme.ui(11)).foregroundStyle(Theme.muted)
            Spacer()
            if s.imported {
                Label("Imported", systemImage: "checkmark").font(Theme.ui(11)).foregroundStyle(Theme.green)
            } else if let t = s.take {
                Text(String(format: "→ take %03d", t.number) + (s.offset.map { String(format: " (%+.0f s)", $0) } ?? ""))
                    .font(Theme.ui(11)).foregroundStyle(Theme.blue)
            }
        }
        .contextMenu {
            Button("Show on Card in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s.clip.path)]) }
        }
    }
}
