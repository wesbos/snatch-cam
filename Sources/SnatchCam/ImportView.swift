import AVFoundation
import QuickLook
import SnatchCore
import SwiftUI

/// Shown while a camera card is mounted: what's on it for this project.
struct CardBanner: View {
    @Bindable var model: AppModel
    /// Clips not imported yet, and how many of those match a take. Working it out queries the database and checks
    /// a file per clip: done when the cards, the takes or the finished imports change, off the main thread, and
    /// not on each redraw (every progress callback of an import is one).
    @State private var counts: (fresh: Int, matched: Int)?
    @Environment(\.snapshotting) private var snapshotting

    nonisolated static func count(_ all: [ExternalMedia.Suggestion]) -> (fresh: Int, matched: Int) {
        let fresh = all.filter { !$0.imported }
        return (fresh.count, fresh.filter { $0.take != nil }.count)
    }

    /// Changes when the counts can have changed.
    var countsKey: [String] {
        model.cards.map { "\($0.volumeUUID):\($0.clips.count)" } + model.takes.map { "\($0.id):\($0.startedAt?.timeIntervalSince1970 ?? 0):\($0.durationSeconds ?? 0)" }
            + ["\(model.project?.id ?? 0)", "\(model.importDone.count)", "\(model.importProgress == nil)"]
    }

    var body: some View {
        // A snapshot is drawn once, before any task has run.
        let c = snapshotting ? Self.count(model.importSuggestions) : counts
        let cameras = Set(model.cards.map(\.camera)).sorted().joined(separator: ", ")
        HStack(spacing: 8) {
            Image(systemName: "sdcard").foregroundStyle(Theme.blue)
            Text(cameras).font(Theme.ui(12, .medium))
            if let c {
                Text(c.matched == 0 ? "\(c.fresh) clips not imported · none match a take in this project"
                                    : "\(c.matched) clip\(c.matched == 1 ? "" : "s") match takes · \(c.fresh) not imported")
                    .font(Theme.ui(12)).foregroundStyle(Theme.muted)
            }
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
        .task(id: countsKey) {
            let cards = model.cards, takes = model.takes, library = model.library
            let c = await Task.detached { Self.count(cards.flatMap { ExternalMedia.suggest($0, takes: takes, library: library) }) }.value
            if !Task.isCancelled { counts = c }
        }
    }
}

/// Pick clips to copy in. Clips that overlap a take are checked; everything else is grouped by day, unchecked.
struct ImportView: View {
    @Bindable var model: AppModel
    @State private var chosen: Set<String> = []
    @State private var suggestions: [ExternalMedia.Suggestion] = []
    @State private var selected: String?
    /// Guessed (or picked) shot type per clip; decides the folder it's filed in.
    @State private var shots: [String: ExternalSync.ShotType] = [:]
    @State private var quickLook: URL?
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
            List(selection: $selected) {
                let matched = suggestions.filter { $0.take != nil }
                if !matched.isEmpty {
                    Section("Recorded during a take in \(model.project?.name ?? "this project")") {
                        ForEach(matched) { row($0) }
                    }
                }
                ForEach(days, id: \.self) { day in
                    Section(day.formatted(date: .complete, time: .omitted)) {
                        ForEach(suggestions.filter { s in s.take == nil && s.clip.start.map { Calendar.current.isDate($0, inSameDayAs: day) } == true }) { row($0) }
                    }
                }
                // Counted in the banner, so they have to be somewhere in the list.
                let undated = suggestions.filter { $0.take == nil && $0.clip.start == nil }
                if !undated.isEmpty {
                    Section("No date") { ForEach(undated) { row($0) } }
                }
            }
            .listStyle(.inset)
            // Space previews the selected clip, like Finder (the card is only read).
            .onKeyPress(.space) {
                guard let id = selected else { return .ignored }
                quickLook = URL(fileURLWithPath: id)
                return .handled
            }
            .quickLookPreview($quickLook, in: suggestions.map { URL(fileURLWithPath: $0.clip.path) })
            Theme.line.frame(height: 1)
            HStack {
                let bytes = suggestions.filter { chosen.contains($0.id) }.map(\.clip.size).reduce(0, +)
                Text("\(chosen.count) checked · \(Scene.formatBytes(Double(bytes)))").font(Theme.ui(12)).foregroundStyle(Theme.muted)
                Text("Space: preview").font(Theme.ui(11)).foregroundStyle(Theme.faint)
                Text("Matched clips go into their take (as another angle); others into \(model.project?.name ?? "the project")/external.")
                    .font(Theme.ui(11)).foregroundStyle(Theme.faint)
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Import") {
                    model.importClips(suggestions.filter { chosen.contains($0.id) }.map { var s = $0; s.shot = shots[$0.id]; return s })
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
        HStack(spacing: 12) {
            Toggle("", isOn: Binding(get: { chosen.contains(s.id) }, set: { on in if on { chosen.insert(s.id) } else { chosen.remove(s.id) } }))
                .labelsHidden().disabled(s.imported)
            ClipThumb(clip: s.clip).frame(width: 112, height: 63)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(s.clip.start?.formatted(date: .omitted, time: .shortened) ?? "—").font(Theme.ui(13, .medium))
                    if let d = s.clip.duration {
                        Text(String(format: "%d:%02d", Int(d) / 60, Int(d) % 60)).font(Theme.mono(12)).foregroundStyle(Theme.muted)
                    }
                    Text(Scene.formatBytes(Double(s.clip.size))).font(Theme.ui(11)).foregroundStyle(Theme.muted)
                }
                Text(s.clip.name).font(Theme.mono(10)).foregroundStyle(Theme.faint)
                if let w = s.clip.width, let h = s.clip.height {
                    Text("\(w)×\(h)").font(Theme.mono(10)).foregroundStyle(Theme.faint)
                }
            }
            Spacer()
            Menu {
                ForEach(ExternalSync.ShotType.allCases, id: \.self) { t in Button(t.title) { shots[s.id] = t } }
            } label: {
                Text(shots[s.id]?.title ?? "…").font(Theme.ui(11)).foregroundStyle(Theme.chipText)
            }
            .menuStyle(.borderlessButton).fixedSize()
            .tooltip("What this clip is (guessed from faces in the picture); it's filed under external/<camera>/<type>")
            .task(id: s.id) {
                if shots[s.id] == nil { shots[s.id] = await ExternalSync.classify(s.clip, matchedTake: s.take != nil) }
            }
            if s.imported {
                Label("Imported", systemImage: "checkmark").font(Theme.ui(11)).foregroundStyle(Theme.green)
            } else if let t = s.take {
                Text(String(format: "→ take %03d", t.number) + (s.offset.map { String(format: " (%+.0f s)", $0) } ?? ""))
                    .font(Theme.ui(11)).foregroundStyle(Theme.blue)
                    .tooltip(s.alsoIn.isEmpty ? "Recorded during this take" : "Also runs through take \(s.alsoIn.map { String(format: "%03d", $0.number) }.joined(separator: ", ")); it is filed with the take it overlaps most")
                if !s.alsoIn.isEmpty { Text("+\(s.alsoIn.count)").font(Theme.ui(11)).foregroundStyle(Theme.amber) }
            }
        }
        .padding(.vertical, 2)
        .tag(s.id)
        .contextMenu {
            Button("Quick Look") { quickLook = URL(fileURLWithPath: s.clip.path) }
            Button("Show on Card in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s.clip.path)]) }
        }
    }
}

