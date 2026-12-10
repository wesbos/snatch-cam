import SnatchCore
import AppKit
import SwiftUI

struct MainView: View {
    @Bindable var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var windowHeight: CGFloat = 0

    /// The tallest the drawer may be in this window: the header, footer and a strip of previews stay. The saved
    /// height is the user's choice and is kept; a small window only shows less of it.
    var drawerLimit: Double { windowHeight > 0 ? max(220, Double(windowHeight) - 38 - 64 - 9 - 180) : 900 }

    var body: some View {
        VStack(spacing: 0) {
            Header(model: model)
            HStack(spacing: 0) {
                Sidebar(model: model)
                VStack(spacing: 0) {
                    Previews(model: model)
                    if !model.cards.isEmpty { CardBanner(model: model) }
                    // Its own bar: "Take 003 saved" must not cover it. Closing it hides the text, not the problem.
                    if let err = model.monitorErrorShown, !model.recording {
                        MessageBar(text: "Previews and meters are off: \(err)", problems: [], warning: true,
                                   retry: model.permissionsMissing ? nil : { model.retryMonitoring() }) { model.monitorErrorDismissed = err }
                    }
                    if let msg = model.message { MessageBar(text: msg, problems: model.lastProblems) { model.message = nil } }
                }
            }
            if model.takesPlacement == .drawer {
                DrawerHandle(height: $model.drawerHeight, limit: drawerLimit)
                TakesView(model: model, placement: .drawer).frame(height: min(model.drawerHeight, drawerLimit))
            }
            Footer(model: model)
        }
        .background(Theme.bg)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { windowHeight = $0 }
        .ignoresSafeArea(.container, edges: .top)   // the header is the title bar
        .onChange(of: model.takesPlacement) { old, new in
            if new == .window { openWindow(id: "takes"); model.takesPrefersWindow = true }
            if new == .drawer { model.takesPrefersWindow = false }
            if old == .window && new != .window { dismissWindow(id: "takes") }
        }
        .onAppear { model.mainWindowOpen = true }
        .onDisappear { model.mainWindowOpen = false }
        .task {
            let a = CommandLine.arguments
            if let i = a.firstIndex(of: "--open"), i + 1 < a.count, a[i + 1] == "settings" { openSettings() }
        }
        .foregroundStyle(Theme.text)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Header

struct Header: View {
    @Bindable var model: AppModel
    var body: some View {
        HStack(spacing: 6) {
            ProjectTabs(model: model)
            if model.recording, let n = model.takeNumber {
                HStack(spacing: 6) {
                    Circle().fill(model.live ? Theme.red : Theme.amber).frame(width: 7, height: 7)
                    Text(model.live ? "Take \(n)" : "Take \(n) starting").font(Theme.mono(12)).foregroundStyle(model.live ? Theme.redText : Theme.amber)
                }
                .padding(.leading, 6)
            }
            // Empty title-bar space still drags the window.
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                .gesture(WindowDragGesture())
            if let port = model.mcpPort {
                HStack(spacing: 4) {
                    Image(systemName: "powerplug").font(.system(size: 12))
                    Circle().fill(Theme.green).frame(width: 6, height: 6)
                }
                .foregroundStyle(Theme.muted).frame(height: 28).padding(.horizontal, 6)
                .tooltip("MCP server on 127.0.0.1:\(port) — agents connect with `snatch mcp`")
            }
            if model.permissionsMissing {
                IconButton(symbol: "lock.shield", label: "Permissions needed", tint: Theme.amber) { model.showPermissions = true }
            }
            IconButton(symbol: model.previewsOn ? "eye" : "eye.slash", label: model.previewsOn ? "Hide previews ⌘\\" : "Show previews ⌘\\",
                       tint: model.previewsOn ? Theme.muted : Theme.amber) { model.previewsOn.toggle() }
            IconButton(symbol: "film.stack", label: "Takes ⌘T", tint: model.showTakes ? Theme.text : Theme.muted, badge: "\(model.takes.count)") { model.showTakes.toggle() }
            IconButton(symbol: "folder.badge.gearshape", label: "Open project folder") {
                if let f = model.project?.folder { NSWorkspace.shared.open(URL(fileURLWithPath: f)) }
            }
        }
        .padding(.leading, 78).padding(.trailing, 8)   // room for the traffic lights, in the title bar row
        .frame(height: 38)
        .background(Theme.panel)
        .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
    }
}

// MARK: - Sidebar

struct Sidebar: View {
    @Bindable var model: AppModel
    var body: some View {
        MaybeScroll {
            VStack(alignment: .leading, spacing: 0) {
                group("display", "Displays", model.catalog.filter { $0.kind == .display })
                group("video", "Cameras", model.catalog.filter { $0.kind == .camera })
                group("mic", "Audio", model.catalog.filter { $0.kind == .microphone } + model.catalog.filter { $0.kind == .systemAudio })
            }
            .padding(.bottom, 12)
        }
        .frame(width: 256)
        .background(Theme.panel)
        .overlay(alignment: .trailing) { Theme.line.frame(width: 1) }
    }

    @ViewBuilder func group(_ symbol: String, _ label: String, _ sources: [SourceInfo]) -> some View {
        Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(Theme.muted)
            .frame(height: 28).padding(.leading, 16).padding(.top, 10)
            .tooltip(label).accessibilityLabel(label)
        ForEach(sources.filter { !model.isHidden($0) }, id: \.id) { s in SourceRow(model: model, source: s) }
        let hidden = sources.filter { model.isHidden($0) }
        if !hidden.isEmpty { HiddenSources(model: model, sources: hidden) }
    }
}

/// "+ 2 hidden" under a group; opens a list to show them again.
struct HiddenSources: View {
    @Bindable var model: AppModel
    let sources: [SourceInfo]
    @State private var open = false
    var body: some View {
        Button { open = true } label: {
            Text("+ \(sources.count) hidden").font(Theme.ui(10)).foregroundStyle(Theme.faint)
                .padding(.leading, 44).frame(height: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $open, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Hidden").font(Theme.ui(11, .semibold)).foregroundStyle(Theme.muted).padding(.bottom, 4)
                ForEach(sources, id: \.id) { s in
                    HStack(spacing: 10) {
                        Text(SourceRow.shortName(s)).font(Theme.ui(12)).lineLimit(1)
                        Spacer(minLength: 16)
                        Button("Show") { model.setHidden(s, false); if sources.count == 1 { open = false } }.controlSize(.small)
                    }
                    .frame(minHeight: 26)
                }
            }
            .padding(12).frame(minWidth: 240)
        }
    }
}

struct SourceRow: View {
    @Bindable var model: AppModel
    let source: SourceInfo
    @State private var hover = false
    @State private var showSettings = false

    var output: SceneOutput? { model.output(for: source) }
    var armed: Bool { output != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Button { model.toggle(source) } label: {
                    ZStack {
                        Circle().strokeBorder(armed ? Theme.red : Theme.off, lineWidth: 1.5)
                        if armed { Circle().fill(Theme.red).frame(width: 8, height: 8) }
                    }
                    .frame(width: 18, height: 18)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(model.recording)
                .tooltip(armed ? "Disarm \(source.name): stop recording it" : "Arm \(source.name): record it to its own file")
                .accessibilityLabel("\(armed ? "Disarm" : "Arm") \(source.name)")

                VStack(alignment: .leading, spacing: 1) {
                    Text(shortName).font(Theme.ui(13, .medium)).foregroundStyle(armed ? Theme.text : source.unavailable != nil ? Theme.faint : Theme.muted)
                        .lineLimit(1).truncationMode(.tail)
                    if let why = source.unavailable {
                        Text(why).font(Theme.ui(10)).foregroundStyle(armed ? Theme.amber : Theme.faint).lineLimit(1)
                    }
                    if let o = output, model.unheardMics.contains(where: { $0.name == o.name }) {
                        Label("Not heard yet: say something", systemImage: "mic.badge.xmark").font(Theme.ui(10)).foregroundStyle(Theme.amber).lineLimit(1)
                    }
                    // The file it records to, once armed (several of a kind are told apart by this).
                    if let o = output {
                        Text(o.name + (o.isVideo ? ".mov" : ".wav")).font(Theme.mono(10)).foregroundStyle(Theme.faint).lineLimit(1)
                        if o.isAudio { MeterBar(model: model, name: o.name, height: 2).padding(.top, 3).padding(.bottom, 2) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if armed, let tier = model.matchTier(source), tier != .exact {
                    Image(systemName: "link").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.blue)
                        .tooltip("Device moved; found again by \(tier == .vendorModel ? "model" : "name")")
                }
                Text(spec).font(Theme.mono(11)).foregroundStyle(Theme.muted)
                // Always there (only brighter under the pointer): a control that exists only on hover cannot be reached
                // from the keyboard or by VoiceOver.
                if let o = output, !model.recording {
                    Button { showSettings = true } label: { more }
                        .buttonStyle(.plain)
                        .tooltip("\(source.name) settings")
                        .accessibilityLabel("\(shortName) settings")
                        .popover(isPresented: $showSettings, arrowEdge: .trailing) { SourceSettings(model: model, key: o.key) }
                } else if output == nil {
                    Menu { Button("Hide \(shortName)") { model.setHidden(source, true) } } label: { more }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .tooltip("More for \(source.name)")
                        .accessibilityLabel("More for \(shortName)")
                }
            }
            .frame(minHeight: 32)
            .tooltip(source.unavailable.map { "\($0): it's listed, but sends no video until it's open" } ?? "")
            .contextMenu {
                Button("Hide \(shortName)") { model.setHidden(source, true) }
                    .disabled(armed)
                if armed { Text("Disarm it to hide it") }
            }
            if let o = output, o.isVideo, !model.scene.audios.isEmpty {
                AudioRoute(model: model, video: o).padding(.leading, 28).padding(.bottom, 6)
            }
        }
        .padding(.leading, 10).padding(.trailing, 12)
        .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Theme.rowHover : .clear))
        .padding(.horizontal, 6)
        .onHover { hover = $0 }
    }

    var more: some View {
        Image(systemName: "ellipsis").font(.system(size: 12, weight: .bold)).foregroundStyle(hover || showSettings ? Theme.muted : Theme.faint)
            .frame(width: 22, height: 22).contentShape(Rectangle())
    }

    var shortName: String { Self.shortName(source) }

    /// "Volt 1", "MacBook Pro Mic", "CAP 4K", "System".
    static func shortName(_ source: SourceInfo) -> String {
        if source.kind == .systemAudio { return "System" }
        return source.name.replacingOccurrences(of: "Live Streamer ", with: "").replacingOccurrences(of: " Microphone", with: " Mic")
            .replacingOccurrences(of: " Camera", with: "")
    }

    /// "5K·60", "4K", "↻" for rotated displays.
    var spec: String {
        let nums = source.detail.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        switch source.kind {
        case .display:
            guard nums.count >= 3 else { return "" }
            let k = Self.resolution(max(nums[0], nums[1]))
            return "\(k)·\(nums[2])" + (source.detail.contains("rotated") ? " ↻" : "")
        case .camera:
            guard nums.count >= 2 else { return "" }
            return Self.resolution(max(nums[0], nums[1]))
        default: return ""
        }
    }

    static func resolution(_ longEdge: Int) -> String {
        switch longEdge {
        case 5000...: "5K"
        case 3800...: "4K"
        case 2500...: "1440"
        case 1900...: "1080"
        default: "\(longEdge)"
        }
    }
}

/// Which audio is embedded in a movie: one toggle per audio output. Lit = in this file, in sync with its picture.
/// The audio is always recorded to its own WAV as well; this only decides what the movie carries.
struct AudioRoute: View {
    @Bindable var model: AppModel
    let video: SceneOutput

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: video.audio.isEmpty ? "speaker.slash" : "speaker.wave.2")
                .font(.system(size: 10)).foregroundStyle(video.audio.isEmpty ? Theme.faint : Theme.muted)
                .frame(width: 14)
                .tooltip(video.audio.isEmpty ? "\(video.name).mov has no audio" : "Audio embedded in \(video.name).mov")
            ForEach(model.scene.audios.filter(model.isConnected)) { a in
                let on = video.audio.contains(a.key)
                Button { model.setEmbedded(a, in: video, !on) } label: {
                    HStack(spacing: 3) {
                        Image(systemName: a.kind == .systemAudio ? "desktopcomputer" : "mic").font(.system(size: 9, weight: .semibold))
                        Text(SourceRow.shortName(a.source)).font(Theme.ui(10, .semibold)).lineLimit(1)
                    }
                    .foregroundStyle(on ? Theme.text : Theme.faint)
                    .padding(.horizontal, 6).frame(height: 18)
                    .background(Capsule().fill(on ? Theme.blue.opacity(0.28) : Color.clear))
                    .overlay(Capsule().strokeBorder(on ? Theme.blue.opacity(0.7) : Theme.off, lineWidth: 1))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(model.recording)
                .tooltip(on ? "\(a.source.name) is embedded in \(video.name).mov, in sync. Click to leave it out."
                         : "\(a.source.name) is not in \(video.name).mov (still recorded to \(a.name).wav). Click to embed it.")
                .accessibilityLabel("\(SourceRow.shortName(a.source)) in \(video.name)")
                .accessibilityValue(on ? "on" : "off")
            }
        }
    }
}

