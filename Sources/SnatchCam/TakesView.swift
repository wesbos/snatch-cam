import AVKit
import SnatchCore
import SwiftUI

enum TakeFilter: String, CaseIterable { case all, good, bad, unrated }

/// Review takes: list with rating filters, player with angle switch, transcript + summary; G / B to rate.
struct TakesView: View {
    @Bindable var model: AppModel
    @State private var filter: TakeFilter = .all
    @State private var selectedID: Int?
    @State private var search = ""
    @State private var hits: Set<Int>?
    @Environment(\.dismiss) private var dismiss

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
                IconButton(symbol: "chevron.left", label: "Back to Record") { dismiss() }
                Text(model.project?.name ?? "").font(Theme.ui(13, .medium))
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(Theme.muted)
                    TextField("Search what you said", text: $search).textFieldStyle(.plain).font(Theme.ui(12))
                        .onSubmit(runSearch)
                        .onChange(of: search) { if search.isEmpty { hits = nil } }
                }
                .padding(.horizontal, 8).frame(width: 260, height: 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bg))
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
        .frame(minWidth: 1100, minHeight: 680)
        .background(Theme.bg)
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
        let folder = URL(fileURLWithPath: take.folder)
        if let s = try? String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8),
           let line = s.split(separator: "\n").first(where: { !$0.hasPrefix("#") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return String(line)
        }
        return take.startedAt?.formatted(date: .abbreviated, time: .shortened) ?? ""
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
                    if take.pipeline == "transcribing" || take.pipeline == "summarizing" {
                        ProgressView().controlSize(.mini).help("Transcribing")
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
                        PlayerView(player: player).background(Color.black)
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
                    IconButton(symbol: "trash", label: "Move to Trash") { model.trash(take) }
                    Theme.line.frame(width: 1, height: 16)
                    IconButton(symbol: "folder", label: "Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                }
                .padding(.horizontal, 12).frame(height: 48)
                .background(Theme.panel)
            }
            side
        }
        .onAppear(perform: loadAll)
        .onDisappear { player.pause() }
    }

    @State private var currentVideo = ""

    var side: some View {
        MaybeScroll {
            VStack(alignment: .leading, spacing: 14) {
                if let summary {
                    Text(.init(summary)).font(Theme.ui(12)).textSelection(.enabled)
                } else {
                    Text(take.pipeline.map { $0.hasPrefix("failed") ? $0 : "Transcribing…" } ?? "No transcript").font(Theme.ui(12)).foregroundStyle(Theme.muted)
                }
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
        .frame(width: 340)
        .background(Theme.panel)
        .overlay(alignment: .leading) { Theme.line.frame(width: 1) }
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
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = .floating
        v.showsFullScreenToggleButton = true
        v.allowsMagnification = true
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {
        if v.player !== player { v.player = player }
    }
}