/// A frame from a clip on the card (from the camera's small proxy when there is one: fast over USB).
struct ClipThumb: View {
    let clip: ExternalMedia.Clip
    @State private var image: CGImage?
    /// Bounded: a card can hold thousands of clips, and each thumbnail is a decoded image.
    nonisolated(unsafe) private static let cache: NSCache<NSString, CGImage> = { let c = NSCache<NSString, CGImage>(); c.countLimit = 400; return c }()

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4).fill(Theme.tile)
            if let image { Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill) }
            else { Image(systemName: "film").foregroundStyle(Theme.faint) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .task(id: clip.path) {
            if let c = Self.cache.object(forKey: clip.path as NSString) { image = c; return }
            // .lrv is an MP4 under another name: AVFoundation reads it through a copy-free symlink with an .mp4 name.
            var url = URL(fileURLWithPath: clip.path)
            if let proxy = clip.proxy {
                // Named from the path itself (FNV-1a): `hashValue` is seeded per process, so every launch left new links.
                let hash = proxy.utf8.reduce(UInt64(0xcbf2_9ce4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
                let link = FileManager.default.temporaryDirectory.appendingPathComponent("snatch-thumb-\(String(hash, radix: 16)).mp4")
                if (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == nil {
                    try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: proxy))
                }
                url = link
            }
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.maximumSize = CGSize(width: 240, height: 240)
            gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
            let at = min(2, (clip.duration ?? 2) / 2)
            if let img = try? await gen.image(at: CMTime(seconds: at, preferredTimescale: 600)).image {
                Self.cache.setObject(img, forKey: clip.path as NSString)
                image = img
            }
        }
    }
}
