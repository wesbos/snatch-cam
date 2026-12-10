import SwiftUI

/// Colours and type from the approved design (dense, dark, icon-first).
enum Theme {
    static let bg = Color(hex: 0x0B0B0D)
    static let panel = Color(hex: 0x131316)
    static let tile = Color(hex: 0x18181B)
    static let hover = Color(hex: 0x1F1F24)
    static let rowHover = Color(hex: 0x1A1A1E)
    static let line = Color(hex: 0x222226)
    static let text = Color(hex: 0xEDEDEF)
    static let muted = Color(hex: 0x8B8B92)
    static let faint = Color(hex: 0x5C5C63)
    static let off = Color(hex: 0x45454C)
    static let chipText = Color(hex: 0xC9C9CE)
    static let red = Color(hex: 0xFF453A)
    static let redText = Color(hex: 0xFF6961)
    static let green = Color(hex: 0x30D158)
    static let blue = Color(hex: 0x409CFF)
    static let amber = Color(hex: 0xFF9F0A)

    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced).monospacedDigit()
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, opacity: opacity)
    }
}

/// The design's 28 pt square icon button.
struct IconButton: View {
    let symbol: String
    var label: String
    var tint: Color = Theme.muted
    var badge: String? = nil
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                if let badge { Text(badge).font(Theme.mono(11)) }
            }
            .foregroundStyle(hover ? Theme.text : tint)
            .frame(minWidth: 28, minHeight: 28)
            .padding(.horizontal, badge == nil ? 0 : 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Theme.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tooltip(label)
        .accessibilityLabel(label)
        .onHover { hover = $0 }
    }
}

/// Small translucent label over previews.
struct Chip: View {
    let text: String
    var mono = false
    var color: Color = Theme.text
    var body: some View {
        Text(text)
            .font(mono ? Theme.mono(11, .medium) : Theme.ui(11, .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color(hex: 0x0B0B0D, opacity: 0.72)))
    }
}

/// A thin level meter: dBFS mapped from −60…0, with the top 14% tinted as the clip zone.
struct LevelBar: View {
    let dbfs: Double?
    var height: CGFloat = 4
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: height / 2).fill(Theme.line)
                Rectangle().fill(Theme.red.opacity(0.25)).frame(width: g.size.width * 0.14).offset(x: g.size.width * 0.86)
                RoundedRectangle(cornerRadius: height / 2)
                    .fill((dbfs ?? -120) > -3 ? Theme.red : Theme.green)
                    .frame(width: g.size.width * Self.fraction(dbfs))
            }
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: height / 2))
        .accessibilityHidden(true)
    }

    static func fraction(_ db: Double?) -> CGFloat {
        guard let db else { return 0 }
        return CGFloat(max(0, min(1, (db + 60) / 60)))
    }
}

/// True while rendering with ImageRenderer (`--snapshot`), which cannot draw ScrollView contents.
private struct SnapshottingKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var snapshotting: Bool {
        get { self[SnapshottingKey.self] }
        set { self[SnapshottingKey.self] = newValue }
    }
}

/// A vertical ScrollView, or a plain VStack when snapshotting.
struct MaybeScroll<Content: View>: View {
    @Environment(\.snapshotting) private var snapshotting
    @ViewBuilder var content: Content
    var body: some View {
        if snapshotting { VStack(spacing: 0) { content; Spacer(minLength: 0) } } else { ScrollView { content } }
    }
}

// MARK: - Cursors

extension View {
    /// Shows `cursor` while the pointer is over the view. `NSCursor.push()` and `pop()` straight from `.onHover`
    /// go out of step when the view goes away under the pointer (no exit is sent), and the cursor then sticks.
    func hoverCursor(_ cursor: NSCursor) -> some View { modifier(HoverCursor(cursor: cursor)) }
}

private struct HoverCursor: ViewModifier {
    let cursor: NSCursor
    @State private var pushed = false
    func body(content: Content) -> some View {
        content
            .onHover { inside in
                if inside, !pushed { cursor.push(); pushed = true } else if !inside { release() }
            }
            .onDisappear(perform: release)
    }
    private func release() { if pushed { NSCursor.pop(); pushed = false } }
}

// MARK: - Tooltips

extension View {
    /// A tooltip shown after a short hover, in its own little window by the pointer. `.help` loses its tooltip
    /// whenever SwiftUI re-renders the view (hover highlights, live meters), so the app draws its own.
    func tooltip(_ text: String) -> some View {
        overlay(TooltipArea(text: text)).accessibilityHint(text)
    }
}

/// An invisible AppKit view over the control: its tracking area reports enter/exit straight from the window server,
/// independent of SwiftUI's hover handling (several `.onHover`s on one view, or views in the title bar, miss events).
/// It never takes clicks.
private struct TooltipArea: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> TrackingView { let v = TrackingView(); v.text = text; return v }
    func updateNSView(_ v: TrackingView, context: Context) { v.text = text }

    final class TrackingView: NSView {
        var text = ""
        private var area: NSTrackingArea?
        private var inside = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
            addTrackingArea(a)
            area = a
        }

        override func mouseEntered(with event: NSEvent) { inside = true; Tooltip.shared.hover(true, text) }
        override func mouseExited(with event: NSEvent) { inside = false; Tooltip.shared.hover(false, text) }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil, inside { Tooltip.shared.hover(false, text) }
            super.viewWillMove(toWindow: newWindow)
        }
    }
}

@MainActor
final class Tooltip {
    static let shared = Tooltip()
    private var panel: NSPanel?
    private var pending: DispatchWorkItem?
    private var current: String?

    func hover(_ inside: Bool, _ text: String) {
        if ProcessInfo.processInfo.environment["SNATCH_TOOLTIP_DEBUG"] != nil { NSLog("tooltip hover %@ %@", inside ? "in" : "out", text) }
        pending?.cancel()
        guard inside, !text.isEmpty else {
            if current == text || !inside { hide() }
            return
        }
        current = text
        let work = DispatchWorkItem { [weak self] in self?.show(text) }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func hide() {
        current = nil
        panel?.orderOut(nil)
    }

    private func show(_ text: String) {
        guard current == text else { return }
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .white
        label.preferredMaxLayoutWidth = 320
        let size = label.fittingSize
        let pad: CGFloat = 6
        let p = panel ?? {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
            p.level = .popUpMenu; p.ignoresMouseEvents = true; p.isReleasedWhenClosed = false
            panel = p
            return p
        }()
        let box = NSView(frame: NSRect(x: 0, y: 0, width: size.width + pad * 2, height: size.height + pad * 2))
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(white: 0.16, alpha: 0.97).cgColor
        box.layer?.cornerRadius = 5
        box.layer?.borderWidth = 0.5
        box.layer?.borderColor = NSColor(white: 1, alpha: 0.12).cgColor
        label.frame = NSRect(x: pad, y: pad, width: size.width, height: size.height)
        box.addSubview(label)
        p.contentView = box
        // Below-right of the pointer, kept on screen.
        let m = NSEvent.mouseLocation
        var origin = NSPoint(x: m.x + 10, y: m.y - box.frame.height - 18)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(m) })?.visibleFrame {
            origin.x = min(origin.x, screen.maxX - box.frame.width - 4)
            if origin.y < screen.minY { origin.y = m.y + 18 }
        }
        p.setFrame(NSRect(origin: origin, size: box.frame.size), display: true)
        p.orderFront(nil)
    }
}

/// Carries a value the compiler cannot check to another thread, for values that are safe there (pixel buffers and
/// images handed over, not shared).
struct Unchecked<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
