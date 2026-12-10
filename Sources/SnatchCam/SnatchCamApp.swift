import AppKit
import Carbon.HIToolbox
import SnatchCore
import SwiftUI

@main
struct SnatchCamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some SwiftUI.Scene {
        Window("Snatch Cam", id: "main") {
            if let model = delegate.model {
                MainView(model: model)
                    .frame(minWidth: 980, minHeight: 620)
                    .sheet(isPresented: Binding(get: { model.showPermissions }, set: { model.showPermissions = $0 })) { PermissionsView(model: model) }
                    .sheet(isPresented: Binding(get: { model.showImport }, set: { model.showImport = $0 })) { ImportView(model: model) }
            } else {
                Text(delegate.startupError ?? "Starting…").padding(40)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Switch Project…") { delegate.model?.showProjects = true }.keyboardShortcut("p")
                TakesCommand(model: delegate.model)
                Button("Permissions…") { delegate.model?.showPermissions = true }
            }
            CommandMenu("Record") {
                Button(delegate.model?.recording == true ? "Stop Recording" : "Start Recording") { delegate.model?.toggleRecording() }
                    .keyboardShortcut("r", modifiers: [.command, .option])
                Button("Stop as Bad") { delegate.model?.stopAsBad() }.keyboardShortcut("b", modifiers: [.command, .option])
                Button("Add Marker") { delegate.model?.addMarker() }.keyboardShortcut("m", modifiers: [.command, .option])
                Divider()
                Button("Toggle Previews") { delegate.model?.previewsOn.toggle() }.keyboardShortcut("\\")
            }
        }

        Settings { SettingsView(model: delegate.model) }

        // Takes popped out of the main window's drawer.
        Window("Takes", id: "takes") {
            if let model = delegate.model { TakesWindow(model: model) }
        }
        .defaultSize(width: 1200, height: 760)

        MenuBarExtra {
            if let model = delegate.model { MenuBarMenu(model: model) }
        } label: {
            MenuBarLabel(model: delegate.model)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?
    var startupError: String?
    private var hotKey: EventHotKeyRef?

    /// Preferences saved under the old bundle id (com.recorder.app, before the rename) carry over once.
    static func migrateDefaults() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "migratedFromRecorder") else { return }
        for (k, v) in d.persistentDomain(forName: "com.recorder.app") ?? [:]
        // Not the "asked for permission" flags: macOS asks the renamed app again.
        where !["askedScreen", "askedSystemAudio", "onboarded"].contains(k) && !k.hasPrefix("NS") && !k.hasPrefix("Apple") && !k.hasPrefix("com.apple") && d.object(forKey: k) == nil {
            d.set(v, forKey: k)
        }
        d.set(true, forKey: "migratedFromRecorder")
    }

    override init() {
        super.init()
        if !CommandLine.arguments.contains("--snapshot") { Telemetry.start() }
        Self.migrateDefaults()
        do { model = try AppModel() } catch { startupError = "Could not open the library: \(error)" }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if args.contains("--sentry-test") {
            Telemetry.capture(SnatchError.capture("Test error from Snatch Cam (--sentry-test)"), "test")
        }
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let rec = args.firstIndex(of: "--record").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil }
            Task { await Snapshot.run(model: model, to: URL(fileURLWithPath: args[i + 1]), takes: args.contains("--takes"), recordSeconds: rec) }
            return
        }
        Task {
            await model?.launch()
            // `--open takes|permissions`: open a sheet at launch (for checking the real window without clicking).
            if let i = args.firstIndex(of: "--open"), i + 1 < args.count {
                switch args[i + 1] {
                case "takes": model?.showPermissions = false; model?.showTakes = true
                case "permissions": model?.showPermissions = true
                case "settings": break  // MainView opens it with openSettings
                default: break
                }
            }
        }
        registerHotKey()
    }

    /// Closing the last window quits, unless something is still running that quitting would cut off (a take, an
    /// import, queued transcriptions): then the app stays in the menu bar, which has "Open Snatch Cam" and Quit.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !(model?.hasBackgroundWork ?? false) }

    /// Never quit with a take half-written: stop it first (files are fine either way, but this keeps the report).
    /// A stop already under way ("Saving…") is joined, not started again. If saving hangs, quit anyway after a
    /// while: the files are fragmented and the take is recovered at the next launch.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model?.shutdown()
        guard let model, model.controller.isRecording else { return .terminateNow }
        let controller = model.controller
        let replied = Locked(false)
        let reply: @Sendable () -> Void = {
            guard !replied.mutate({ was in defer { was = true }; return was }) else { return }
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        }
        Task {
            // There is no time to transcribe now: mark the take so the Takes list offers it, instead of it
            // sitting there untranscribed with no reason.
            if let s = try? await controller.stop(), let t = try? controller.library.take(folder: s.folder) {
                try? controller.library.setPipeline(PipelineStatus.interrupted, take: t.id)
            }
            await controller.stopMonitoring()
            reply()
        }
        Task { try? await Task.sleep(for: .seconds(20)); reply() }
        return .terminateLater
    }

    /// ⌥⌘R anywhere: Carbon hot keys need no Accessibility permission.
    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var status = InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            Task { @MainActor in (NSApp.delegate as? AppDelegate)?.model?.toggleRecording() }
            return noErr
        }, 1, &spec, nil, nil)
        if status == noErr {
            let id = EventHotKeyID(signature: OSType(0x5245_4352), id: 1)  // 'RECR'
            status = RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(cmdKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKey)
        }
        // Another app may own ⌥⌘R (eventHotKeyExistsErr): say so, and stop offering it, rather than fail silently.
        guard status != noErr else { return }
        model?.hotKeyWorks = false
        model?.message = status == OSStatus(eventHotKeyExistsErr)
            ? "⌥⌘R is taken by another app, so it won't start or stop takes; use the Record button"
            : "The ⌥⌘R shortcut could not be set up (error \(status)); use the Record button"
    }
}

