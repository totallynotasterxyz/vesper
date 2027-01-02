import SwiftUI

// MARK: - Tokens

enum VColor {
    static let ink = Color(hex: 0x0A0C10)
    static let panel = Color(hex: 0x14181E)
    static let raised = Color(hex: 0x1E242C)
    static let inset = Color(hex: 0x0E1116)
    static let stroke = Color(hex: 0x29323C)
    static let text = Color(hex: 0xF2F5F8)
    static let muted = Color(hex: 0x95A2B0)
    static let copper = Color(hex: 0x3D9BFF)
    static let signal = Color(hex: 0x35D07F)
    static let danger = Color(hex: 0xFF5D5D)
    static let info = Color(hex: 0x6FB6FF)
}

enum VMetric {
    static let radius: CGFloat = 14
    static let radiusInner: CGFloat = 10
    static let gutter: CGFloat = 16
    static let panelPadding: CGFloat = 15
    static let ring: CGFloat = 72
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
            colors: [Color(hex: 0x0B0E12), VColor.ink],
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
                    .fill(
                        LinearGradient(
                            colors: [Color(hex: 0x171C22), Color(hex: 0x12161B)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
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

/// Small technical section label used above and inside panels.
struct VSectionLabel: View {
    let title: String
    var tint: Color = VColor.muted
    var trailing: String? = nil
    var trailingTint: Color = VColor.muted

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(tint)
                .frame(width: 3, height: 11)
            Text(title.uppercased())
                .font(.vsMono(10, weight: .semibold))
                .tracking(1.5)
                .foregroundStyle(tint)
            Spacer(minLength: 4)
            if let trailing {
                Text(trailing.uppercased())
                    .font(.vsMono(9.5, weight: .semibold))
                    .tracking(1.0)
                    .foregroundStyle(trailingTint)
                    .lineLimit(1)
            }
        }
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
                    .font(.system(size: 15, weight: .semibold))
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
                    .strokeBorder(filled ? Color.black.opacity(0.12) : VColor.stroke, lineWidth: 1)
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
            .tracking(0.9)
            .textCase(.uppercase)
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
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
