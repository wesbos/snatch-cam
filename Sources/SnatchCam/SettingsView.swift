import SnatchCore
import SwiftUI

/// ⌘, — app settings. Keys live in the login Keychain, never in the library or UserDefaults.
struct SettingsView: View {
    @State private var key = ""
    @State private var stored = Credentials.xaiKey != nil
    @State private var check: Check = .idle
    private var fromEnv: Bool { !(ProcessInfo.processInfo.environment["XAI_API_KEY"] ?? "").isEmpty }

    enum Check: Equatable { case idle, checking, ok(String), failed(String) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            section("Transcription", icon: "waveform") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("xAI API key").font(Theme.ui(12, .medium))
                        Spacer()
                        status
                    }
                    HStack(spacing: 6) {
                        SecureField(stored ? "•••••••••••• (saved — paste to replace)" : "xai-…", text: $key)
                            .textFieldStyle(.roundedBorder).font(Theme.mono(12))
                            .onSubmit(save)
                        Button("Save", action: save).disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                        if stored && !fromEnv { Button("Remove", role: .destructive, action: remove) }
                    }
                    .controlSize(.small)
                    HStack(spacing: 6) {
                        Button(action: test) {
                            Label("Test key", systemImage: "checkmark.seal")
                        }
                        .controlSize(.small).disabled(!stored || check == .checking)
                        checkLabel
                        Spacer()
                        Link("Get a key", destination: URL(string: "https://console.x.ai")!).font(Theme.ui(11))
                    }
                    Text(fromEnv
                         ? "Using XAI_API_KEY from the environment; it overrides the saved key."
                         : "With a key, takes are transcribed and summarized by Grok. Without one, Apple's on-device models are used. Stored in your login Keychain.")
                        .font(Theme.ui(11)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(width: 460)
        .background(Theme.bg)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private var status: some View {
        if stored {
            Label(fromEnv ? "From environment" : "Saved", systemImage: "key.fill")
                .font(Theme.ui(11)).foregroundStyle(Theme.green)
        } else {
            Label("Not set · using Apple", systemImage: "key")
                .font(Theme.ui(11)).foregroundStyle(Theme.muted)
        }
    }

    @ViewBuilder private var checkLabel: some View {
        switch check {
        case .idle: EmptyView()
        case .checking: ProgressView().controlSize(.mini)
        case .ok(let s): Text(s).font(Theme.ui(11)).foregroundStyle(Theme.green)
        case .failed(let s): Text(s).font(Theme.ui(11)).foregroundStyle(Theme.redText).lineLimit(2).textSelection(.enabled)
        }
    }

    private func section<Content: View>(_ title: String, icon: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.muted).frame(width: 20)
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(Theme.ui(13, .semibold))
                content()
            }
        }
        .padding(18)
    }

    private func save() {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        do {
            try Credentials.setXAIKey(k)
            key = ""; stored = true; check = .idle
            test()
        } catch { check = .failed("Could not save: \(error)") }
    }

    private func remove() {
        try? Credentials.setXAIKey(nil)
        stored = Credentials.xaiKey != nil; check = .idle
    }

    /// Lists models with the key: 200 means it works.
    private func test() {
        guard let k = Credentials.xaiKey else { return }
        check = .checking
        Task {
            var req = URLRequest(url: URL(string: "https://api.x.ai/v1/models")!)
            req.setValue("Bearer \(k)", forHTTPHeaderField: "Authorization")
            req.timeoutInterval = 15
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 200 {
                    check = .ok("Key works")
                } else {
                    let body = String(data: data, encoding: .utf8)?.prefix(160) ?? ""
                    check = .failed("HTTP \(code) \(body)")
                }
            } catch { check = .failed(error.localizedDescription) }
        }
    }
}