/// File › Show Takes (⌘T). With the main window closed there is no drawer to show them in, and nothing in a window
/// to react to the change: they open in their own window, from here.
struct TakesCommand: View {
    var model: AppModel?
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button(model?.takesVisible == true ? "Hide Takes" : "Show Takes") {
            guard let model else { return }
            if model.takesVisible { model.takesPlacement = .hidden }
            else if model.mainWindowOpen { model.showTakes = true }
            else { model.takesPlacement = .window; openWindow(id: "takes") }
        }
        .keyboardShortcut("t")
    }
}

/// The Takes window's content. It closes itself when Takes are hidden or docked, since the main window (which
/// otherwise does that) may be closed; docking then opens the main window to hold the drawer.
struct TakesWindow: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    var body: some View {
        TakesView(model: model, placement: .window)
            .frame(minWidth: 900, minHeight: 520)
            .onDisappear { if model.takesPlacement == .window { model.takesPlacement = .hidden } }
            .onChange(of: model.takesPlacement) { _, new in
                guard new != .window else { return }
                if new == .drawer, !model.mainWindowOpen { openWindow(id: "main") }
                dismissWindow(id: "takes")
            }
    }
}

/// `Snatch Cam --snapshot out.png [--takes]`: renders the real window (live previews included) to a PNG and quits.
/// Lets the UI be checked headlessly.
enum Snapshot {
    @MainActor
    static func run(model: AppModel?, to url: URL, takes: Bool, recordSeconds: Double? = nil) async {
        guard let model else { print("no model"); exit(1) }
        await model.launch()
        try? await Task.sleep(for: .seconds(3))
        if let secs = recordSeconds {
            // Exercise the Record button path: start, render mid-take, then stop.
            let t0 = Date()
            model.toggleRecording()
            while !model.recording && Date().timeIntervalSince(t0) < 10 { try? await Task.sleep(for: .milliseconds(50)) }
            print(String(format: "recording after %.2f s: take %d", Date().timeIntervalSince(t0), model.takeNumber ?? -1))
            try? await Task.sleep(for: .seconds(secs))
        }
        let view: AnyView
        if CommandLine.arguments.contains("--permissions") {
            view = AnyView(PermissionsView(model: model).padding(12).background(Theme.bg))
        } else if CommandLine.arguments.contains("--settings") {
            view = AnyView(HStack(alignment: .top, spacing: 12) {
                ForEach(model.scene.videos.prefix(3)) { o in SourceSettings(model: model, key: o.key) }
            }.padding(12).background(Theme.bg))
        } else {
            view = takes ? AnyView(TakesView(model: model, placement: .window).frame(width: 1440, height: 900))
                         : AnyView(MainView(model: model).frame(width: 1440, height: 900))
        }
        let r = ImageRenderer(content: view.environment(\.colorScheme, .dark).environment(\.snapshotting, true))
        r.scale = 1
        guard let cg = r.cgImage, let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
            print("render failed"); exit(1)
        }
        try? data.write(to: url)
        print("wrote \(url.path)")
        if recordSeconds != nil {
            model.toggleRecording()
            while model.recording || model.busy { try? await Task.sleep(for: .milliseconds(50)) }
            print("stopped: \(model.message ?? "")")
            await model.controller.waitForBackgroundWork()
        }
        await model.controller.stopMonitoring()
        exit(0)
    }
}

/// Menu bar item: a record dot when idle, the elapsed time while recording.
struct MenuBarLabel: View {
    var model: AppModel?

    /// A red dot and the elapsed time, in the menu bar's text colour.
    static func recordingImage(_ elapsed: String) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let text = NSAttributedString(string: elapsed, attributes: [.font: font, .foregroundColor: dark ? NSColor.white : NSColor.black])
        let size = NSSize(width: 14 + text.size().width, height: 16)
        let img = NSImage(size: size, flipped: false) { _ in
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: NSRect(x: 0, y: 3, width: 10, height: 10)).fill()
            text.draw(at: NSPoint(x: 14, y: (16 - text.size().height) / 2))
            return true
        }
        img.isTemplate = false
        return img
    }
    var body: some View {
        if let model, model.live {
            // Menu bar images are drawn as one-colour templates; a non-template image keeps the dot red.
            Image(nsImage: Self.recordingImage(model.elapsedText))
        } else {
            Image(systemName: "record.circle")
        }
    }
}

struct MenuBarMenu: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        if model.recording {
            Text("Take \(model.takeNumber ?? 0) · \(model.elapsedText)")
            Button("Stop") { model.toggleRecording() }.keyboardShortcut("r", modifiers: [.command, .option])
            Button("Stop as Bad") { model.stopAsBad() }.keyboardShortcut("b", modifiers: [.command, .option])
            Button("Add Marker") { model.addMarker() }.keyboardShortcut("m", modifiers: [.command, .option])
        } else {
            Button("Record") { model.toggleRecording() }.keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(model.project == nil || model.scene.isEmpty)
        }
        Divider()
        Menu(model.project?.name ?? "Project") {
            ForEach(model.projects, id: \.id) { p in
                Button(p.name) { model.switchProject(p) }.disabled(model.recording)
            }
        }
        Button("Open Snatch Cam") { openWindow(id: "main"); NSApp.activate() }
        Button("Takes…") {
            openWindow(id: "main"); model.showTakes = true
            // A main window that is only now opening does not see the change it would open the Takes window on.
            if model.takesPlacement == .window { openWindow(id: "takes") }
            NSApp.activate()
        }
        Divider()
        Button("Quit Snatch Cam") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
