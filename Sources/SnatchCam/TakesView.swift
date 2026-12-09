import AVKit
import SnatchCore
import SwiftUI

enum TakeFilter: String, CaseIterable { case all, good, bad, unrated }

/// Review takes: list with rating filters, player with angle switch, transcript + summary; G / B to rate.
struct TakesView: View {
    @Bindable var model: AppModel
    let placement: AppModel.TakesPlacement
    @State private var filter: TakeFilter = .all
    @State private var selectedID: Int?
    @State private var search = ""
    @State private var hits: Set<Int>?

    var filtered: [TakeRecord] {
        model.takes.reversed().filter { t in
            switch filter {
            case .all: true
            case .good: t.rating == .good
            case .bad: t.rating == .bad
            case .unrated: t.rating == nil
            }
        }.filter { hits == nil || hits!.contains($0.number) }
    }
    var selected: TakeRecord? { model.takes.first { $0.id == selectedID } ?? filtered.first }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "film.stack").font(.system(size: 12)).foregroundStyle(Theme.muted).padding(.leading, 6)
                Text("Takes · \(model.project?.name ?? "")").font(Theme.ui(13, .medium))
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(Theme.muted)
                    TextField("Search what you said", text: $search).textFieldStyle(.plain).font(Theme.ui(12))
                        .onSubmit(runSearch)
                        .onChange(of: search) { if search.isEmpty { hits = nil } }
                }
                .padding(.horizontal, 8).frame(width: 260, height: 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bg))
                if placement == .drawer {
                    IconButton(symbol: "macwindow.on.rectangle", label: "Open in its own window") { model.takesPlacement = .window }
                    IconButton(symbol: "chevron.down", label: "Close ⌘T") { model.takesPlacement = .hidden }
                } else {
                    IconButton(symbol: "rectangle.bottomthird.inset.filled", label: "Dock at the bottom of the main window") { model.takesPlacement = .drawer }
                }
            }
            .padding(.horizontal, 10).frame(height: 44)
            .background(Theme.panel)
            .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }

            HStack(spacing: 0) {
                list
                if let t = selected { TakeDetail(model: model, take: t).id(t.id) } else {
                    Text("No takes yet").font(Theme.ui(12)).foregroundStyle(Theme.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .background(Theme.bg)
        .alert("Move take \(model.pendingTrash.map { String(format: "%03d", $0.number) } ?? "") to the Trash?",
               isPresented: Binding(get: { model.pendingTrash != nil }, set: { if !$0 { model.pendingTrash = nil } })) {
            Button("Move to Trash", role: .destructive) {
                if let t = model.pendingTrash { model.trash(t) }
                model.pendingTrash = nil
            }
            Button("Cancel", role: .cancel) { model.pendingTrash = nil }
        } message: {
            Text("All of its files (every movie, WAV, transcript) go to the macOS Trash. You can put them back from there.")
        }
        .foregroundStyle(Theme.text)
        .preferredColorScheme(.dark)
        .onKeyPress("g") { if let t = selected { model.rate(t, .good) }; return .handled }
        .onKeyPress("b") { if let t = selected { model.rate(t, .bad) }; return .handled }
    }

    var list: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(TakeFilter.allCases, id: \.self) { f in
                    Button { filter = f } label: {
                        HStack(spacing: 4) {
                            switch f {
                            case .all: EmptyView()
                            case .good: Image(systemName: "checkmark").foregroundStyle(Theme.green)
                            case .bad: Image(systemName: "xmark").foregroundStyle(Theme.red)
                            case .unrated: Image(systemName: "circle.dashed")
                            }
                            Text("\(count(f))").font(Theme.mono(11))
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .background(RoundedRectangle(cornerRadius: 5).fill(filter == f ? Theme.hover : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(f.rawValue.capitalized)
                }
            }
            .padding(2).background(RoundedRectangle(cornerRadius: 7).fill(Theme.bg)).padding(10)

            transcribeActions

            MaybeScroll {
                VStack(spacing: 2) {
                    ForEach(filtered, id: \.id) { t in
                        TakeRow(model: model, take: t, selected: t.id == selected?.id).onTapGesture { selectedID = t.id }
                    }
                }
                .padding(.horizontal, 6)
            }
        }
        .frame(width: 280)
        .background(Theme.panel)
        .overlay(alignment: .trailing) { Theme.line.frame(width: 1) }
    }

    /// Above the list: transcribe takes that have none, or redo ones made with another provider (e.g. after adding a key).
    @ViewBuilder var transcribeActions: some View {
        let missing = model.untranscribed
        let other = model.transcribedByOtherProvider
        let name = Providers.info(model.transcriptionProvider)?.name ?? model.transcriptionProvider
        VStack(alignment: .leading, spacing: 6) {
            if !missing.isEmpty {
                action("Transcribe \(missing.count) take\(missing.count == 1 ? "" : "s") without a transcript", "text.bubble") { model.transcribe(missing) }
            }
            if !other.isEmpty {
                action("Re-transcribe \(other.count) with \(name)", "arrow.triangle.2.circlepath") { model.transcribe(other) }
            }
        }
        .padding(.horizontal, 14).padding(.bottom, missing.isEmpty && other.isEmpty ? 0 : 8)
    }

    func action(_ title: String, _ icon: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Label(title, systemImage: icon).font(Theme.ui(11)).frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain).foregroundStyle(Theme.blue)
        .help("Queued one at a time with the provider chosen in Settings (⌘,)")
    }

    func count(_ f: TakeFilter) -> Int {
        switch f {
        case .all: model.takes.count
        case .good: model.takes.filter { $0.rating == .good }.count
        case .bad: model.takes.filter { $0.rating == .bad }.count
        case .unrated: model.takes.filter { $0.rating == nil }.count
        }
    }

    func runSearch() {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { hits = nil; return }
        hits = Set(((try? model.library.search(q, project: model.project?.id)) ?? []).map(\.take))
    }
}

struct TakeRow: View {
    @Bindable var model: AppModel
    let take: TakeRecord
    let selected: Bool

    var title: String {
        TakeTitle.title(folder: URL(fileURLWithPath: take.folder), pipeline: take.pipeline)
            ?? take.startedAt?.formatted(date: .abbreviated, time: .shortened) ?? ""
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(String(format: "%03d", take.number)).font(Theme.mono(12, .medium))
                    Text(title).font(Theme.ui(12)).foregroundStyle(Theme.muted).lineLimit(1)
                }
                HStack(spacing: 6) {
                    Text(model.duration(take.durationSeconds ?? 0)).font(Theme.mono(11)).foregroundStyle(Theme.muted)
                    if take.problems > 0 { Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(Theme.amber) }
                    if take.status == "recovered" { Image(systemName: "bandage").font(.system(size: 10)).foregroundStyle(Theme.amber).help("Recovered after a crash") }
                    if PipelineStatus.running.contains(take.pipeline ?? "") {
                        ProgressView().controlSize(.mini).help(PipelineLabel.text(take.pipeline))
                    } else if let p = take.pipeline, p == PipelineStatus.interrupted || p.hasPrefix(PipelineStatus.failedPrefix) {
                        Image(systemName: "text.bubble.badge.exclamationmark").font(.system(size: 10)).foregroundStyle(Theme.amber)
                            .help(PipelineLabel.text(p))
                    }
                }
            }
            Spacer()
            if take.rating == .good { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.green) }
            if take.rating == .bad { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.red) }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Theme.hover : .clear))
        .contentShape(Rectangle())
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: take.folder)]) }
            Divider()
            Button(take.pipeline == nil ? "Transcribe" : "Re-transcribe") { model.transcribe([take]) }
                .disabled(PipelineStatus.running.contains(take.pipeline ?? ""))
            Divider()
            Button("Move to Trash…", role: .destructive) { model.pendingTrash = take }
        }
    }
}

