import SwiftUI

// MARK: - Tokens

enum VColor {
    static let ink = Color(hex: 0x0B0D10)
    static let panel = Color(hex: 0x15191E)
    static let raised = Color(hex: 0x1F252C)
    static let inset = Color(hex: 0x0F1216)
    static let stroke = Color(hex: 0x2A323B)
    static let text = Color(hex: 0xF2F5F8)
    static let muted = Color(hex: 0x8D98A5)
    static let copper = Color(hex: 0x4C9AFF)
    static let signal = Color(hex: 0x4CD97B)
    static let danger = Color(hex: 0xFF5A5A)
    static let info = Color(hex: 0x6FB6FF)
}

enum VMetric {
    static let radius: CGFloat = 16
    static let radiusInner: CGFloat = 12
    static let gutter: CGFloat = 16
    static let panelPadding: CGFloat = 16
    static let ring: CGFloat = 74
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}

extension Font {
    static func vsMono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

// MARK: - Background

struct VBackground: View {
    var body: some View {
        LinearGradient(
            colors: [VColor.ink, Color(hex: 0x0E1115)],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
    }
}

// MARK: - Containers

struct PanelModifier: ViewModifier {
    var padding: CGFloat = VMetric.panelPadding

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: VMetric.radius, style: .continuous)
                    .fill(VColor.panel)
            )
            .overlay(
                RoundedRectangle(cornerRadius: VMetric.radius, style: .continuous)
                    .strokeBorder(VColor.stroke, lineWidth: 1)
            )
    }
}

extension View {
    func panel(padding: CGFloat = VMetric.panelPadding) -> some View {
        modifier(PanelModifier(padding: padding))
    }
}

// MARK: - Buttons

struct PressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? (reduceMotion ? 1 : 0.97) : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: configuration.isPressed)
    }
}

struct ActionButton: View {
    let title: String
    let icon: String
    var tint: Color = VColor.copper
    var filled: Bool = true
    var fullWidth: Bool = true
    var enabled: Bool = true
    var dimWhenDisabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(filled ? VColor.ink : VColor.text)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(minHeight: 46)
            .frame(maxWidth: fullWidth ? CGFloat.infinity : nil)
            .background(
                RoundedRectangle(cornerRadius: VMetric.radiusInner, style: .continuous)
                    .fill(filled ? tint : VColor.raised)
            )
            .overlay(
                RoundedRectangle(cornerRadius: VMetric.radiusInner, style: .continuous)
                    .strokeBorder(filled ? Color.clear : VColor.stroke, lineWidth: 1)
            )
        }
        .buttonStyle(PressStyle())
        .disabled(!enabled)
        .opacity(enabled || !dimWhenDisabled ? 1 : 0.38)
    }
}

// MARK: - Small pieces

struct TagPill: View {
    let text: String
    var tint: Color = VColor.copper

    var body: some View {
        Text(text)
            .font(.vsMono(10, weight: .semibold))
            .tracking(1.0)
            .textCase(.uppercase)
            .foregroundStyle(tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(tint.opacity(0.14))
            )
            .overlay(
                Capsule().strokeBorder(tint.opacity(0.35), lineWidth: 1)
            )
            .lineLimit(1)
    }
}

struct KeyRow: View {
    let label: String
    let value: String
    var tint: Color = VColor.text

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.vsMono(10, weight: .medium))
                .tracking(1.1)
                .foregroundStyle(VColor.muted)
                .frame(minWidth: 84, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            Text(value)
                .font(.vsMono(12, weight: .medium))
                .foregroundStyle(tint)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }
}
