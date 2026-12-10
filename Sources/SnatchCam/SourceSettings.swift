import SnatchCore
import SwiftUI

/// One output's settings popover (design: SourceSettings). Changes save to the project's scene immediately.
struct SourceSettings: View {
    @Bindable var model: AppModel
    let key: String
    @State private var name = ""
    @State private var savingPreset = false
    @State private var presetName = ""
    @State private var deletingPreset: EncodingPreset?

    var output: SceneOutput? { model.scene[key] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let o = output {
                Text(o.source.name).font(Theme.ui(13, .semibold)).padding(.bottom, 10)
                row("Name") {
                    HStack(spacing: 4) {
                        TextField("", text: $name).textFieldStyle(.plain).font(Theme.ui(12, .medium))
                            .padding(.horizontal, 8).frame(height: 26)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color(hex: 0x232328)))
                            .onSubmit(commitName)
                        Text(o.isVideo ? ".mov" : ".wav").font(Theme.mono(11)).foregroundStyle(Theme.muted)
                    }
                }
                if o.isVideo { presetRow(o) }
                if o.kind == .display { displayRows(o) }
                if o.kind == .camera { cameraRows(o) }
                divider
                if o.isVideo { audioInFile(o) } else { moviesWithThis(o) }
                if o.isVideo {
                    divider
                    HStack {
                        Image(systemName: "internaldrive").font(.system(size: 11))
                        Text(String(format: "up to %.0f GB/h for this scene", model.scene.gigabytesPerHour)).font(Theme.mono(11))
                        Spacer()
                    }
                    .foregroundStyle(Theme.muted)
                }
            }
        }
        .padding(14)
        .frame(width: 380)
        .background(Theme.panel)
        .foregroundStyle(Theme.text)
        .onAppear { name = output?.name ?? "" }
        .onDisappear(perform: commitName)
    }

    /// Built-in and saved encoding presets; shows which one the current settings match.
    func presetRow(_ o: SceneOutput) -> some View {
        let (builtIn, saved) = EncodingPreset.all(o.kind)
        let current = (saved + builtIn).first { $0.matches(o) }
        return row("Preset") {
            Menu {
                ForEach(builtIn) { p in
                    Button { update { p.apply(to: &$0) } } label: {
                        Text(p.name + (p.note.map { " — \($0)" } ?? ""))
                    }
                }
                if !saved.isEmpty {
                    Divider()
                    ForEach(saved) { p in Button(p.name) { update { p.apply(to: &$0) } } }
                }
                Divider()
                Button("Save Current as Preset…") { presetName = ""; savingPreset = true }
                if !saved.isEmpty {
                    Menu("Delete Preset") {
                        ForEach(saved) { p in Button(p.name + "…") { deletingPreset = p } }
                    }
                }
            } label: {
                Text(current?.name ?? "Custom").font(Theme.ui(12, .medium))
            }
            .menuStyle(.borderlessButton).fixedSize()
            .alert("Delete the preset “\(deletingPreset?.name ?? "")”?", isPresented: Binding(get: { deletingPreset != nil }, set: { if !$0 { deletingPreset = nil } })) {
                Button("Delete", role: .destructive) {
                    if let p = deletingPreset { EncodingPreset.saved.removeAll { $0.id == p.id } }
                    deletingPreset = nil
                }
                Button("Cancel", role: .cancel) { deletingPreset = nil }
            } message: {
                Text("Outputs that use it keep their settings.")
            }
            Spacer()
        }
        .alert("Save preset", isPresented: $savingPreset) {
            TextField("Name", text: $presetName)
            Button("Save") {
                let n = presetName.trimmingCharacters(in: .whitespaces)
                guard !n.isEmpty, let o = output else { return }
                var all = EncodingPreset.saved.filter { !($0.kind == o.kind && $0.name == n) }
                all.append(EncodingPreset(name: n, from: o))
                EncodingPreset.saved = all
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saves this \(o.kind == .display ? "display" : "camera")'s codec, bitrate\(o.kind == .display ? ", frame rate, size and depth" : "").")
        }
    }

    var divider: some View { Rectangle().fill(Color(hex: 0x26262B)).frame(height: 1).padding(.vertical, 8) }

    /// Renames on Return or when the popover closes (not per keystroke: names must stay unique).
    func commitName() {
        guard let o = output, name != o.name, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        model.updateScene { $0.rename(key, to: name) }
        name = model.scene[key]?.name ?? name
    }

    func update(_ change: @escaping (inout SceneOutput) -> Void) {
        model.updateScene { s in if var o = s[key] { change(&o); s[key] = o } }
    }

    /// Which audio this movie carries. Each audio output is always in its own WAV too.
    @ViewBuilder func audioInFile(_ o: SceneOutput) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Audio in \(o.name).mov").font(Theme.ui(12)).foregroundStyle(Theme.muted)
            if model.scene.audios.filter(model.isConnected).isEmpty {
                Text("No audio sources armed").font(Theme.ui(12)).foregroundStyle(Theme.faint)
            }
            ForEach(model.scene.audios.filter(model.isConnected)) { a in
                Toggle(isOn: Binding(get: { o.audio.contains(a.key) }, set: { on in model.setEmbedded(a, in: o, on) })) {
                    HStack(spacing: 6) {
                        Label(SourceRow.shortName(a.source), systemImage: a.kind == .systemAudio ? "desktopcomputer" : "mic").font(Theme.ui(12))
                        Text(a.name + ".wav").font(Theme.mono(10)).foregroundStyle(Theme.faint)
                    }
                }
                .toggleStyle(.checkbox)
            }
            Text("Embedded tracks are in sync with the picture, so the file plays and edits on its own.")
                .font(Theme.ui(11)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The reverse view for an audio output: which movies carry it.
    @ViewBuilder func moviesWithThis(_ o: SceneOutput) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(o.name) is embedded in").font(Theme.ui(12)).foregroundStyle(Theme.muted)
            if model.scene.videos.filter(model.isConnected).isEmpty {
                Text("No displays or cameras armed").font(Theme.ui(12)).foregroundStyle(Theme.faint)
            }
            // Devices that are away (lid closed, unplugged) aren't listed: they're skipped until they're back.
            ForEach(model.scene.videos.filter(model.isConnected)) { v in
                Toggle(isOn: Binding(get: { v.audio.contains(o.key) }, set: { on in model.setEmbedded(o, in: v, on) })) {
                    HStack(spacing: 6) {
                        Label(v.name + ".mov", systemImage: v.kind == .camera ? "video" : "display").font(Theme.ui(12))
                        Text(SourceRow.shortName(model.resolved[v.key]?.source ?? v.source)).font(Theme.ui(11)).foregroundStyle(Theme.faint)
                    }
                }
                .toggleStyle(.checkbox)
            }
            Text("Always recorded to \(o.name).wav as well.").font(Theme.ui(11)).foregroundStyle(Theme.faint)
        }
    }

    @ViewBuilder func displayRows(_ o: SceneOutput) -> some View {
        row("Codec") {
            Segmented(options: [("HEVC", VideoCodec.hevc), ("H.264", .h264), ("ProRes", .proresProxy)], value: o.codec) { c in update { $0.codec = c } }
        }
        if !o.isProRes {
            bitrateRow(o.bitrate) { b in update { $0.bitrate = b } }
        }
        row("Frames") {
            Segmented(options: [("30 fps", Int32(30)), ("60 fps", 60)], value: o.fps) { f in update { $0.fps = f } }
        }
        row("Size") {
            Segmented(options: sizeOptions(o), value: sizeValue(o)) { k in
                if k >= 0 { update { $0.size = nil; $0.maxLongEdge = k == 0 ? nil : k } }
            }
        }
        row("Depth") {
            Segmented(options: [("8-bit", false), ("10-bit", true)], value: o.tenBit) { t in update { $0.tenBit = t } }
        }
        let load = model.scene.encoderLoad
        if load >= 1 {
            Label("Encoder load \(Int(load * 100))%: too much for this Mac at once. Try 2560 or 30 fps.", systemImage: "exclamationmark.triangle")
                .font(Theme.ui(11)).foregroundStyle(Theme.amber).padding(.top, 6)
        }
    }

    @ViewBuilder func cameraRows(_ o: SceneOutput) -> some View {
        row("Codec") {
            Segmented(options: [("HEVC", VideoCodec.hevc), ("H.264", .h264), ("Proxy", .proresProxy), ("LT", .proresLT)], value: o.codec) { c in
                update { $0.codec = c }
            }
        }
        if !o.isProRes {
            bitrateRow(o.bitrate) { b in update { $0.bitrate = b } }
        }
    }

    /// Long-edge choices from the display's native size: native, 3840, 2560. Plus what the scene holds when it is
    /// none of those (set from the CLI or by an agent): another long edge, or an exact size (-1).
    func sizeOptions(_ o: SceneOutput) -> [(String, Int)] {
        let n = nativeLongEdge(o)
        var opts: [(String, Int)] = [("Native", 0)]
        for e in [3840, 2560] where n == 0 || e < n { opts.append(("\(e)", e)) }
        let v = sizeValue(o)
        if v > 0, !opts.contains(where: { $0.1 == v }) { opts.append(("\(v)", v)) }
        if v == -1, let s = o.size { opts.append(("\(s[0])×\(s[1])", -1)) }
        return opts
    }

    /// The segment that is on. A long-edge limit the display does not exceed (the default 3840 on a 4K or smaller
    /// display) records at native size, so that is what is lit.
    func sizeValue(_ o: SceneOutput) -> Int {
        if let s = o.size, s.count == 2 { return -1 }
        let n = nativeLongEdge(o)
        guard let e = o.maxLongEdge, n == 0 || e < n else { return 0 }
        return e
    }

    func nativeLongEdge(_ o: SceneOutput) -> Int { PreviewTile.longEdge(model.resolved[o.key]?.source.detail ?? o.source.detail) }

    func bitrateRow(_ bps: Int, set: @escaping (Int) -> Void) -> some View {
        row("Bitrate") {
            HStack(spacing: 8) {
                Slider(value: Binding(get: { Double(bps / 1_000_000) }, set: { set(Int($0.rounded()) * 1_000_000) }), in: 10...150, step: 5)
                    .controlSize(.small)
                Text("\(bps / 1_000_000) Mb/s").font(Theme.mono(11)).frame(width: 70, alignment: .trailing)
            }
        }
    }

    func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 10) {
            Text(label).font(Theme.ui(12)).foregroundStyle(Theme.muted).frame(width: 64, alignment: .leading)
            content()
        }
        .frame(minHeight: 32)
    }
}

/// The design's segmented control.
struct Segmented<V: Equatable>: View {
    let options: [(String, V)]
    let value: V
    let set: (V) -> Void
    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, o in
                Button { set(o.1) } label: {
                    Text(o.0).font(Theme.ui(12, .medium))
                        .foregroundStyle(o.1 == value ? Theme.text : Theme.muted)
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .background(RoundedRectangle(cornerRadius: 5).fill(o.1 == value ? Color(hex: 0x2C2C32) : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // The lit segment is only a colour otherwise.
                .accessibilityAddTraits(o.1 == value ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).fill(Theme.bg))
    }
}
