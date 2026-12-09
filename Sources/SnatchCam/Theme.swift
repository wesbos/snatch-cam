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
        .help(label)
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