// MARK: - Previews

struct Previews: View {
    @Bindable var model: AppModel
    var body: some View {
        grid
            .overlay(alignment: .top) {
                // Only while recording, and only for a mic that hasn't heard a thing 10 s in: the wrong mic, or muted.
                if model.live, model.elapsed >= 10, let m = model.unheardMics.first {
                    HStack(spacing: 10) {
                        Image(systemName: "mic.slash.fill").font(.system(size: 16, weight: .semibold))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(m.device) (\(m.name)) hasn't heard anything yet").font(Theme.ui(13, .semibold))
                            Text("Wrong mic, muted, or gain down?").font(Theme.ui(11))
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Theme.red))
                    .padding(.top, 12)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .combine)
                }
            }
            .overlay {
                // Big countdown: speak when it says "Recording".
                if let c = model.countdown, model.countdownSetting > 0 {
                    VStack(spacing: 6) {
                        Text(c > 0.9 ? "\(Int(c.rounded(.up)))" : "●").font(.system(size: 120, weight: .bold, design: .rounded)).monospacedDigit()
                        Text("Recording starts…").font(Theme.ui(14, .medium))
                    }
                    .foregroundStyle(Theme.amber)
                    .padding(40)
                    .background(RoundedRectangle(cornerRadius: 24).fill(Color.black.opacity(0.55)))
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(c > 0.9 ? "Recording starts in \(Int(c.rounded(.up)))" : "Recording starts")
                }
            }
    }

    var grid: some View {
        GeometryReader { g in
            let tiles = activeTiles
            let (cols, w) = Self.layout(count: tiles.count, in: CGSize(width: g.size.width - 16, height: g.size.height - 16))
            let rows = stride(from: 0, to: tiles.count, by: max(1, cols)).map { Array(tiles[$0..<min($0 + cols, tiles.count)]) }
            VStack(spacing: 8) {
                ForEach(rows, id: \.first?.key) { row in
                    HStack(spacing: 8) {
                        ForEach(row) { o in PreviewTile(model: model, output: o).frame(width: w, height: w * 9 / 16) }
                    }
                }
            }
            .frame(width: g.size.width, height: g.size.height)
            .overlay {
                if tiles.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "record.circle").font(.system(size: 28)).foregroundStyle(Theme.faint)
                        Text(model.project == nil ? "Create a project to start" : "Arm a display or camera on the left")
                            .font(Theme.ui(12)).foregroundStyle(Theme.muted)
                    }
                }
            }
        }
    }

    /// Cameras first, then displays.
    var activeTiles: [SceneOutput] { (model.scene.outputs(.camera) + model.scene.outputs(.display)).filter(model.isConnected) }

    /// The column count that makes 16:9 tiles largest.
    static func layout(count: Int, in size: CGSize) -> (cols: Int, width: CGFloat) {
        guard count > 0 else { return (1, 0) }
        var best = (1, CGFloat(0))
        for cols in 1...count {
            let rows = (count + cols - 1) / cols
            let w = min((size.width - CGFloat(cols - 1) * 8) / CGFloat(cols), ((size.height - CGFloat(rows - 1) * 8) / CGFloat(rows)) * 16 / 9)
            if w > best.1 { best = (cols, w) }
        }
        return best
    }
}

