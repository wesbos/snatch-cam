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
    /// Take ids matching the submitted search (nil: not searching), and what went wrong if it couldn't run.
    @State private var hits: Set<Int>?
    @State private var searchError: String?
    /// Typing in the search field: the single-key shortcuts (G, B, J, K, L, [, ], arrows) are off, so "jelly [b]"
    /// goes into the field and nowhere else. Return runs the search and gives the keys back.
    @FocusState private var searchFocused: Bool
    /// Takes transcribed by another provider than the one chosen now, and that provider's name. Both are read from
    /// the database: when the takes or the settings change, not on each redraw (a keystroke in the search field is one).
    @State private var otherProviderIDs: Set<Int> = []
    @State private var providerName = ""
    @Environment(\.snapshotting) private var snapshotting

    var filtered: [TakeRecord] {
        model.takes.reversed().filter { t in
            switch filter {
            case .all: true
            case .good: t.rating == .good
            case .bad: t.rating == .bad
            case .unrated: t.rating == nil
            }
        }.filter { hits == nil || hits!.contains($0.id) }
    }
    /// Always a take that is in the list: G and B never rate one the filter or search has hidden.
    var selected: TakeRecord? { filtered.first { $0.id == selectedID } ?? filtered.first }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "film.stack").font(.system(size: 12)).foregroundStyle(Theme.muted).padding(.leading, 6)
                Text("Takes · \(model.project?.name ?? "")").font(Theme.ui(13, .medium))
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(Theme.muted)
                    TextField("Search what you said", text: $search).textFieldStyle(.plain).font(Theme.ui(12))
                        .focused($searchFocused)
                        .onSubmit { runSearch(); searchFocused = false }
                        .onExitCommand { searchFocused = false }
                        .onChange(of: search) { if search.isEmpty { hits = nil; searchError = nil } }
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
                if let t = selected { TakeDetail(model: model, take: t, keys: !searchFocused).id(t.id) } else {
                    Text(searchError ?? (hits != nil ? "No take says “\(search)”" : model.takes.isEmpty ? "No takes yet" : "No takes here"))
                        .font(Theme.ui(12)).foregroundStyle(searchError != nil ? Theme.amber : Theme.muted)
                        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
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
        // The hits belong to the project that was searched.
        .onChange(of: model.project?.id) { search = ""; hits = nil; searchError = nil; selectedID = nil }
        .onKeyPress("g") { if searchFocused { return .ignored }; if let t = selected { model.rate(t, .good) }; return .handled }
        .onKeyPress("b") { if searchFocused { return .ignored }; if let t = selected { model.rate(t, .bad) }; return .handled }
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
                    .tooltip(f.rawValue.capitalized)
                    // "All" is a bare number and the others an icon and a number.
                    .accessibilityLabel(f == .all ? "All takes" : "\(f.rawValue.capitalized) takes").accessibilityValue("\(count(f))")
                    .accessibilityAddTraits(filter == f ? .isSelected : [])
                }
            }
            .padding(2).background(RoundedRectangle(cornerRadius: 7).fill(Theme.bg)).padding(10)

            transcribeActions

            ScrollViewReader { proxy in
                MaybeScroll {
                    // Lazy: a row reads its title from disk when it first shows, and a project can hold hundreds.
                    LazyVStack(spacing: 2) {
                        ForEach(filtered, id: \.id) { t in
                            // Buttons: they take keyboard focus, and VoiceOver hears which take is open.
                            Button { selectedID = t.id; searchFocused = false } label: { TakeRow(model: model, take: t, selected: t.id == selected?.id) }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(t.id == selected?.id ? .isSelected : [])
                                .contextMenu { TakeRowMenu(model: model, take: t) }
                        }
                    }
                    .padding(.horizontal, 6)
                }
                .onChange(of: selectedID) { if let id = selectedID { proxy.scrollTo(id) } }
            }
            // ↑ / ↓ move through the list.
            Group {
                Button("") { move(-1) }.keyboardShortcut(.upArrow, modifiers: [])
                Button("") { move(1) }.keyboardShortcut(.downArrow, modifiers: [])
            }
            .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true).disabled(searchFocused)
        }
        .frame(width: 280)
        .background(Theme.panel)
        .overlay(alignment: .trailing) { Theme.line.frame(width: 1) }
    }

    /// Above the list: transcribe takes that have none, or redo ones made with another provider (e.g. after adding a key).
    @ViewBuilder var transcribeActions: some View {
        let missing = model.untranscribed
        // A snapshot is drawn once, before any task has run.
        let other = snapshotting ? model.transcribedByOtherProvider : model.takes.filter { otherProviderIDs.contains($0.id) }
        let name = snapshotting ? Providers.info(model.transcriptionProvider)?.name ?? model.transcriptionProvider : providerName
        VStack(alignment: .leading, spacing: 6) {
            if !missing.isEmpty {
                action("Transcribe \(missing.count) take\(missing.count == 1 ? "" : "s") without a transcript", "text.bubble") { model.transcribe(missing) }
            }
            if !other.isEmpty {
                action("Re-transcribe \(other.count) with \(name)", "arrow.triangle.2.circlepath") { model.transcribe(other) }
            }
        }
        .padding(.horizontal, 14).padding(.bottom, missing.isEmpty && other.isEmpty ? 0 : 8)
        .task(id: ["\(model.settingsChanged)", "\(model.project?.id ?? 0)"] + model.takes.map { "\($0.id):\($0.pipeline ?? "")" }) {
            otherProviderIDs = Set(model.transcribedByOtherProvider.map(\.id))
            providerName = Providers.info(model.transcriptionProvider)?.name ?? model.transcriptionProvider
        }
    }

    func action(_ title: String, _ icon: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Label(title, systemImage: icon).font(Theme.ui(11)).frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain).foregroundStyle(Theme.blue)
        .tooltip("Queued one at a time with the provider chosen in Settings (⌘,)")
    }

    func count(_ f: TakeFilter) -> Int {
        switch f {
        case .all: model.takes.count
        case .good: model.takes.filter { $0.rating == .good }.count
        case .bad: model.takes.filter { $0.rating == .bad }.count
        case .unrated: model.takes.filter { $0.rating == nil }.count
        }
    }

    func move(_ by: Int) {
        let list = filtered
        guard !list.isEmpty else { return }
        let i = list.firstIndex { $0.id == selected?.id } ?? 0
        selectedID = list[min(max(0, i + by), list.count - 1)].id
    }

    func runSearch() {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { hits = nil; searchError = nil; return }
        do {
            hits = Set(try model.library.search(q, project: model.project?.id, limit: 1000).map(\.id))
            searchError = nil
        } catch {
            hits = []; searchError = "Search failed: \(error)"
        }
    }
}

