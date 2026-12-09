import SnatchCore
import SwiftUI

/// ⌘, — transcription and summary providers, their API keys and models. Keys live in the login Keychain; the rest is
/// stored in the library database so the CLI and the MCP server use the same choices.
struct SettingsView: View {
    let model: AppModel?
    @State private var settings = TranscriptionSettings()
    @State private var expanded: String?
    @State private var keyed: Set<String> = []
    @State private var pastCount = 0
    @State private var queued: Int?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                section("Transcription", icon: "waveform") {
                    picker(Providers.transcription, selection: $settings.transcription, effective: settings.effectiveTranscription)
                    Text("Automatic uses the first provider below that has a key, else Apple's on-device model.")
                        .font(Theme.ui(11)).foregroundStyle(Theme.muted)
                }
                Theme.line.frame(height: 1)
                section("Summaries", icon: "text.alignleft") {
                    picker(Providers.summary, selection: $settings.summary, effective: settings.effectiveSummary)
                }
                Theme.line.frame(height: 1)
                section("Past takes", icon: "clock.arrow.circlepath") {
                    pastTakes
                }
                Theme.line.frame(height: 1)
                section("Providers", icon: "key") {
                    VStack(spacing: 0) {
                        ForEach(Providers.all.filter { $0.id != "apple" }) { p in
                            ProviderRow(info: p, settings: $settings, expanded: $expanded, onKeyChange: refreshKeys)
                            if p.id != Providers.all.last?.id { Theme.line.frame(height: 1) }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.panel))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line))
                }
            }
        }
        .frame(width: 560, height: 680)
        .background(Theme.bg)
        .preferredColorScheme(.dark)
        .onAppear {
            settings = model?.library.transcriptionSettings ?? TranscriptionSettings()
            refreshKeys()
        }
        .onChange(of: settings) { _, new in
            try? model?.library.saveTranscriptionSettings(new)
            refreshPast()
        }
    }

    private func refreshKeys() {
        keyed = Set(Providers.all.filter { !$0.needsKey || Credentials.hasKey($0.id) }.map(\.id))
        refreshPast()
    }

    private func refreshPast() {
        pastCount = model?.takesNotTranscribed(by: settings.effectiveTranscription).count ?? 0
    }

    /// Re-run transcription on takes made before a key (or a different provider) was set up.
    @ViewBuilder private var pastTakes: some View {
        let name = Providers.info(settings.effectiveTranscription)?.name ?? settings.effectiveTranscription
        if let queued {
            Label("Queued \(queued) take\(queued == 1 ? "" : "s"). They run one at a time; watch progress in Takes (⌘T).",
                  systemImage: "checkmark.circle").font(Theme.ui(11)).foregroundStyle(Theme.green)
        } else if pastCount == 0 {
            Text("Every take is transcribed with \(name).").font(Theme.ui(11)).foregroundStyle(Theme.muted)
        } else {
            HStack(spacing: 8) {
                Text("\(pastCount) take\(pastCount == 1 ? " wasn't" : "s weren't") transcribed with \(name).")
                    .font(Theme.ui(11)).foregroundStyle(Theme.muted)
                Spacer()
                Button("Transcribe \(pastCount == 1 ? "it" : "them")") {
                    guard let model else { return }
                    let ts = model.takesNotTranscribed(by: settings.effectiveTranscription)
                    model.transcribe(ts)
                    queued = ts.count
                }
                .controlSize(.small)
            }
        }
    }

    private func picker(_ list: [ProviderInfo], selection: Binding<String?>, effective: String) -> some View {
        Picker("", selection: selection) {
            Text("Automatic — \(Providers.info(effective)?.name ?? effective)").tag(String?.none)
            Divider()
            ForEach(list) { p in
                Text(p.name + (keyed.contains(p.id) || p.needsBaseURL ? "" : "  (no key)")).tag(String?.some(p.id))
            }
        }
        .labelsHidden().frame(maxWidth: 320, alignment: .leading)
    }

    private func section<Content: View>(_ title: String, icon: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.muted).frame(width: 20)
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(Theme.ui(13, .semibold))
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
    }
}

/// One provider: key status, and when expanded its key, test, models and (custom) base URL.
private struct ProviderRow: View {
    let info: ProviderInfo
    @Binding var settings: TranscriptionSettings
    @Binding var expanded: String?
    let onKeyChange: () -> Void
    @State private var key = ""
    @State private var stored = false
    @State private var check: Check = .idle
    enum Check: Equatable { case idle, checking, ok(String), failed(String) }