struct PreviewTile: View {
    @Bindable var model: AppModel
    let output: SceneOutput

    var key: String { output.key }
    var isCamera: Bool { output.kind == .camera }
    var visible: Bool { model.previewsOn && !model.previewOff.contains(key) }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10).fill(Theme.tile)
            if visible { TilePicture(model: model, key: key, isCamera: isCamera) } else {
                Image(systemName: "eye.slash").font(.system(size: 26, weight: .light)).foregroundStyle(Theme.faint).accessibilityLabel("Preview off")
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(model.live ? Theme.red.opacity(0.7) : model.preparing ? Theme.amber.opacity(0.6) : Color.white.opacity(0.06),
                                                                     lineWidth: model.live || model.preparing ? 2 : 1))
        .overlay(alignment: .topLeading) { Chip(text: output.name).padding(10) }
        .overlay(alignment: .bottomLeading) { Chip(text: stats, mono: true, color: Theme.chipText).padding(10) }
        .overlay(alignment: .bottomTrailing) { Chip(text: audioText, color: output.audio.isEmpty ? Theme.muted : Theme.chipText).padding(10).tooltip("Audio embedded in \(output.name).mov") }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 2) {
                if isCamera {
                    Menu {
                        Picker("Overlay", selection: $model.grid) {
                            ForEach(GridMode.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Image(systemName: "squareshape.split.3x3").font(.system(size: 13, weight: .medium))
                            .foregroundStyle(model.grid == .off ? Theme.chipText : Theme.blue)
                            .frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .tooltip("Overlay: \(model.grid.title)")
                    .accessibilityLabel("Preview overlay").accessibilityValue(model.grid.title)
                }
                IconButton(symbol: model.previewOff.contains(key) ? "eye.slash" : "eye", label: "Preview", tint: Theme.chipText) {
                    if model.previewOff.contains(key) { model.previewOff.remove(key) } else { model.previewOff.insert(key) }
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color(hex: 0x0B0B0D, opacity: 0.72)))
            .padding(10)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(output.name) preview")
    }

    /// "♪ MIC + SYSTEM", or "no audio".
    var audioText: String {
        let names = output.audio.compactMap { model.scene[$0].map { SourceRow.shortName($0.source) } }
        return names.isEmpty ? "no audio" : "♪ " + names.joined(separator: " + ")
    }

    var stats: String {
        let o = output
        if model.recording, let v = model.health?.video.first(where: { $0.name == o.name }) {
            return String(format: "● %.2f · %d drop%@", model.fps[o.name] ?? v.writtenFPS, v.dropped, v.encoderBacklog > 2 ? " · q\(v.encoderBacklog)" : "")
        }
        let codec = o.codec == .proresProxy ? "PRORES" : o.codec == .proresLT ? "PRORES LT" : o.codec.rawValue.uppercased()
        if isCamera {
            let cam = model.resolved[o.key]?.source
            return "\(cam.map { SourceRow.resolution(Self.longEdge($0.detail)) } ?? "") · \(codec)"
        }
        // A stored size of the wrong length is ignored (as the encoder does), not indexed.
        let size = o.size.flatMap { $0.count == 2 ? "\($0[0])×\($0[1])" : nil } ?? (o.maxLongEdge.map { "≤\($0)" } ?? "native")
        return "\(size) · \(o.fps) · \(codec)"
    }

    static func longEdge(_ detail: String) -> Int {
        let n = detail.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        return n.count >= 2 ? max(n[0], n[1]) : 0
    }
}

/// The live picture in a tile. Its own view: a new frame (12 a second) redraws this and not the tile's chips, menu
/// and border.
struct TilePicture: View {
    let model: AppModel
    let key: String
    let isCamera: Bool
    var body: some View {
        if let img = model.frames[key] {
            Image(decorative: img, scale: 1).resizable().aspectRatio(contentMode: .fit)
                .overlay { if isCamera { GridOverlay(mode: model.grid) } }
        } else {
            ProgressView().controlSize(.small)
        }
    }
}

/// A live level bar. Its own view for the same reason: the meters change 12 times a second, the row or footer
/// around the bar does not.
struct MeterBar: View {
    let model: AppModel
    let name: String
    var height: CGFloat = 4
    var body: some View { LevelBar(dbfs: model.meters[name], height: height) }
}

struct GridOverlay: View {
    let mode: GridMode
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            if mode == .wide || mode == .vertical {
                // The largest centred frame of that shape; everything outside it is dimmed.
                let ratio: CGFloat = mode == .wide ? 16.0 / 9 : 9.0 / 16
                let fw = min(w, h * ratio), fh = fw / ratio
                let frame = CGRect(x: (w - fw) / 2, y: (h - fh) / 2, width: fw, height: fh)
                Path { p in p.addRect(CGRect(x: 0, y: 0, width: w, height: h)); p.addRect(frame) }
                    .fill(Color.black.opacity(0.5), style: FillStyle(eoFill: true))
                Path { p in p.addRect(frame) }.stroke(Color.white.opacity(0.6), lineWidth: 1)
            }
            Path { p in
                switch mode {
                case .thirds:
                    for f in [1.0 / 3, 2.0 / 3] {
                        p.move(to: CGPoint(x: w * f, y: 0)); p.addLine(to: CGPoint(x: w * f, y: h))
                        p.move(to: CGPoint(x: 0, y: h * f)); p.addLine(to: CGPoint(x: w, y: h * f))
                    }
                case .center:
                    p.move(to: CGPoint(x: w / 2, y: 0)); p.addLine(to: CGPoint(x: w / 2, y: h))
                    p.move(to: CGPoint(x: 0, y: h / 2)); p.addLine(to: CGPoint(x: w, y: h / 2))
                    p.addEllipse(in: CGRect(x: w / 2 - 36, y: h / 2 - 36, width: 72, height: 72))
                case .safe:
                    p.addRect(CGRect(x: w * 0.05, y: h * 0.05, width: w * 0.9, height: h * 0.9))
                case .off, .wide, .vertical: break
                }
            }
            .stroke(Color.white.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: mode == .safe ? [4, 3] : []))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Footer

struct Footer: View {
    @Bindable var model: AppModel
    var body: some View {
        HStack(spacing: 20) {
            VStack(spacing: model.scene.audios.count > 2 ? 4 : 7) {
                ForEach(model.scene.audios.filter(model.isConnected).prefix(4)) { a in
                    meter(a.kind == .systemAudio ? "desktopcomputer" : "mic", label: SourceRow.shortName(a.source), a.name)
                        .tooltip("\(SourceRow.shortName(a.source)) → \(a.name).wav")
                }
            }
            .frame(maxWidth: 300)
            Spacer()
            HStack(spacing: 14) {
                Button { model.toggleRecording() } label: {
                    ZStack {
                        Circle().strokeBorder(Theme.text, lineWidth: 2)
                        if model.live { RoundedRectangle(cornerRadius: 3).fill(Theme.red).frame(width: 16, height: 16) }
                        else if model.recording { RoundedRectangle(cornerRadius: 3).fill(Theme.amber).frame(width: 16, height: 16) }
                        else if model.starting { ProgressView().controlSize(.small).tint(Theme.amber) }
                        else if model.stopping { ProgressView().controlSize(.small) }
                        else { Circle().fill(Theme.red).frame(width: 32, height: 32) }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(model.busy || model.project == nil || model.scene.isEmpty)
                .tooltip((model.live ? "Stop recording" : model.recording ? "Cancel before it starts" : "Start recording") + (model.hotKeyWorks ? " ⌥⌘R" : ""))
                .accessibilityLabel(model.recording ? "Stop recording" : "Start recording")
                Group {
                    if model.stopping {
                        Text("Saving…").font(Theme.ui(18, .medium)).foregroundStyle(Theme.muted)
                    } else if model.preparing {
                        Text(model.countdown.map { $0 > 1 ? "in \(Int($0.rounded(.up)))" : "Starting…" } ?? "Getting ready…")
                            .font(Theme.ui(18, .medium)).foregroundStyle(Theme.amber)
                    } else {
                        Text(model.elapsedText).font(Theme.mono(22, .medium)).foregroundStyle(model.live ? Theme.redText : Theme.muted)
                    }
                }
                .frame(minWidth: 140, alignment: .leading)
            }
            Spacer()
            HStack(spacing: 14) {
                let load = model.connectedScene.encoderLoad
                if load > 0 {
                    stat("cpu", "\(Int((load * 100).rounded()))%", tip: Self.loadTip(load),
                         color: load >= 1 ? Theme.red : load > 0.85 ? Theme.amber : Theme.muted)
                }
                if model.recording, let m = model.health?.diskMinutesLeft {
                    stat("internaldrive", m >= 60 ? "\(Int(m / 60))h \(Int(m) % 60)m left" : "\(Int(m))m left",
                         tip: "Recording time left on disk at the current data rate", color: m < 15 ? Theme.red : m < 30 ? Theme.amber : Theme.muted)
                } else if !model.recording, !model.scene.isEmpty {
                    estimate
                }
                health
            }
            .frame(maxWidth: 320, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .frame(height: 64)
        .background(Theme.panel)
        .overlay(alignment: .top) { Theme.line.frame(height: 1) }
    }

    /// Before recording: the size of 10 minutes of every armed output, against free space.
    @ViewBuilder var estimate: some View {
        let perSec = model.connectedScene.estimatedBytesPerSecond
        let tenMin = perSec * 600
        let minutesLeft = model.diskFree.map { Double($0) / max(perSec, 1) / 60 }
        let color = minutesLeft.map { $0 < 10 ? Theme.red : $0 < 30 ? Theme.amber : Theme.muted } ?? Theme.muted
        stat("internaldrive", "≈\(Scene.formatBytes(tenMin))/10m", tip: estimateTip(perSec, minutesLeft), color: color)
    }

    func estimateTip(_ perSec: Double, _ minutesLeft: Double?) -> String {
        var lines = ["Estimated size of 10 minutes with the current outputs:"]
        for b in model.connectedScene.estimatedBreakdown {
            lines.append("  \(b.name)  \(Scene.formatBytes(b.bytesPerSecond * 600))")
        }
        lines.append("Total ≈ \(Scene.formatBytes(perSec * 600)) per 10 min, \(Scene.formatBytes(perSec * 3600)) per hour")
        if let free = model.diskFree, let m = minutesLeft {
            let left = m >= 60 ? "\(Int(m / 60)) h \(Int(m) % 60) min" : "\(Int(m)) min"
            lines.append("\(Scene.formatBytes(Double(free))) free: about \(left) of recording")
            if m < 30 { lines.append("⚠ Low on space for a long take: free some up or move the project to a bigger drive.") }
        }
        return lines.joined(separator: "\n")
    }

    static func loadTip(_ load: Double) -> String {
        let head = "Video encoder load, estimated from the outputs' sizes and frame rates (100% = what this Mac's media engine kept up with in testing)."
        if load >= 1 { return head + "\nOver the limit: frames will queue up and motion can stutter. Lower a display's size to 2560, use 30 fps, or record a screen as ProRes (separate engine, much larger files)." }
        if load > 0.85 { return head + "\nClose to the limit: watch the encoder warnings while recording." }
        return head
    }

    @ViewBuilder func meter(_ symbol: String, label: String, _ name: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(Theme.muted).frame(width: 14)
            Text(label).font(Theme.ui(11)).foregroundStyle(model.unheardMics.contains { $0.name == name } ? Theme.amber : Theme.chipText)
                .lineLimit(1).truncationMode(.tail).frame(width: 96, alignment: .leading)
            MeterBar(model: model, name: name)
        }
    }

    func stat(_ symbol: String, _ text: String, tip: String, color: Color = Theme.muted) -> some View {
        HStack(spacing: 6) { Image(systemName: symbol).font(.system(size: 12)); Text(text).font(Theme.mono(12)).lineLimit(1).fixedSize() }
            .foregroundStyle(color).tooltip(tip)
    }

    @ViewBuilder var health: some View {
        let warnings = model.health?.warnings ?? []
        if !warnings.isEmpty {
            stat("exclamationmark.triangle", "\(warnings.count)", tip: warnings.joined(separator: "\n"), color: Theme.amber)
        } else if model.recording {
            let dropped = model.health?.video.map(\.dropped).reduce(0, +) ?? 0
            stat(dropped == 0 ? "checkmark.circle" : "exclamationmark.circle", "\(dropped) drop",
                 tip: dropped == 0 ? "No dropped frames, encoders keeping up" : "\(dropped) frame\(dropped == 1 ? "" : "s") dropped in this take so far (each file's count is on its preview tile)",
                 color: dropped == 0 ? Theme.green : Theme.red)
        } else if model.permissionsMissing {
            stat("lock.shield", "Not allowed", tip: "\(model.missingPermissions.map(\.title).joined(separator: ", ")) not allowed: open Permissions (shield icon or File › Permissions…)", color: Theme.amber)
        } else if let err = model.monitorError {
            stat("exclamationmark.triangle", "Not monitoring", tip: "Previews and meters are off; Record will try to open the devices itself.\n\(err)", color: Theme.amber)
        } else if model.scene.isEmpty {
            stat("circle.dashed", "No sources", tip: "Arm a display, camera or microphone on the left")
        } else if !model.awayOutputs.isEmpty {
            let away = model.awayOutputs
            stat("exclamationmark.triangle", "\(away.count) away",
                 tip: "Not connected, so not recorded until \(away.count == 1 ? "it is" : "they are") back:\n" + away.map { "  \($0.name) (\($0.source.name))" }.joined(separator: "\n"), color: Theme.amber)
        } else {
            stat("checkmark.circle", "Ready", tip: "All sources matched", color: Theme.green)
        }
    }
}

struct MessageBar: View {
    let text: String
    let problems: [String]
    var warning = false
    var retry: (() -> Void)? = nil
    let dismiss: () -> Void
    @State private var copied = false
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: problems.isEmpty && !warning ? "info.circle" : "exclamationmark.triangle")
                .foregroundStyle(problems.isEmpty && !warning ? Theme.muted : Theme.amber)
            VStack(alignment: .leading, spacing: 3) {
                Text(text).font(Theme.ui(12))
                ForEach(problems.prefix(4), id: \.self) { Text($0).font(Theme.ui(11)).foregroundStyle(Theme.muted) }
                if problems.count > 4 {
                    Text("+\(problems.count - 4) more (copy to see all)").font(Theme.ui(11)).foregroundStyle(Theme.muted)
                }
            }
            .textSelection(.enabled)
            Spacer()
            if let retry { Button("Retry", action: retry).controlSize(.small) }
            IconButton(symbol: copied ? "checkmark" : "doc.on.doc", label: copied ? "Copied" : "Copy to clipboard", action: copy)
            IconButton(symbol: "xmark", label: "Dismiss", action: dismiss)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Theme.panel)
        .overlay(alignment: .top) { Theme.line.frame(height: 1) }
    }

    private func copy() {
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "dev"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        var lines = [text]
        lines += problems.map { "- \($0)" }
        lines.append("")
        lines.append("Snatch Cam \(version) · macOS \(os) · \(Date().formatted(.iso8601))")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        copied = true
        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
    }
}

/// Drag to resize the takes drawer.
struct DrawerHandle: View {
    @Binding var height: Double
    /// What fits in the window now.
    var limit: Double = 900
    @State private var start: Double?
    var body: some View {
        ZStack {
            Theme.line.frame(height: 1)
            Capsule().fill(Theme.off).frame(width: 36, height: 4)
        }
        .frame(height: 9).frame(maxWidth: .infinity)
        .background(Theme.panel)
        .contentShape(Rectangle())
        .hoverCursor(.resizeUpDown)
        .gesture(DragGesture(coordinateSpace: .global)
            .onChanged { g in
                // From the height on screen, which a small window may have made less than the saved one.
                if start == nil { start = min(height, limit) }
                height = min(900, limit, max(220, (start ?? height) - g.translation.height))
            }
            .onEnded { _ in start = nil })
        .tooltip("Drag to resize")
    }
}

/// One tab per open project; + opens the switcher (pick or create a project to add a tab). ⌘1–⌘9 jump to a tab.
struct ProjectTabs: View {
    @Bindable var model: AppModel
    @State private var hover: Int?

    var body: some View {
        HStack(spacing: 0) {
            Theme.line.frame(width: 1, height: 38)
            ForEach(Array(model.openProjects.enumerated()), id: \.element.id) { i, p in
                tab(p, index: i)
            }
            Button { model.showProjects.toggle() } label: {
                Image(systemName: "plus").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.muted)
                    .frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tooltip("Open or create a project ⌘P")
            .accessibilityLabel("Open or create a project")
            .popover(isPresented: $model.showProjects, arrowEdge: .bottom) { ProjectSwitcher(model: model) }
            // ⌘1…⌘9
            ForEach(0..<9, id: \.self) { i in
                Button("") { model.switchToTab(i) }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
                    .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
    }

    /// Flat, full-height tabs like VS Code: the active one is the colour of the area below and has an accent line.
    func tab(_ p: Project, index: Int) -> some View {
        let current = p.id == model.project?.id
        let recordingHere = current && model.recording
        return HStack(spacing: 6) {
            // A button, so the tab can take keyboard focus and VoiceOver knows which one is current.
            Button { if !current { model.switchProject(p) } } label: {
                HStack(spacing: 6) {
                    if recordingHere { Circle().fill(model.live ? Theme.red : Theme.amber).frame(width: 6, height: 6) }
                    Text(p.name.count > 28 ? p.name.prefix(27) + "…" : p.name).font(Theme.ui(12, current ? .medium : .regular)).lineLimit(1)
                        .foregroundStyle(current ? Theme.text : Theme.muted)
                }
                .padding(.leading, 12).frame(height: 38).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Project \(p.name)").accessibilityValue(recordingHere ? "recording" : "")
            .accessibilityAddTraits(current ? .isSelected : [])
            Button { model.closeTab(p.id) } label: {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.muted)
                    .frame(width: 16, height: 16)
                    .background(RoundedRectangle(cornerRadius: 3).fill(hover == p.id ? Theme.hover : .clear))
            }
            .buttonStyle(.plain)
            .opacity(model.openProjectIDs.count > 1 && (hover == p.id || current) ? 1 : 0)
            .disabled(recordingHere || model.openProjectIDs.count < 2)
            .tooltip("Close tab (the project stays on disk)")
            .accessibilityLabel("Close tab \(p.name)")
        }
        .padding(.trailing, 6)
        .frame(height: 38)
        .fixedSize()
        .background(current ? Theme.bg : (hover == p.id ? Theme.rowHover : Theme.panel))
        .overlay(alignment: .top) { if current { Theme.blue.frame(height: 1.5) } }
        .overlay(alignment: .trailing) { Theme.line.frame(width: 1) }
        .contentShape(Rectangle())
        .onTapGesture { if !current { model.switchProject(p) } }
        .onHover { hover = $0 ? p.id : (hover == p.id ? nil : hover) }
        .tooltip(index < 9 ? "\(p.name) · ⌘\(index + 1)" : p.name)
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p.folder)]) }
            if model.openProjectIDs.count > 1 { Button("Close Tab") { model.closeTab(p.id) } }
        }
    }
}