struct TakeRow: View {
    @Bindable var model: AppModel
    let take: TakeRecord
    let selected: Bool

    /// The title read from disk for this row (`.some(nil)`: read, and there is none).
    @State private var loaded: String??
    @Environment(\.snapshotting) private var snapshotting

    /// Reading a title stats summary.md and may read the summary or the transcript. Done when the row first shows
    /// and when its transcription status changes, off the main thread; a redraw uses what was read last.
    var title: String {
        let folder = URL(fileURLWithPath: take.folder)
        // A snapshot is drawn once, before any task has run.
        let t = snapshotting ? TakeTitle.title(folder: folder, pipeline: take.pipeline) : loaded ?? TakeTitle.remembered(folder: folder)
        return t ?? take.startedAt?.formatted(date: .abbreviated, time: .shortened) ?? ""
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(String(format: "%03d", take.number)).font(Theme.mono(12, .medium))
                    Text(title).font(Theme.ui(12)).foregroundStyle(Theme.muted).lineLimit(1)
                }
                HStack(spacing: 6) {
                    if model.isRecording(take) {
                        Circle().fill(Theme.red).frame(width: 6, height: 6)
                        Text("Recording").font(Theme.ui(11)).foregroundStyle(Theme.red)
                    } else {
                        Text(model.duration(take.durationSeconds ?? 0)).font(Theme.mono(11)).foregroundStyle(Theme.muted)
                    }
                    if take.problems > 0 { Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(Theme.amber) }
                    if take.status == "recovered" { Image(systemName: "bandage").font(.system(size: 10)).foregroundStyle(Theme.amber).tooltip("Recovered after a crash") }
                    if PipelineStatus.running.contains(take.pipeline ?? "") {
                        ProgressView().controlSize(.mini).tooltip(PipelineLabel.text(take.pipeline))
                    } else if let p = take.pipeline, p == PipelineStatus.interrupted || p.hasPrefix(PipelineStatus.failedPrefix) {
                        Image(systemName: "text.bubble.badge.exclamationmark").font(.system(size: 10)).foregroundStyle(Theme.amber)
                            .tooltip(PipelineLabel.text(p))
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
        .task(id: take.pipeline) {
            let folder = URL(fileURLWithPath: take.folder), pipeline = take.pipeline
            let t = await Task.detached { TakeTitle.title(folder: folder, pipeline: pipeline) }.value
            if !Task.isCancelled, loaded != .some(t) { loaded = .some(t) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Take \(take.number), \(title)")
        .accessibilityValue([take.rating == .good ? "good" : take.rating == .bad ? "bad" : "not rated", take.problems > 0 ? "has problems" : nil].compactMap { $0 }.joined(separator: ", "))
    }
}

/// A take row's right-click menu.
struct TakeRowMenu: View {
    @Bindable var model: AppModel
    let take: TakeRecord
    var body: some View {
            Button { model.setRating(take, .good) } label: { Label("Good Take", systemImage: take.rating == .good ? "checkmark.circle.fill" : "checkmark") }
            Button { model.setRating(take, .bad) } label: { Label("Bad Take", systemImage: take.rating == .bad ? "xmark.circle.fill" : "xmark") }
            if take.rating != nil { Button("Clear Rating") { model.setRating(take, nil) } }
            Divider()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: take.folder)]) }
            Divider()
            Button(take.pipeline == nil ? "Transcribe" : "Re-transcribe") { model.transcribe([take]) }
                .disabled(PipelineStatus.running.contains(take.pipeline ?? "") || model.isRecording(take))
            if PipelineStatus.running.contains(take.pipeline ?? ""), model.canCancelTranscription(take) {
                Button("Cancel Transcription") { model.cancelTranscription(take) }
            }
            Divider()
            Button("Move to Trash…", role: .destructive) { model.pendingTrash = take }.disabled(model.isRecording(take))
    }
}

