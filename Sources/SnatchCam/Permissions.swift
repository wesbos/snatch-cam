import AVFoundation
import AppKit
import CoreGraphics
import SnatchCore
import Speech
import SwiftUI

/// The macOS privacy permissions the recorder uses, their live status, and how to ask for each.
enum Permission: String, CaseIterable, Identifiable {
    case screen, camera, microphone, systemAudio, speech
    var id: String { rawValue }

    enum Status: Equatable { case granted, notAsked, denied, unknown }

    var title: String {
        switch self {
        case .screen: "Screen Recording"
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .systemAudio: "System Audio"
        case .speech: "Speech Recognition"
        }
    }
    var symbol: String {
        switch self {
        case .screen: "display"
        case .camera: "video"
        case .microphone: "mic"
        case .systemAudio: "speaker.wave.2"
        case .speech: "text.bubble"
        }
    }
    var detail: String {
        switch self {
        case .screen: "Record your displays"
        case .camera: "Record your cameras"
        case .microphone: "Record your microphones"
        case .systemAudio: "Record what your Mac plays"
        case .speech: "Transcribe takes on this Mac (optional)"
        }
    }
    /// Recording can't start without these.
    var required: Bool { self != .speech && self != .systemAudio }

    private var settingsAnchor: String {
        switch self {
        case .screen: "Privacy_ScreenCapture"
        case .camera: "Privacy_Camera"
        case .microphone: "Privacy_Microphone"
        case .systemAudio: "Privacy_AudioCapture"
        case .speech: "Privacy_SpeechRecognition"
        }
    }

    static let askedSystemAudioKey = "askedSystemAudio"
    static let askedScreenKey = "askedScreen"

    var status: Status {
        switch self {
        case .screen:
            if CGPreflightScreenCaptureAccess() { return .granted }
            return UserDefaults.standard.bool(forKey: Self.askedScreenKey) ? .denied : .notAsked
        case .camera: return Self.map(AVCaptureDevice.authorizationStatus(for: .video))
        case .microphone: return Self.map(AVCaptureDevice.authorizationStatus(for: .audio))
        case .speech:
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: return .granted
            case .notDetermined: return .notAsked
            default: return .denied
            }
        case .systemAudio:
            // macOS has no public check for this one: we only know whether we've asked.
            return UserDefaults.standard.bool(forKey: Self.askedSystemAudioKey) ? .unknown : .notAsked
        }
    }

    private static func map(_ s: AVAuthorizationStatus) -> Status {
        switch s {
        case .authorized: .granted
        case .notDetermined: .notAsked
        default: .denied
        }
    }

    /// Shows the system prompt (only possible once per permission; after that, System Settings).
    func request() async {
        switch self {
        case .screen:
            UserDefaults.standard.set(true, forKey: Self.askedScreenKey)
            _ = CGRequestScreenCaptureAccess()
        case .camera: _ = await AVCaptureDevice.requestAccess(for: .video)
        case .microphone: _ = await AVCaptureDevice.requestAccess(for: .audio)
        case .speech:
            await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { _ in c.resume() } }
        case .systemAudio:
            // Opening the tap is what triggers the prompt.
            UserDefaults.standard.set(true, forKey: Self.askedSystemAudioKey)
            let tap = SystemAudioTap()
            if (try? tap.start()) != nil {
                try? await Task.sleep(for: .seconds(1))
                tap.stop()
            }
        }
    }

    func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(settingsAnchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Everything recording needs is granted.
    static var requiredGranted: Bool { allCases.filter(\.required).allSatisfy { $0.status == .granted } }
}