/// Human text for TakeRecord.pipeline.
enum PipelineLabel {
    static func text(_ p: String?) -> String {
        switch p {
        case nil: "Not transcribed"
        case PipelineStatus.queued?: "Queued for transcription"
        case PipelineStatus.transcribing?: "Transcribing…"
        case PipelineStatus.summarizing?: "Summarizing…"
        case PipelineStatus.done?: "Transcribed"
        case PipelineStatus.noSpeech?: "No speech detected"
        case PipelineStatus.interrupted?: "Transcription was interrupted (the app quit)"
        case let p?: p.hasPrefix(PipelineStatus.failedPrefix) ? "Transcription failed: " + p.dropFirst(PipelineStatus.failedPrefix.count) : p
        }
    }
}

struct TakeDetail: View {
    @Bindable var model: AppModel
    let take: TakeRecord
    @State private var angle = "camera"
    @State private var player = AVPlayer()
    @State private var transcript: Transcript?
    @State private var summary: String?
    @State private var manifest: TakeManifest?
    @State private var poster: CGImage?
    @Environment(\.snapshotting) private var snapshotting

    var folder: URL { URL(fileURLWithPath: take.folder) }
    var videos: [TakeManifest.File] { manifest?.files.filter { $0.kind == "video" } ?? [] }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    if snapshotting {
                        Color.black.overlay { if let poster { Image(decorative: poster, scale: 1).resizable().aspectRatio(contentMode: .fit) } }
                    } else {
                        PlayerView(player: player, file: currentVideo.isEmpty ? nil : folder.appendingPathComponent(currentVideo)).background(Color.black)
                            .frame(minHeight: 160)
                    }
                    if let tc = manifest?.startTimecode { Chip(text: tc, mono: true).padding(10) }
                }
                .overlay(alignment: .topTrailing) {
                    if videos.count > 1 {
                        HStack(spacing: 2) {
                            ForEach(videos, id: \.name) { v in
                                IconButton(symbol: v.source?.kind == .camera ? "video" : "display", label: v.name,
                                           tint: currentVideo == v.name ? Theme.text : Theme.chipText) { load(v.name) }
                            }
                        }
                        .padding(2).background(RoundedRectangle(cornerRadius: 7).fill(Color(hex: 0x0B0B0D, opacity: 0.72))).padding(10)
                    }
                }
                HStack(spacing: 8) {
                    Text(String(format: "%03d", take.number)).font(Theme.mono(13, .medium))
                    Text(model.duration(take.durationSeconds ?? 0)).font(Theme.mono(12)).foregroundStyle(Theme.muted)
                    Spacer()
                    IconButton(symbol: "checkmark", label: "Good · G", tint: take.rating == .good ? Theme.green : Theme.muted) { model.rate(take, .good) }
                    IconButton(symbol: "xmark", label: "Bad · B", tint: take.rating == .bad ? Theme.red : Theme.muted) { model.rate(take, .bad) }
                    IconButton(symbol: "trash", label: "Move to Trash…") { model.pendingTrash = take }
                    Theme.line.frame(width: 1, height: 16)
                    IconButton(symbol: "folder", label: "Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                }
                .padding(.horizontal, 12).frame(height: 48)
                .background(Theme.panel)
            }
            side
        }
        .onAppear(perform: loadAll)
        .onChange(of: take.pipeline) { old, new in
            // Finished (or failed) while open: pick up the new transcript and summary.
            if PipelineStatus.running.contains(old ?? ""), !PipelineStatus.running.contains(new ?? "") {
                transcript = try? Transcript.load(folder)
                summary = try? String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8)
            }
        }
        .onDisappear { player.pause() }
    }

    @State private var currentVideo = ""

    var side: some View {
        MaybeScroll {
            VStack(alignment: .leading, spacing: 14) {
                if let summary {
                    if let t = SummaryText.title(summary) { Text(t).font(Theme.ui(14, .semibold)).textSelection(.enabled) }
                }
                transcriptStatus
                if let problems = manifest?.report?.problems, !problems.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(problems, id: \.self) { p in
                            Label(p, systemImage: "exclamationmark.triangle").font(Theme.ui(11)).foregroundStyle(Theme.amber)
                        }
                    }
                }
                if let words = transcript?.words, !words.isEmpty {
                    Theme.line.frame(height: 1)
                    TranscriptText(words: words) { t in player.seek(to: CMTime(seconds: t, preferredTimescale: 600)); player.play() }
                }
            }
            .padding(14)
        }
        .contextMenu {
            Button("Show Transcript in Finder") {
                let f = folder.appendingPathComponent("transcript.txt")
                NSWorkspace.shared.activateFileViewerSelecting([FileManager.default.fileExists(atPath: f.path) ? f : folder])
            }
            Button("Copy Transcript") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(transcript?.text ?? "", forType: .string)
            }
            .disabled(transcript?.text.isEmpty ?? true)
        }
        .frame(width: 340)
        .background(Theme.panel)
        .overlay(alignment: .leading) { Theme.line.frame(width: 1) }
    }

    var running: Bool { PipelineStatus.running.contains(take.pipeline ?? "") }

    /// What happened with this take's transcript and summary, and a way to (re)run it.
    @ViewBuilder var transcriptStatus: some View {
        let p = take.pipeline
        let failed = p == PipelineStatus.interrupted || (p?.hasPrefix(PipelineStatus.failedPrefix) ?? false)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if running { ProgressView().controlSize(.mini) }
                Text(statusLine).font(Theme.ui(11)).foregroundStyle(failed ? Theme.amber : Theme.muted)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if !running {
                Button { model.transcribe([take]) } label: {
                    Label(failed ? "Retry" : p == nil ? "Transcribe" : "Re-transcribe", systemImage: "text.bubble")
                }
                .controlSize(.small)
                .help("Runs transcription and the title again with the providers chosen in Settings (⌘,)")
            }
        }
    }

    var statusLine: String {
        switch take.pipeline {
        case PipelineStatus.done?:
            let by = transcript.map { "Transcribed by \(Providers.info($0.provider)?.name ?? $0.provider)" } ?? "Transcribed"
            return summary == nil ? by + ". No title: no title provider was available, or the take was too short." : by + "."
        case PipelineStatus.noSpeech?:
            return "No speech detected" + (transcript.map { " (\(Providers.info($0.provider)?.name ?? $0.provider))" } ?? "") + "."
        default:
            return PipelineLabel.text(take.pipeline)
        }
    }

    func loadAll() {
        manifest = try? TakeManifest.load(folder)
        transcript = try? Transcript.load(folder)
        summary = try? String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8)
        if let v = videos.first(where: { $0.source?.kind == .camera }) ?? videos.first {
            load(v.name)
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: folder.appendingPathComponent(v.name)))
            gen.maximumSize = CGSize(width: 1280, height: 1280)
            gen.appliesPreferredTrackTransform = true
            poster = try? gen.copyCGImage(at: CMTime(seconds: 1, preferredTimescale: 600), actualTime: nil)
        }
    }

    func load(_ name: String) {
        let t = player.currentTime()
        player.replaceCurrentItem(with: AVPlayerItem(url: folder.appendingPathComponent(name)))
        player.seek(to: t)  // switching angle keeps the position: all files share t0
        currentVideo = name
    }
}