/// Human text for TakeRecord.pipeline.
enum PipelineLabel {
    static func text(_ p: String?) -> String {
        switch p {
        case nil: "Not transcribed"
        case PipelineStatus.queued?: "Queued for transcription"
        case PipelineStatus.transcribing?: "Transcribing…"
        case PipelineStatus.summarizing?: "Writing a title…"
        case PipelineStatus.segmenting?: "Finding takes…"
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
    /// False while the search field has the keyboard: the single-key shortcuts must not take its typing.
    var keys = true
    @State private var angle = "camera"
    /// The player and the playhead. `Playback()` is cheap; SwiftUI builds this initial value every time the parent
    /// redraws and keeps only the first, so an AVPlayer here was made and thrown away on each of those redraws.
    @State private var playback = Playback()
    var player: AVPlayer { playback.player }
    @State private var transcript: Transcript?
    @State private var summary: String?
    @State private var manifest: TakeManifest?
    @State private var poster: CGImage?
    @State private var segments: TakeSegments?
    /// Take time (seconds from t0). Not read while drawing this view: the playhead views read it themselves, so
    /// playback (10 updates a second) redraws them and not the transcript, filmstrip and player around them.
    var now: Double {
        get { playback.now }
        nonmutating set { if newValue != playback.now { playback.now = newValue } }
    }
    @State private var timeObserver: Any?
    /// All angles at once: one muted follower player per other angle, kept in step with `player`.
    @State private var multi = false
    @State private var followers: [String: AVPlayer] = [:]
    @State private var thumbs: [CGImage] = []
    @Environment(\.snapshotting) private var snapshotting

    var folder: URL { URL(fileURLWithPath: take.folder) }
    var videos: [TakeManifest.File] { manifest?.files.filter { $0.kind == "video" } ?? [] }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    if snapshotting {
                        Color.black.overlay { if let poster { Image(decorative: poster, scale: 1).resizable().aspectRatio(contentMode: .fit) } }
                    } else if active {
                        // Its movies are still being written: nothing to play yet.
                        Color.black.overlay { Label("Recording — it can be played once it is saved", systemImage: "record.circle").font(Theme.ui(12)).foregroundStyle(Theme.muted) }
                            .frame(minHeight: 160)
                    } else if multi && videos.count > 1 {
                        angleGrid
                    } else {
                        PlayerView(player: player, file: currentVideo.isEmpty ? nil : folder.appendingPathComponent(currentVideo)).background(Color.black)
                            .frame(minHeight: 160)
                    }
                    if let tc = manifest?.startTimecode { Chip(text: tc, mono: true).padding(10) }
                }
                .overlay(alignment: .topTrailing) {
                    if videos.count > 1 {
                        HStack(spacing: 2) {
                            IconButton(symbol: multi ? "rectangle" : "square.grid.2x2", label: multi ? "One angle" : "All angles at once",
                                       tint: multi ? Theme.text : Theme.chipText) { setMulti(!multi) }
                            ForEach(videos, id: \.name) { v in
                                IconButton(symbol: v.external != nil ? "camera" : v.source?.kind == .camera ? "video" : "display",
                                           label: v.external.map { "\($0) · \(URL(fileURLWithPath: v.name).lastPathComponent)" } ?? v.name,
                                           tint: currentVideo == v.name ? Theme.text : Theme.chipText) { load(v.name) }
                            }
                        }
                        .padding(2).background(RoundedRectangle(cornerRadius: 7).fill(Color(hex: 0x0B0B0D, opacity: 0.72))).padding(10)
                    }
                }
                if !thumbs.isEmpty {
                    Filmstrip(thumbs: thumbs, duration: take.durationSeconds ?? 1, playback: playback, scrub: scrub)
                }
                if let segs = segments?.segments, !segs.isEmpty {
                    SegmentBar(segments: segs, duration: take.durationSeconds ?? segs.last?.end ?? 1, playback: playback, scrub: scrub)
                }
                HStack(spacing: 8) {
                    Text(String(format: "%03d", take.number)).font(Theme.mono(13, .medium))
                    Text(model.duration(take.durationSeconds ?? 0)).font(Theme.mono(12)).foregroundStyle(Theme.muted)
                    if let segs = segments?.segments, segs.contains(where: { $0.kind != .silence }) {
                        Theme.line.frame(width: 1, height: 16)
                        Group {
                            // Their keys are with the other editor keys, which can be switched off together.
                            Button { jump(-1) } label: { Image(systemName: "backward.end").frame(width: 24, height: 24) }
                                .tooltip("Previous segment  [").accessibilityLabel("Previous segment")
                            Button { jump(1) } label: { Image(systemName: "forward.end").frame(width: 24, height: 24) }
                                .tooltip("Next segment  ]").accessibilityLabel("Next segment")
                            Button { jump(1, goodOnly: true) } label: { Image(systemName: "forward.end.fill").foregroundStyle(Theme.green).frame(width: 24, height: 24) }
                                .tooltip("Next good take  ⇧]").accessibilityLabel("Next good take")
                        }
                        .buttonStyle(.plain).foregroundStyle(Theme.muted).font(.system(size: 12, weight: .medium)).contentShape(Rectangle())
                    }
                    Spacer()
                    IconButton(symbol: "checkmark", label: "Good · G", tint: take.rating == .good ? Theme.green : Theme.muted) { model.rate(take, .good) }
                    IconButton(symbol: "xmark", label: "Bad · B", tint: take.rating == .bad ? Theme.red : Theme.muted) { model.rate(take, .bad) }
                    IconButton(symbol: "trash", label: active ? "Stop recording before moving it to the Trash" : "Move to Trash…") { model.pendingTrash = take }
                        .disabled(active)
                    Theme.line.frame(width: 1, height: 16)
                    IconButton(symbol: "folder", label: "Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                }
                .padding(.horizontal, 12).frame(height: 48)
                .background(Theme.panel)
            }
            side
        }
        .background(editorKeys)
        .onAppear {
            loadAll()
            // `now` is take time (seconds from t0): the playing file's time plus its offset (external angles).
            timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { t in
                MainActor.assumeIsolated {
                    now = (t.seconds.isFinite ? t.seconds : 0) + currentOffset
                    syncFollowers()
                }
            }
        }
        // Cancelled when another take is opened or the file changes: no frames are decoded for a view that is gone.
        .task(id: thumbSource) { await loadThumbs() }
        // Saved (it was being recorded when it was opened): now there is something to play.
        .onChange(of: take.status) { loadAll() }
        .onChange(of: take.pipeline) { old, new in
            // Finished (or failed) while open: pick up the new transcript and summary.
            if PipelineStatus.running.contains(old ?? ""), !PipelineStatus.running.contains(new ?? "") {
                transcript = try? Transcript.load(folder)
                summary = try? String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8)
                segments = TakeSegments.load(folder)
            }
        }
        .onDisappear {
            player.pause()
            for f in followers.values { f.pause() }
            if let timeObserver { player.removeTimeObserver(timeObserver) }
        }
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
                if let segs = segments?.segments.filter({ $0.kind != .silence }), !segs.isEmpty {
                    Theme.line.frame(height: 1)
                    SegmentList(segments: segs, playback: playback) { t in seek(t); player.play() }
                }
                if let words = transcript?.words, !words.isEmpty {
                    Theme.line.frame(height: 1)
                    TranscriptText(words: words) { t in seek(t); player.play() }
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
    /// This take is being recorded right now.
    var active: Bool { model.isRecording(take) }

    /// What happened with this take's transcript and summary, and a way to (re)run it.
    @ViewBuilder var transcriptStatus: some View {
        let p = take.pipeline
        let failed = p == PipelineStatus.interrupted || (p?.hasPrefix(PipelineStatus.failedPrefix) ?? false) || (p == PipelineStatus.done && take.titleError != nil)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if running { ProgressView().controlSize(.mini) }
                Text(statusLine).font(Theme.ui(11)).foregroundStyle(failed ? Theme.amber : Theme.muted)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if running && model.canCancelTranscription(take) {
                Button { model.cancelTranscription(take) } label: { Label("Cancel", systemImage: "xmark.circle") }
                    .controlSize(.small)
                    .tooltip("Stops this take's transcription; it can be run again later")
            }
            if !running && !active {
                Button { model.transcribe([take]) } label: {
                    Label(failed ? "Retry" : p == nil ? "Transcribe" : "Re-transcribe", systemImage: "text.bubble")
                }
                .controlSize(.small)
                .tooltip("Runs transcription and the title again with the providers chosen in Settings (⌘,)")
            }
        }
    }

