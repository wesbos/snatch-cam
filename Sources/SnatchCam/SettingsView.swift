import SnatchCore
import SwiftUI

/// ⌘, — transcription and summary providers, their API keys and models. Keys live in the login Keychain; the rest is
/// stored in the library database so the CLI and the MCP server use the same choices.
struct SettingsView: View {
    let model: AppModel?
    @State private var settings = TranscriptionSettings()
    @State private var expanded: String?
    @State private var keyed: Set<String> = []
    @State private var projectsFolder = URL(fileURLWithPath: NSHomeDirectory())
    @State private var reporting = Telemetry.enabled

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let model {
                    section("Recording", icon: "record.circle") {
                        HStack(spacing: 8) {
                            Text("Countdown before each take").font(Theme.ui(12))
                            Picker("", selection: Binding(get: { model.countdownSetting }, set: { model.countdownSetting = $0 })) {
                                Text("Off").tag(0); Text("3 s").tag(3); Text("5 s").tag(5); Text("10 s").tag(10)
                            }
                            .labelsHidden().pickerStyle(.segmented).frame(width: 220)
                        }
                        Text("Devices are already rolling during the countdown; the take starts exactly when it reaches zero and the previews turn red.")
                            .font(Theme.ui(11)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Text("New projects go in").font(Theme.ui(12))
                            Text((projectsFolder.path as NSString).abbreviatingWithTildeInPath).font(Theme.mono(11)).foregroundStyle(Theme.muted)
                                .lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("Change…") {
                                if let u = AppModel.chooseFolder(prompt: "Use for New Projects", from: projectsFolder) {
                                    do { try model.library.setProjectsFolder(u); projectsFolder = u } catch { model.fail(error, "settings") }
                                }
                            }
                            .controlSize(.small)
                        }
                        .padding(.top, 4)
                    }
                    Theme.line.frame(height: 1)
                    section("Agents", icon: "powerplug") {
                        Toggle(isOn: Binding(get: { model.mcpEnabled }, set: { model.mcpEnabled = $0 })) {
                            Text("Let agents control Snatch Cam (MCP server)").font(Theme.ui(12))
                        }
                        .toggleStyle(.switch).controlSize(.small)
                        Text(model.mcpEnabled
                             ? "On: programs running as you on this Mac can list sources, see preview frames, and start and stop takes through `snatch mcp`, using this app's camera, microphone and screen permissions."
                             : "Off: nothing is listening. `snatch mcp` then runs its own recorder, which cannot share devices this app has open.")
                            .font(Theme.ui(11)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    }
                    Theme.line.frame(height: 1)
                }
                section("Transcription", icon: "waveform") {
                    picker(Providers.transcription, selection: $settings.transcription, effective: settings.effectiveTranscription)
                    Text("Automatic uses the first provider below that has a key, else Apple's on-device model.")
                        .font(Theme.ui(11)).foregroundStyle(Theme.muted)
                    HStack(spacing: 8) {
                        Text("Language").font(Theme.ui(12))
                        Picker("", selection: $settings.language) {
                            Text("This Mac's — \(Self.languageName(Locale.current.language.languageCode?.identifier ?? "en"))").tag(String?.none)
                            Text("Detect automatically").tag(String?.some("auto"))
                            Divider()
                            ForEach(Self.languages(including: settings.language), id: \.self) { code in
                                Text(Self.languageName(code)).tag(String?.some(code))
                            }
                        }
                        .labelsHidden().frame(maxWidth: 240, alignment: .leading)
                    }
                    .padding(.top, 4)
                    if settings.language == "auto" {
                        Text("Apple on-device and Google cannot detect the language: they use this Mac's.")
                            .font(Theme.ui(11)).foregroundStyle(Theme.muted)
                    }
                }
                Theme.line.frame(height: 1)
                section("Titles", icon: "textformat") {
                    picker(Providers.summary, selection: $settings.summary, effective: settings.effectiveSummary)
                }
                Theme.line.frame(height: 1)
                section("Privacy", icon: "hand.raised") {
                    Toggle(isOn: Binding(get: { reporting }, set: { reporting = $0; Telemetry.setEnabled($0) })) {
                        Text("Send crash and error reports").font(Theme.ui(12))
                    }
                    .toggleStyle(.switch).controlSize(.small)
                    Text((Telemetry.config ?? TelemetryConfig.resolve(env: [:], builtInDSN: Bundle.main.infoDictionary?["SentryDSN"] as? String, disabled: false))?.hosted == true
                         ? "Reports go to this build's Sentry project. File paths, device names and API keys are removed first; recordings and transcripts are never sent."
                         : "This build has no Sentry project: reports only go to Sentry Local on this Mac (localhost:8969), if it is running.")
                        .font(Theme.ui(11)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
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
            if let m = model { projectsFolder = m.library.projectsFolder }
            refreshKeys()
        }
        .onChange(of: settings) { _, new in
            try? model?.library.saveTranscriptionSettings(new)
            model?.settingsChanged += 1
        }
    }

    static func languageName(_ code: String) -> String { "\(Locale.current.localizedString(forLanguageCode: code) ?? code) (\(code))" }

    /// Common languages, plus whatever code is saved (`snatch config language` takes any).
    static func languages(including saved: String?) -> [String] {
        let common = ["en", "es", "fr", "de", "it", "pt", "nl", "sv", "pl", "tr", "uk", "ru", "ar", "hi", "ja", "ko", "zh"]
        guard let saved, saved != "auto", !saved.isEmpty, !common.contains(saved) else { return common }
        return common + [saved]
    }

    private func refreshKeys() {
        keyed = Set(Providers.all.filter { !$0.needsKey || Credentials.hasKey($0.id) }.map(\.id))
        model?.settingsChanged += 1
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
    /// What is typed in the base URL field, valid or not (nil until edited).
    @State private var baseURLDraft: String?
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
                        // Settings save on every change: only a complete, valid URL goes into them (a half-typed one
                        // would otherwise be what the next take uses).
                        field("Base URL", text: Binding(get: { baseURLDraft ?? settings.customBaseURL ?? "" }, set: { new in
                            baseURLDraft = new
                            if new.trimmingCharacters(in: .whitespaces).isEmpty { settings.customBaseURL = nil }
                            else if let valid = try? TranscriptionSettings.validBaseURL(new) { settings.customBaseURL = valid }
                        }), placeholder: "https://example.com/v1")
                        if let d = baseURLDraft, !d.trimmingCharacters(in: .whitespaces).isEmpty, (try? TranscriptionSettings.validBaseURL(d)) == nil {
                            Text("Not saved yet: a base URL looks like https://example.com/v1").font(Theme.ui(11)).foregroundStyle(Theme.amber)
                        }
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
                        field("Title model", text: modelBinding(\.summaryModels), placeholder: info.summaryModel ?? "model")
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
        [info.capabilities.contains(.transcription) ? "transcription" : nil, info.capabilities.contains(.summary) ? "titles" : nil]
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
            DraftField(placeholder: placeholder, text: text)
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
            case .failure(let e): check = .failed(Redact.describe(e))
            }
        }
    }
}

/// A text field that hands its text on when typing pauses, on Return and when it goes away. Every change to the
/// settings is written to the library database and makes the Takes list recompute: not once per keystroke.
private struct DraftField: View {
    let placeholder: String
    @Binding var text: String
    @State private var draft = ""
    @State private var pending: Task<Void, Never>?

    var body: some View {
        TextField(placeholder, text: $draft).textFieldStyle(.roundedBorder).font(Theme.mono(11)).controlSize(.small)
            .onAppear { draft = text }
            .onChange(of: text) { if pending == nil, text != draft { draft = text } }
            .onChange(of: draft) {
                pending?.cancel()
                pending = Task { try? await Task.sleep(for: .milliseconds(500)); if !Task.isCancelled { commit() } }
            }
            .onSubmit(commit)
            .onDisappear(perform: commit)
    }

    private func commit() {
        pending?.cancel(); pending = nil
        if text != draft { text = draft }
    }
}