    var open: Bool { expanded == info.id }
    var fromEnv: Bool { Credentials.keyFromEnvironment(info.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { expanded = open ? nil : info.id } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.faint)
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Text(info.name).font(Theme.ui(12, .medium))
                    Text(capabilities).font(Theme.ui(10)).foregroundStyle(Theme.faint)
                    Spacer()
                    status
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if open {
                VStack(alignment: .leading, spacing: 8) {
                    if info.needsBaseURL {
                        field("Base URL", text: Binding(get: { settings.customBaseURL ?? "" },
                                                        set: { settings.customBaseURL = $0.isEmpty ? nil : $0 }),
                              placeholder: "https://example.com/v1")
                    }
                    HStack(spacing: 6) {
                        SecureField(stored ? "•••••••••••• saved — paste to replace" : (info.needsBaseURL ? "API key (optional)" : "API key"), text: $key)
                            .textFieldStyle(.roundedBorder).font(Theme.mono(12)).onSubmit(save)
                        Button("Save", action: save).disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                        if stored && !fromEnv { Button("Remove", role: .destructive, action: remove) }
                    }
                    .controlSize(.small)
                    if info.capabilities.contains(.transcription) {
                        field("Transcription model", text: modelBinding(\.models), placeholder: info.transcriptionModel ?? "model")
                    }
                    if info.capabilities.contains(.summary) {
                        field("Summary model", text: modelBinding(\.summaryModels), placeholder: info.summaryModel ?? "model")
                    }
                    HStack(spacing: 8) {
                        Button(action: test) { Label("Test", systemImage: "checkmark.seal") }
                            .controlSize(.small).disabled(check == .checking || (!stored && !info.needsBaseURL))
                        checkLabel
                        Spacer()
                        if let url = info.keyURL.flatMap(URL.init(string:)) { Link("Get a key", destination: url).font(Theme.ui(11)) }
                    }
                    if let note = info.note {
                        Text(note).font(Theme.ui(11)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    }
                    if fromEnv, let env = info.envKey {
                        Text("Using \(env) from the environment; it overrides a saved key.").font(Theme.ui(11)).foregroundStyle(Theme.amber)
                    }
                }
                .padding(.leading, 17)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .onAppear { stored = Credentials.hasKey(info.id) }
    }

    var capabilities: String {
        [info.capabilities.contains(.transcription) ? "transcription" : nil, info.capabilities.contains(.summary) ? "summaries" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder var status: some View {
        if stored {
            Label(fromEnv ? "env" : "key", systemImage: "key.fill").font(Theme.ui(10)).foregroundStyle(Theme.green)
        } else if info.needsBaseURL, settings.customBaseURL != nil {
            Label("URL set", systemImage: "link").font(Theme.ui(10)).foregroundStyle(Theme.green)
        } else {
            Text("not set").font(Theme.ui(10)).foregroundStyle(Theme.faint)
        }
    }

    @ViewBuilder var checkLabel: some View {
        switch check {
        case .idle: EmptyView()
        case .checking: ProgressView().controlSize(.mini)
        case .ok(let s): Text(s).font(Theme.ui(11)).foregroundStyle(Theme.green)
        case .failed(let s): Text(s).font(Theme.ui(11)).foregroundStyle(Theme.redText).lineLimit(3).textSelection(.enabled)
        }
    }

    func field(_ label: String, text: Binding<String>, placeholder: String) -> some View {
        HStack(spacing: 8) {
            Text(label).font(Theme.ui(11)).foregroundStyle(Theme.muted).frame(width: 118, alignment: .leading)
            TextField(placeholder, text: text).textFieldStyle(.roundedBorder).font(Theme.mono(11)).controlSize(.small)
        }
    }

    func modelBinding(_ path: WritableKeyPath<TranscriptionSettings, [String: String]>) -> Binding<String> {
        Binding(get: { settings[keyPath: path][info.id] ?? "" },
                set: { settings[keyPath: path][info.id] = $0.isEmpty ? nil : $0 })
    }

    func save() {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        do {
            try Credentials.setKey(k, for: info.id)
            key = ""; stored = true; onKeyChange()
            test()
        } catch { check = .failed("Could not save: \(error)") }
    }

    func remove() {
        try? Credentials.setKey(nil, for: info.id)
        stored = Credentials.hasKey(info.id); check = .idle; onKeyChange()
    }

    func test() {
        check = .checking
        let id = info.id, base = settings.customBaseURL, k = Credentials.key(info.id)
        Task {
            switch await ProviderCheck.test(id, key: k, baseURL: base) {
            case .success(let s): check = .ok(s)
            case .failure(let e): check = .failed("\(e)")
            }
        }
    }
}