    var statusLine: String {
        switch take.pipeline {
        case PipelineStatus.done?:
            let by = transcript.map { "Transcribed by \(Providers.info($0.provider)?.name ?? $0.provider)" } ?? "Transcribed"
            if let e = take.titleError { return by + ". The title failed: \(e)" }
            return summary == nil ? by + ". No title: no title provider was available, or the take was too short." : by + "."
        case PipelineStatus.noSpeech?:
            return "No speech detected" + (transcript.map { " (\(Providers.info($0.provider)?.name ?? $0.provider))" } ?? "") + "."
        default:
            return PipelineLabel.text(take.pipeline)
        }
    }

    // MARK: All angles

    var angleGrid: some View {
        GeometryReader { g in
            let n = videos.count
            let cols = n <= 1 ? 1 : n <= 4 ? 2 : 3
            let rows = Int((Double(n) / Double(cols)).rounded(.up))
            let w = g.size.width / CGFloat(cols), h = g.size.height / CGFloat(rows)
            VStack(spacing: 2) {
                ForEach(0..<rows, id: \.self) { r in
                    HStack(spacing: 2) {
                        ForEach(videos.indices.filter { $0 / cols == r }, id: \.self) { i in
                            let v = videos[i]
                            let isMain = v.name == currentVideo
                            PlayerView(player: isMain ? player : (followers[v.name] ?? player), file: folder.appendingPathComponent(v.name),
                                       controls: isMain)
                                .background(Color.black)
                                .overlay(alignment: .topLeading) { Chip(text: v.external ?? URL(fileURLWithPath: v.name).deletingPathExtension().lastPathComponent).padding(6) }
                                .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(isMain ? Theme.blue : .clear, lineWidth: 2))
                                .frame(width: w - 2, height: h - 2)
                                .onTapGesture { if !isMain { makeMain(v.name) } }
                                .accessibilityElement(children: .ignore).accessibilityAddTraits(isMain ? [.isButton, .isSelected] : .isButton)
                                .accessibilityLabel("Angle \(v.external ?? URL(fileURLWithPath: v.name).deletingPathExtension().lastPathComponent)")
                                .accessibilityAction { if !isMain { makeMain(v.name) } }
                                .tooltip(isMain ? "Plays the sound; the others follow it" : "Click to hear this angle")
                        }
                    }
                }
            }
        }
        .frame(minHeight: 200)
    }

    func setMulti(_ on: Bool) {
        multi = on
        for f in followers.values { f.pause() }
        followers = [:]
        guard on else { return }
        for v in videos where v.name != currentVideo {
            let p = AVPlayer(url: folder.appendingPathComponent(v.name))
            p.isMuted = true
            p.automaticallyWaitsToMinimizeStalling = false
            followers[v.name] = p
        }
        syncFollowers(force: true)
    }

    /// The clicked angle becomes the one with sound and controls; the old one becomes a follower.
    func makeMain(_ name: String) {
        load(name)
        setMulti(true)
    }

    /// Followers copy the main player's play/pause and stay within 0.15 s of its position (in take time).
    func syncFollowers(force: Bool = false) {
        guard multi else { return }
        let takeTime = now
        for v in videos where v.name != currentVideo {
            guard let f = followers[v.name] else { continue }
            let want = max(0, takeTime - (v.offset ?? 0))
            let have = f.currentTime().seconds
            if force || !have.isFinite || abs(have - want) > 0.15 {
                f.seek(to: CMTime(seconds: want, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            if f.rate != player.rate { f.rate = player.rate }
        }
    }

    // MARK: Thumbnails

    /// The movie the filmstrip is cut from: nil until the take's files are known, and while they can't be opened.
    var thumbVideo: TakeManifest.File? {
        snapshotting || active ? nil : videos.first(where: { $0.source?.kind == .camera }) ?? videos.first
    }
    var thumbSource: URL? { thumbVideo.map { folder.appendingPathComponent($0.name) } }

    /// About two dozen frames across the take (nearest keyframes, small): cached per file.
    func loadThumbs() async {
        guard let v = thumbVideo, let url = thumbSource else { return }
        let duration = take.durationSeconds ?? 0
        if let cached = ThumbCache.get(url) { thumbs = cached; return }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.maximumSize = CGSize(width: 240, height: 240)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        let count = 24
        let times = (0..<count).map { CMTime(seconds: (Double($0) + 0.5) * duration / Double(count) - (v.offset ?? 0), preferredTimescale: 600) }
        // cancelAllCGImageGeneration may be called from any thread; the generator is otherwise used only here.
        nonisolated(unsafe) let generator = gen
        let out = await withTaskCancellationHandler {
            var out: [CGImage] = []
            for await r in generator.images(for: times) { if let img = try? r.image { out.append(img) } }
            return out
        } onCancel: { generator.cancelAllCGImageGeneration() }
        // A strip cut short by a cancel is not kept.
        guard !Task.isCancelled else { return }
        ThumbCache.set(url, out)
        thumbs = out
    }

    /// Seconds from take t0 to the playing file's first frame (0 for files this app recorded).
    var currentOffset: Double { videos.first { $0.name == currentVideo }?.offset ?? 0 }

    /// Seeks to a take time (the playing file may start later or earlier than the take).
    func seek(_ t: Double) {
        player.seek(to: CMTime(seconds: max(0, t - currentOffset), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        now = t
    }

    @State private var scrubResume: Float?

    /// Click or drag on the filmstrip / segment bar: playback pauses while dragging, the picture follows the pointer,
    /// and play resumes on release if it was playing. nil = released.
    func scrub(_ t: Double?) {
        guard let t else {
            if let r = scrubResume, r != 0 { player.rate = r }
            scrubResume = nil
            return
        }
        if scrubResume == nil { scrubResume = player.rate; player.pause() }
        let clamped = min(max(0, t), take.durationSeconds ?? t)
        // Loose tolerance while dragging keeps up with the pointer; the last position is exact.
        player.seek(to: CMTime(seconds: max(0, clamped - currentOffset), preferredTimescale: 600),
                    toleranceBefore: CMTime(seconds: 0.04, preferredTimescale: 600), toleranceAfter: CMTime(seconds: 0.04, preferredTimescale: 600))
        now = clamped
    }

    /// Editor keys: ←/→ one frame, ⇧←/⇧→ one second, J/K/L reverse / pause / forward (L again = faster).
    @ViewBuilder var editorKeys: some View {
        Group {
            Button("") { player.pause(); player.currentItem?.step(byCount: -1) }.keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { player.pause(); player.currentItem?.step(byCount: 1) }.keyboardShortcut(.rightArrow, modifiers: [])
            Button("") { seek(max(0, now - 1)) }.keyboardShortcut(.leftArrow, modifiers: .shift)
            Button("") { seek(now + 1) }.keyboardShortcut(.rightArrow, modifiers: .shift)
            Button("") { player.rate = player.rate < 0 ? max(player.rate * 2, -8) : -1 }.keyboardShortcut("j", modifiers: [])
            Button("") { player.pause() }.keyboardShortcut("k", modifiers: [])
            Button("") { player.rate = player.rate > 0 ? min(player.rate * 2, 8) : 1 }.keyboardShortcut("l", modifiers: [])
            Button("") { jump(-1) }.keyboardShortcut("[", modifiers: [])
            Button("") { jump(1) }.keyboardShortcut("]", modifiers: [])
            Button("") { jump(1, goodOnly: true) }.keyboardShortcut("]", modifiers: .shift)
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true).disabled(!keys)
    }

    /// Previous / next segment start from the playhead (skipping silence), or the next good one.
    func jump(_ dir: Int, goodOnly: Bool = false) {
        let segs = (segments?.segments ?? []).filter { $0.kind != .silence && (!goodOnly || $0.kind == .good) }
        if dir > 0, let next = segs.first(where: { $0.start > now + 0.3 }) { seek(next.start) }
        if dir < 0, let prev = segs.last(where: { $0.start < now - 1 }) { seek(prev.start) }
    }

    func loadAll() {
        segments = TakeSegments.load(folder)
        manifest = try? TakeManifest.load(folder)
        transcript = try? Transcript.load(folder)
        summary = try? String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8)
        // Half-written movies are not opened: no player, no frame grabs. It loads when the take is saved.
        guard !active else { return }
        if let v = videos.first(where: { $0.source?.kind == .camera }) ?? videos.first {
            load(v.name)
            // Only snapshots show the poster, and grabbing it blocks the main thread.
            if snapshotting {
                let gen = AVAssetImageGenerator(asset: AVURLAsset(url: folder.appendingPathComponent(v.name)))
                gen.maximumSize = CGSize(width: 1280, height: 1280)
                gen.appliesPreferredTrackTransform = true
                // Synchronous on purpose (a snapshot is rendered right after): the callback comes on another queue.
                let done = DispatchSemaphore(value: 0), image = Locked<CGImage?>(nil)
                gen.generateCGImageAsynchronously(for: CMTime(seconds: 1, preferredTimescale: 600)) { img, _, _ in
                    image.mutate { $0 = img }
                    done.signal()
                }
                done.wait()
                poster = image.value
            }
        }
    }

    /// Switches angle and keeps the position in take time: this app's files share t0; external clips carry an offset.
    func load(_ name: String) {
        let takeTime = player.currentTime().seconds.isFinite ? player.currentTime().seconds + currentOffset : 0
        player.replaceCurrentItem(with: AVPlayerItem(url: folder.appendingPathComponent(name)))
        currentVideo = name
        // A little tolerance after: older takes' camera track starts a frame after 0:00, and an exact seek to 0 shows black.
        player.seek(to: CMTime(seconds: max(0, takeTime - currentOffset), preferredTimescale: 600), toleranceBefore: .zero,
                    toleranceAfter: CMTime(seconds: 0.05, preferredTimescale: 600))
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
    var controls = true
    func makeNSView(context: Context) -> RevealingPlayerView {
        let v = RevealingPlayerView()
        v.player = player
        // Inline, not floating: the floating controls' auxiliary bar loops on layout in a short drawer and crashes AppKit.
        v.controlsStyle = controls ? .inline : .none
        v.showsFullScreenToggleButton = true
        v.allowsMagnification = true
        v.file = file
        return v
    }
    func updateNSView(_ v: RevealingPlayerView, context: Context) {
        if v.player !== player { v.player = player }
        let style: AVPlayerViewControlsStyle = controls ? .inline : .none
        if v.controlsStyle != style { v.controlsStyle = style }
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
    private final class Entry { let key: String; let title: String?; init(_ key: String, _ title: String?) { self.key = key; self.title = title } }
    /// Bounded, and safe from any thread (titles are read off the main thread).
    nonisolated(unsafe) private static let cache: NSCache<NSString, Entry> = { let c = NSCache<NSString, Entry>(); c.countLimit = 2000; return c }()

    /// The title read last for this take, without touching the disk.
    static func remembered(folder: URL) -> String? { cache.object(forKey: folder.path as NSString)?.title }

    static func title(folder: URL, pipeline: String?) -> String? {
        let summaryURL = folder.appendingPathComponent("summary.md")
        let stamp = ((try? summaryURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970).map { "\($0)" } ?? "none"
        let key = stamp + (pipeline ?? "")
        if let c = cache.object(forKey: folder.path as NSString), c.key == key { return c.title }
        var title: String?
        if let s = try? String(contentsOf: summaryURL, encoding: .utf8) {
            title = SummaryText.title(s) ?? SummaryText.firstSentence(s).map { short($0, 60) }
        }
        if title == nil, let t = try? Transcript.load(folder), !t.text.isEmpty {
            title = "“" + short(t.text, 48) + "”"
        }
        cache.setObject(Entry(key, title), forKey: folder.path as NSString)
        return title
    }

    static func short(_ s: String, _ n: Int) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > n else { return t }
        let cut = t.prefix(n)
        return String(cut[..<(cut.lastIndex(of: " ") ?? cut.endIndex)]) + "…"
    }
}

/// The take's segments as a colored strip under the player: green = good attempt, amber = earlier attempt / flub,
/// grey = chatter, faint = no dialogue. Hover for the label, click to jump there.
struct SegmentBar: View {
    let segments: [TakeSegments.Segment]
    let duration: Double
    let playback: Playback
    let scrub: (Double?) -> Void
    @State private var hover: Int?

    static func color(_ k: TakeSegments.Segment.Kind) -> Color {
        switch k {
        case .good: Theme.green
        case .alt: Theme.amber
        case .chatter: Color(hex: 0x6E6E76)
        case .silence: Theme.line
        }
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let x = { (t: Double) in CGFloat(t / max(duration, 0.001)) * w }
            ZStack(alignment: .topLeading) {
                Theme.bg
                ForEach(Array(segments.enumerated()), id: \.offset) { i, s in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Self.color(s.kind).opacity(hover == i ? 1 : (s.kind == .silence ? 0.6 : 0.75)))
                        .frame(width: max(2, x(s.end) - x(s.start) - 1), height: hover == i ? 12 : 8)
                        .offset(x: x(s.start), y: hover == i ? 3 : 5)
                }
                PlayheadLine(playback: playback, duration: duration, width: w, height: 18)
                if let i = hover, segments.indices.contains(i) {
                    let s = segments[i]
                    Text("\(String(format: "%d:%02d", Int(s.start) / 60, Int(s.start) % 60))  \(s.label)")
                        .font(Theme.ui(11)).foregroundStyle(Theme.text).lineLimit(1)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Theme.hover))
                        .fixedSize()
                        .offset(x: min(max(0, x(s.start)), max(0, w - 260)), y: -22)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let p) = phase {
                    let t = Double(p.x / max(w, 1)) * duration
                    hover = segments.firstIndex { t >= $0.start && t < $0.end }
                } else { hover = nil }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in scrub(Double(v.location.x / max(w, 1)) * duration) }
                .onEnded { _ in scrub(nil) })
        }
        .frame(height: 18)
        .padding(.horizontal, 12).padding(.top, 6)
        .background(Theme.panel)
        .zIndex(1)
    }
}