/// Onboarding: one row per permission with its live status and one button that asks or opens Settings.
struct PermissionsView: View {
    @Bindable var model: AppModel
    @State private var statuses: [Permission: Permission.Status] = [:]
    @State private var asking: Permission?
    @State private var screenNeedsRelaunch = false
    private let poll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield").font(.system(size: 18, weight: .medium)).foregroundStyle(Theme.muted)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Permissions").font(Theme.ui(15, .semibold))
                    Text("macOS asks once for each. Anything you deny can be turned on in System Settings.")
                        .font(Theme.ui(12)).foregroundStyle(Theme.muted)
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 16)

            Theme.line.frame(height: 1)
            ForEach(Permission.allCases) { p in
                row(p)
                if p != Permission.allCases.last { Theme.line.frame(height: 1).padding(.leading, 52) }
            }
            Theme.line.frame(height: 1)

            HStack(spacing: 8) {
                if screenNeedsRelaunch {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11)).foregroundStyle(Theme.amber)
                    // Reopening quits the app, which would end the take: not offered until it is stopped and saved.
                    let taking = model.recording || model.busy || model.controller.isRecording
                    Text(taking ? "Screen Recording takes effect after reopening — stop the take first" : "Screen Recording takes effect after reopening")
                        .font(Theme.ui(12)).foregroundStyle(Theme.amber)
                    Button("Reopen") { model.showPermissions = false; Self.relaunch(model) }.controlSize(.small).disabled(taking)
                }
                Spacer()
                Button(Permission.requiredGranted ? "Done" : "Later") { close() }
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
        }
        .frame(width: 520)
        .background(Theme.panel)
        .foregroundStyle(Theme.text)
        .preferredColorScheme(.dark)
        .onAppear(perform: refresh)
        .onReceive(poll) { _ in refresh() }
    }

    @ViewBuilder private func row(_ p: Permission) -> some View {
        let s = statuses[p] ?? p.status
        HStack(spacing: 12) {
            Image(systemName: p.symbol).font(.system(size: 14, weight: .medium))
                .foregroundStyle(s == .granted ? Theme.green : Theme.muted)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(p.title).font(Theme.ui(13, .medium))
                Text(caption(p, s)).font(Theme.ui(11)).foregroundStyle(s == .denied ? Theme.redText : Theme.muted)
            }
            Spacer()
            switch s {
            case .granted:
                Image(systemName: "checkmark.circle.fill").font(.system(size: 16)).foregroundStyle(Theme.green)
                    .accessibilityLabel("\(p.title) allowed")
            case .notAsked:
                Button(asking == p ? "Asking…" : "Allow") { ask(p) }
                    .disabled(asking != nil)
                    .controlSize(.small)
            case .denied, .unknown:
                Button("Open Settings") { p.openSettings() }.controlSize(.small)
            }
        }
        .padding(.horizontal, 18).frame(height: 52)
    }

    private func caption(_ p: Permission, _ s: Permission.Status) -> String {
        switch s {
        case .denied: p == .screen ? "Not allowed — turn on in Settings, then reopen" : "Not allowed — turn on in Settings"
        case .unknown: "Asked — if takes have silent system audio, check Settings"
        default: p.detail
        }
    }

    private func ask(_ p: Permission) {
        asking = p
        Task {
            await p.request()
            asking = nil
            refresh()
            if p == .screen && p.status != .granted { screenNeedsRelaunch = true }
        }
    }

    private func refresh() {
        for p in Permission.allCases { statuses[p] = p.status }
        if statuses[.screen] == .denied { screenNeedsRelaunch = true }
    }

    private func close() {
        model.showPermissions = false
        Task { await model.restartMonitoring() }
    }

    /// Screen Recording is only picked up by a fresh process. A helper shell waits for this process to exit, then
    /// opens the app again. Quitting waits a moment for the sheet to close (AppKit refuses, with a beep, while a
    /// sheet is up), and exits outright if quitting still doesn't happen. Never with a take in progress: the button
    /// is disabled then, and a take that an agent starts in the meantime is left to the normal quit, which waits
    /// for it to be saved.
    static func relaunch(_ model: AppModel) {
        let controller = model.controller
        guard !model.busy, !controller.isRecording else { return }
        let path = Bundle.main.bundleURL.path
        let pid = ProcessInfo.processInfo.processIdentifier
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.1; done; open \"$0\"", path]
        try? task.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            for w in NSApp.windows { if let s = w.attachedSheet { w.endSheet(s) } }
            NSApp.terminate(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if !controller.isRecording { exit(0) } }
        }
    }
}