/// Transcript where every word is clickable to seek.
struct TranscriptText: View {
    let words: [Transcript.Word]
    let seek: (Double) -> Void
    var body: some View {
        // Paragraph breaks at pauses over 1.5 s.
        let paragraphs = words.reduce(into: [[Transcript.Word]]()) { acc, w in
            if let last = acc.last?.last, w.start - last.end < 1.5 { acc[acc.count - 1].append(w) } else { acc.append([w]) }
        }
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, para in
                VStack(alignment: .leading, spacing: 2) {
                    Button { seek(para[0].start) } label: {
                        Text(String(format: "%d:%02d", Int(para[0].start) / 60, Int(para[0].start) % 60)).font(Theme.mono(10)).foregroundStyle(Theme.blue)
                    }
                    .buttonStyle(.plain)
                    Text(para.map(\.text).joined(separator: " ")).font(Theme.ui(12)).foregroundStyle(Theme.chipText).textSelection(.enabled)
                }
            }
        }
    }
}

/// AppKit's player view. SwiftUI's VideoPlayer crashes on open in this macOS build (its _AVKit_SwiftUI class metadata
/// fails to initialise), so the takes browser hosts AVPlayerView directly.
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    /// The file playing, for "Show in Finder" in the right-click menu.
    var file: URL?
    func makeNSView(context: Context) -> RevealingPlayerView {
        let v = RevealingPlayerView()
        v.player = player
        // Inline, not floating: the floating controls' auxiliary bar loops on layout in a short drawer and crashes AppKit.
        v.controlsStyle = .inline
        v.showsFullScreenToggleButton = true
        v.allowsMagnification = true
        v.file = file
        return v
    }
    func updateNSView(_ v: RevealingPlayerView, context: Context) {
        if v.player !== player { v.player = player }
        v.file = file
    }
}