/// Frames from the take under the player; click to jump there.
struct Filmstrip: View {
    let thumbs: [CGImage]
    let duration: Double
    let playback: Playback
    let scrub: (Double?) -> Void
    @State private var dragging = false
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(thumbs.indices, id: \.self) { i in
                        Image(decorative: thumbs[i], scale: 1).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: g.size.width / CGFloat(thumbs.count), height: g.size.height).clipped()
                    }
                }
                .opacity(0.85)
                PlayheadLine(playback: playback, duration: duration, width: g.size.width)
                if dragging { ScrubTime(playback: playback, duration: duration, width: g.size.width) }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in dragging = true; scrub(Double(v.location.x / max(g.size.width, 1)) * duration) }
                .onEnded { _ in dragging = false; scrub(nil) })
            .hoverCursor(.resizeLeftRight)
        }
        .frame(height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .padding(.horizontal, 12).padding(.top, 6)
        .background(Theme.panel)
    }
}

/// A take's player and where it is. The player is made when first used.
@MainActor @Observable
final class Playback {
    @ObservationIgnored lazy var player = AVPlayer()
    /// Take time (seconds from t0).
    var now: Double = 0
}

/// The playhead over the filmstrip and the segment bar. It reads the time itself, so it is all that redraws as the
/// take plays.
struct PlayheadLine: View {
    let playback: Playback
    let duration: Double
    let width: CGFloat
    var height: CGFloat? = nil
    var body: some View {
        Rectangle().fill(Theme.text).frame(width: 2, height: height)
            .offset(x: min(max(0, CGFloat(playback.now / max(duration, 0.001)) * width - 1), width - 2))
    }
}

/// The time under the pointer while dragging on the filmstrip.
struct ScrubTime: View {
    let playback: Playback
    let duration: Double
    let width: CGFloat
    var body: some View {
        let now = playback.now
        let x = min(max(0, CGFloat(now / max(duration, 0.001)) * width - 1), width - 2)
        Text(String(format: "%d:%02d.%02d", Int(now) / 60, Int(now) % 60, Int((now * 100).truncatingRemainder(dividingBy: 100))))
            .font(Theme.mono(10, .medium)).padding(.horizontal, 4).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 3).fill(Color.black.opacity(0.75)))
            .fixedSize()
            .offset(x: min(max(0, x - 24), width - 60), y: -12)
    }
}

/// The take's segments as a list beside the transcript; the one playing is lit. Click to play from there.
struct SegmentList: View {
    let segments: [TakeSegments.Segment]
    let playback: Playback
    let play: (Double) -> Void
    var body: some View {
        let now = playback.now
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                let current = now >= seg.start && now < seg.end
                Button { play(seg.start) } label: {
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 2).fill(SegmentBar.color(seg.kind)).frame(width: 4, height: 14)
                        Text(String(format: "%d:%02d", Int(seg.start) / 60, Int(seg.start) % 60)).font(Theme.mono(10)).foregroundStyle(Theme.muted)
                        Text(seg.label).font(Theme.ui(11)).lineLimit(1)
                            .foregroundStyle(seg.kind == .good ? Theme.text : Theme.muted)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(current ? Theme.hover : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// In-memory thumbnails per file for this run: the strips of the takes looked at last (about 3 MB each).
enum ThumbCache {
    private final class Strip { let images: [CGImage]; init(_ images: [CGImage]) { self.images = images } }
    nonisolated(unsafe) private static let store: NSCache<NSURL, Strip> = { let c = NSCache<NSURL, Strip>(); c.countLimit = 12; return c }()
    static func get(_ u: URL) -> [CGImage]? { store.object(forKey: u as NSURL)?.images }
    static func set(_ u: URL, _ v: [CGImage]) { store.setObject(Strip(v), forKey: u as NSURL) }
}