/// AVPlayerView with "Show in Finder" added to its own right-click menu.
final class RevealingPlayerView: AVPlayerView {
    var file: URL?
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        if let file {
            let item = NSMenuItem(title: "Show “\(file.lastPathComponent)” in Finder", action: #selector(reveal), keyEquivalent: "")
            item.target = self
            menu.insertItem(item, at: 0)
            if menu.items.count > 1 { menu.insertItem(.separator(), at: 1) }
        }
        return menu
    }
    @objc private func reveal() { if let file { NSWorkspace.shared.activateFileViewerSelecting([file]) } }
}

/// The short title shown for a take: the summary's "## Title", else its first sentence, else the first words said.
enum TakeTitle {
    nonisolated(unsafe) private static var cache: [String: (key: String, title: String?)] = [:]

    static func title(folder: URL, pipeline: String?) -> String? {
        let summaryURL = folder.appendingPathComponent("summary.md")
        let stamp = ((try? summaryURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970).map { "\($0)" } ?? "none"
        let key = stamp + (pipeline ?? "")
        if let c = cache[folder.path], c.key == key { return c.title }
        var title: String?
        if let s = try? String(contentsOf: summaryURL, encoding: .utf8) {
            title = SummaryText.title(s) ?? SummaryText.firstSentence(s).map { short($0, 60) }
        }
        if title == nil, let t = try? Transcript.load(folder), !t.text.isEmpty {
            title = "“" + short(t.text, 48) + "”"
        }
        cache[folder.path] = (key, title)
        return title
    }

    static func short(_ s: String, _ n: Int) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > n else { return t }
        let cut = t.prefix(n)
        return String(cut[..<(cut.lastIndex(of: " ") ?? cut.endIndex)]) + "…"
    }
}
