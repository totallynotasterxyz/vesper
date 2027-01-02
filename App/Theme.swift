import SwiftUI
import UIKit

// MARK: - Tokens
//
// "Phosphor Glass" — an obsidian instrument panel with warm amber hardware
// accents, mint signal LEDs and ice-blue telemetry. Native Liquid Glass on
// iOS 26+, layered material + specular edges on earlier releases.

enum VColor {
    static let inkDeep = Color(hex: 0x04080B)
    static let ink = Color(hex: 0x070D11)
    static let panel = Color(hex: 0x0E171D)
    static let raised = Color(hex: 0x16242C)
    static let inset = Color(hex: 0x060B0F)
    static let stroke = Color(hex: 0x1E303A)
    static let strokeHi = Color(hex: 0x3A5866)
    static let text = Color(hex: 0xF1F7F8)
    static let textDim = Color(hex: 0xB9C9CE)
    static let muted = Color(hex: 0x7F969F)
    static let copper = Color(hex: 0xFFB45C)
    static let amber = Color(hex: 0xFF8438)
    static let signal = Color(hex: 0x5CF2A8)
    static let danger = Color(hex: 0xFF6B6B)
    static let info = Color(hex: 0x63D8FF)
}

enum VMetric {
    static let radius: CGFloat = 26
    static let radiusInner: CGFloat = 16
    static let gutter: CGFloat = 18
    static let panelPadding: CGFloat = 18
    static let ring: CGFloat = 104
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

    static func vsDisplay(_ size: CGFloat, weight: Font.Weight = .heavy) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }

    static func vsRounded(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }
}

// MARK: - Haptics

enum VHaptic {
    static func tap() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    static func press() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    static func warning() {
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    static func error() {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
}

// MARK: - Background

struct VBackground: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drift = false

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [VColor.inkDeep, VColor.ink, Color(hex: 0x071019)],
                startPoint: .top,
                endPoint: .bottomTrailing
            )

            // Warm amber filament, top-left.
            Circle()
                .fill(RadialGradient(
                    colors: [VColor.amber.opacity(0.30), VColor.copper.opacity(0.08), .clear],
                    center: .center, startRadius: 0, endRadius: 330
                ))
                .frame(width: 660, height: 660)
                .blur(radius: 30)
                .offset(x: drift ? -220 : -280, y: drift ? -290 : -230)
                .scaleEffect(drift ? 1.08 : 0.94)

            // Ice-blue rim light, right side.
            Circle()
                .fill(RadialGradient(
                    colors: [VColor.info.opacity(0.22), VColor.info.opacity(0.05), .clear],
                    center: .center, startRadius: 0, endRadius: 320
                ))
                .frame(width: 640, height: 640)
                .blur(radius: 38)
                .offset(x: drift ? 250 : 185, y: drift ? 280 : 350)
                .scaleEffect(drift ? 0.95 : 1.06)

            // Mint reactor glow, bottom-left.
            Circle()
                .fill(RadialGradient(
                    colors: [VColor.signal.opacity(0.13), .clear],
                    center: .center, startRadius: 0, endRadius: 250
                ))
                .frame(width: 520, height: 520)
                .blur(radius: 44)
                .offset(x: drift ? -140 : -60, y: drift ? 390 : 300)

            VGridOverlay()
            VStarDust()

            // Vignette to keep edges grounded.
            LinearGradient(
                colors: [Color.black.opacity(0.10), .clear, Color.black.opacity(0.48)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .onAppear {
            guard !reduceMotion, !drift else { return }
            withAnimation(.easeInOut(duration: 16).repeatForever(autoreverses: true)) {
                drift = true
            }
        }
    }
}

struct VGridOverlay: View {
    var body: some View {
        Canvas { context, size in
            let step: CGFloat = 32
            var path = Path()
            var x: CGFloat = 0
            while x <= size.width {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                x += step
            }
            var y: CGFloat = 0
            while y <= size.height {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                y += step
            }
            context.stroke(path, with: .color(Color.white.opacity(0.035)), lineWidth: 0.5)
        }
        .mask(
            RadialGradient(
                colors: [Color.white.opacity(0.9), Color.white.opacity(0.28), .clear],
                center: .top, startRadius: 20, endRadius: 560
            )
        )
        .allowsHitTesting(false)
    }
}

/// Deterministic instrument dust: tiny points of light with no per-frame cost.
struct VStarDust: View {
    private static let points: [(CGFloat, CGFloat, CGFloat, CGFloat)] = {
        var rng = SystemRandomNumberGenerator()
        var out: [(CGFloat, CGFloat, CGFloat, CGFloat)] = []
        for _ in 0..<46 {
            let x = CGFloat.random(in: 0...1, using: &rng)
            let y = CGFloat.random(in: 0...1, using: &rng)
            let r = CGFloat.random(in: 0.5...1.5, using: &rng)
            let a = CGFloat.random(in: 0.06...0.24, using: &rng)
            out.append((x, y, r, a))
        }
        return out
    }()

    var body: some View {
        Canvas { context, size in
            for p in Self.points {
                let rect = CGRect(x: p.0 * size.width, y: p.1 * size.height, width: p.2 * 2, height: p.2 * 2)
                context.fill(Path(ellipseIn: rect), with: .color(Color.white.opacity(Double(p.3))))
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Glass & surfaces

extension View {
    /// Native Liquid Glass on iOS 26+, with a layered material + specular-edge
    /// fallback on earlier releases.
    @ViewBuilder
    func vGlassSurface(cornerRadius: CGFloat = VMetric.radius,
                       tint: Color? = nil,
                       interactive: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            if let tint {
                if interactive {
                    self.glassEffect(.regular.tint(tint).interactive(), in: shape)
                } else {
                    self.glassEffect(.regular.tint(tint), in: shape)
                }
            } else if interactive {
                self.glassEffect(.regular.interactive(), in: shape)
            } else {
                self.glassEffect(.regular, in: shape)
            }
        } else {
            self
                .background {
                    shape
                        .fill(.ultraThinMaterial)
                        .overlay {
                            shape.fill(
                                LinearGradient(
                                    colors: [
                                        VColor.panel.opacity(0.88),
                                        VColor.panel.opacity(0.68),
                                        VColor.inset.opacity(0.86)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        }
                        .overlay {
                            shape.fill(
                                RadialGradient(
                                    colors: [Color.white.opacity(0.08), .clear],
                                    center: .topLeading, startRadius: 0, endRadius: 240
                                )
                            )
                        }
                }
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.26),
                                VColor.stroke.opacity(0.72),
                                Color.white.opacity(0.05)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
                }
                .shadow(color: Color.black.opacity(0.55), radius: 22, x: 0, y: 12)
                .shadow(color: Color.black.opacity(0.25), radius: 3, x: 0, y: 1)
        }
    }

    /// Recessed glass used for lists, log consoles and inspector readouts.
    @ViewBuilder
    func vInsetSurface(cornerRadius: CGFloat = VMetric.radiusInner,
                       tint: Color? = nil) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        self
            .background {
                shape
                    .fill(.ultraThinMaterial)
                    .overlay {
                        shape.fill(
                            LinearGradient(
                                colors: [
                                    VColor.inset.opacity(0.92),
                                    VColor.inkDeep.opacity(0.80)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    }
                    .overlay {
                        shape.fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.05),
                                    .clear
                                ],
                                startPoint: .top,
                                endPoint: .center
                            )
                        )
                    }
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            tint?.opacity(0.45) ?? VColor.strokeHi.opacity(0.55),
                            VColor.stroke.opacity(0.8)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
            }
            .clipShape(shape)
    }
}

struct PanelModifier: ViewModifier {
    var padding: CGFloat = VMetric.panelPadding

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: VMetric.radius, style: .continuous)
        let base = content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
        if #available(iOS 26.0, *) {
            base.glassEffect(.regular, in: shape)
        } else {
            base
                .background {
                    shape
                        .fill(.ultraThinMaterial)
                        .overlay {
                            shape.fill(
                                LinearGradient(
                                    colors: [
                                        VColor.panel.opacity(0.88),
                                        VColor.panel.opacity(0.72),
                                        VColor.inset.opacity(0.86)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        }
                        .overlay {
                            shape.fill(
                                RadialGradient(
                                    colors: [Color.white.opacity(0.07), .clear],
                                    center: .topLeading, startRadius: 0, endRadius: 260
                                )
                            )
                        }
                }
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.22),
                                VColor.stroke.opacity(0.65),
                                Color.white.opacity(0.04)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
                }
                .shadow(color: Color.black.opacity(0.55), radius: 24, x: 0, y: 14)
                .shadow(color: Color.black.opacity(0.28), radius: 4, x: 0, y: 2)
        }
    }
}

extension View {
    func panel(padding: CGFloat = VMetric.panelPadding) -> some View {
        modifier(PanelModifier(padding: padding))
    }
}

// MARK: - Motion

extension Animation {
    static let vSpring = Animation.spring(response: 0.44, dampingFraction: 0.82)
    static let vSnap = Animation.spring(response: 0.24, dampingFraction: 0.74)
    static let vSoft = Animation.spring(response: 0.62, dampingFraction: 0.88)
}

struct VRevealModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let delay: Double
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 18)
            .scaleEffect(shown ? 1 : 0.985, anchor: .top)
            .onAppear {
                guard !shown else { return }
                if reduceMotion {
                    shown = true
                } else {
                    withAnimation(.spring(response: 0.62, dampingFraction: 0.86).delay(delay)) {
                        shown = true
                    }
                }
            }
    }
}

extension View {
    func vReveal(delay: Double = 0) -> some View {
        modifier(VRevealModifier(delay: delay))
    }
}

// MARK: - Buttons

struct PressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? (reduceMotion ? 1 : 0.965) : 1)
            .opacity(configuration.isPressed ? 0.9 : 1)
            .brightness(configuration.isPressed ? 0.035 : 0)
            .animation(reduceMotion ? nil : .vSnap, value: configuration.isPressed)
    }
}

struct ModRowPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? (reduceMotion ? 1 : 0.985) : 1)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(configuration.isPressed ? Color.white.opacity(0.06) : .clear)
            )
            .animation(reduceMotion ? nil : .vSnap, value: configuration.isPressed)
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            if enabled { VHaptic.press() }
            action()
        } label: {
            HStack(spacing: 10) {
                if filled {
                    ZStack {
                        Circle()
                            .fill(VColor.inkDeep.opacity(0.16))
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75))
                        Image(systemName: icon)
                            .font(.system(size: 13, weight: .heavy))
                            .foregroundStyle(VColor.inkDeep)
                    }
                    .frame(width: 28, height: 28)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(tint)
                }
                Text(title)
                    .font(.vsRounded(15.5, weight: .bold))
                    .tracking(0.15)
                    .multilineTextAlignment(.center)
                if filled {
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 12, weight: .heavy))
                        .foregroundStyle(VColor.inkDeep.opacity(0.62))
                }
            }
            .foregroundStyle(filled ? VColor.inkDeep : VColor.text)
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .frame(minHeight: 54)
            .frame(maxWidth: fullWidth ? CGFloat.infinity : nil)
            .background {
                if filled {
                    let shape = RoundedRectangle(cornerRadius: VMetric.radiusInner + 1, style: .continuous)
                    shape
                        .fill(
                            LinearGradient(
                                colors: [tint, tint.opacity(0.86), tint.opacity(0.72)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .overlay {
                            shape.fill(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.34), .clear, Color.black.opacity(0.16)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                        }
                        .overlay {
                            shape.strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.62), Color.white.opacity(0.05)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 1
                            )
                        }
                        .shadow(color: tint.opacity(enabled ? 0.38 : 0), radius: 18, x: 0, y: 9)
                        .shadow(color: Color.black.opacity(enabled ? 0.35 : 0), radius: 4, x: 0, y: 2)
                } else {
                    RoundedRectangle(cornerRadius: VMetric.radiusInner + 1, style: .continuous)
                        .fill(Color.white.opacity(0.055))
                        .overlay {
                            RoundedRectangle(cornerRadius: VMetric.radiusInner + 1, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.08), .clear],
                                        startPoint: .top,
                                        endPoint: .center
                                    )
                                )
                        }
                }
            }
            .overlay {
                if !filled {
                    RoundedRectangle(cornerRadius: VMetric.radiusInner + 1, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.24), VColor.stroke.opacity(0.8)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: VMetric.radiusInner + 1, style: .continuous))
        }
        .buttonStyle(PressStyle())
        .disabled(!enabled)
        .opacity(enabled || !dimWhenDisabled ? 1 : 0.42)
        .saturation(enabled ? 1 : 0.45)
        .animation(reduceMotion ? nil : .vSpring, value: enabled)
    }
}

// MARK: - Small pieces

/// Glowing status LED with an optional live pulse.
struct VStatusDot: View {
    let tint: Color
    var pulsing: Bool = false
    var size: CGFloat = 7
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        ZStack {
            if pulsing {
                Circle()
                    .fill(tint.opacity(0.45))
                    .frame(width: size * 2.6, height: size * 2.6)
                    .scaleEffect(pulse ? 1.25 : 0.65)
                    .opacity(pulse ? 0.0 : 0.8)
                    .animation(reduceMotion ? nil : .easeOut(duration: 1.6).repeatForever(autoreverses: false), value: pulse)
            }
            Circle()
                .fill(tint)
                .frame(width: size, height: size)
                .shadow(color: tint.opacity(0.85), radius: 5)
        }
        .frame(width: size * 1.6, height: size * 1.6)
        .onAppear {
            if pulsing && !reduceMotion { pulse = true }
        }
        .onChange(of: pulsing) { _, active in
            guard !reduceMotion else { return }
            if active {
                pulse = false
                DispatchQueue.main.async { pulse = true }
            } else {
                pulse = false
            }
        }
    }
}

struct TagPill: View {
    let text: String
    var tint: Color = VColor.copper
    var showsDot: Bool = true

    var body: some View {
        HStack(spacing: 6) {
            if showsDot {
                VStatusDot(tint: tint, size: 5)
            }
            Text(text)
                .font(.vsMono(9.5, weight: .semibold))
                .tracking(1.05)
                .textCase(.uppercase)
                .lineLimit(1)
                .contentTransition(.opacity)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background {
            Capsule()
                .fill(tint.opacity(0.12))
                .overlay {
                    Capsule().fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.12), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
        }
        .overlay(
            Capsule().strokeBorder(tint.opacity(0.40), lineWidth: 1)
        )
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct KeyRow: View {
    let label: String
    let value: String
    var tint: Color = VColor.text

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.vsMono(9, weight: .semibold))
                .tracking(1.25)
                .foregroundStyle(VColor.muted)
                .frame(minWidth: 76, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            Text(value)
                .font(.vsMono(11.5, weight: .medium))
                .foregroundStyle(tint)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }
}

/// Neon icon tile shared by module rows and quick actions.
struct VTileIcon: View {
    let icon: String
    var tint: Color = VColor.copper
    var size: CGFloat = 40
    var dimmed: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.30, style: .continuous)
        ZStack {
            shape
                .fill(
                    LinearGradient(
                        colors: [
                            tint.opacity(dimmed ? 0.10 : 0.26),
                            tint.opacity(dimmed ? 0.04 : 0.08)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay {
                    shape.fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.16), .clear],
                            startPoint: .top,
                            endPoint: .center
                        )
                    )
                }
            Image(systemName: icon)
                .font(.system(size: size * 0.40, weight: .semibold))
                .foregroundStyle(dimmed ? VColor.muted : tint)
                .shadow(color: dimmed ? .clear : tint.opacity(0.5), radius: 5)
        }
        .frame(width: size, height: size)
        .overlay {
            shape.strokeBorder(
                LinearGradient(
                    colors: [tint.opacity(dimmed ? 0.20 : 0.52), VColor.stroke.opacity(0.6)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 1
            )
        }
    }
}

/// Bento-style telemetry readout.
struct VTelemetryTile: View {
    let label: String
    let value: String
    let detail: String
    let icon: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .bold))
                Text(label)
                    .font(.vsMono(8.5, weight: .semibold))
                    .tracking(1.35)
                Spacer(minLength: 0)
            }
            .foregroundStyle(VColor.muted)

            Text(value)
                .font(.system(size: 17, weight: .bold, design: .rounded))
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.62)
                .contentTransition(.numericText())

            Text(detail)
                .font(.vsMono(9.5, weight: .medium))
                .foregroundStyle(VColor.muted)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.035))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(
                            RadialGradient(
                                colors: [tint.opacity(0.10), .clear],
                                center: .topTrailing, startRadius: 0, endRadius: 110
                            )
                        )
                }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.14), VColor.stroke.opacity(0.6)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        }
    }
}

// MARK: - Brand

/// Angular V monogram used in headers and sheets.
struct VMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let w = rect.width
        let h = rect.height
        p.move(to: CGPoint(x: rect.minX + w * 0.14, y: rect.minY + h * 0.20))
        p.addLine(to: CGPoint(x: rect.minX + w * 0.34, y: rect.minY + h * 0.20))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.minY + h * 0.60))
        p.addLine(to: CGPoint(x: rect.maxX - w * 0.34, y: rect.minY + h * 0.20))
        p.addLine(to: CGPoint(x: rect.maxX - w * 0.14, y: rect.minY + h * 0.20))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY - h * 0.10))
        p.closeSubpath()
        return p
    }
}

struct VLogoMark: View {
    var size: CGFloat = 38

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        ZStack {
            shape
                .fill(
                    LinearGradient(
                        colors: [Color(hex: 0x122029), Color(hex: 0x081015)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay {
                    shape.fill(
                        RadialGradient(
                            colors: [VColor.copper.opacity(0.34), .clear],
                            center: .topLeading, startRadius: 0, endRadius: size * 1.05
                        )
                    )
                }
                .overlay {
                    shape.fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.22), .clear, Color.black.opacity(0.28)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [VColor.copper.opacity(0.85), VColor.info.opacity(0.32), VColor.stroke.opacity(0.8)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
                }
                .shadow(color: VColor.copper.opacity(0.28), radius: 12, x: 0, y: 6)
                .shadow(color: Color.black.opacity(0.5), radius: 6, x: 0, y: 3)

            VMarkShape()
                .fill(
                    LinearGradient(
                        colors: [VColor.copper, VColor.amber],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay {
                    VMarkShape()
                        .stroke(Color.white.opacity(0.35), lineWidth: 0.5)
                }
                .frame(width: size * 0.62, height: size * 0.62)
                .shadow(color: VColor.amber.opacity(0.55), radius: 6)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct VSectionHeading: View {
    let title: String
    var tint: Color = VColor.muted
    var accessory: String? = nil

    var body: some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(tint)
                .frame(width: 3, height: 11)
                .shadow(color: tint.opacity(0.7), radius: 4)
            Text(title.uppercased())
                .font(.vsMono(9.5, weight: .semibold))
                .tracking(1.7)
                .foregroundStyle(tint)
            Rectangle()
                .fill(
                    LinearGradient(
                        colors: [VColor.stroke.opacity(0.95), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .frame(height: 1)
            if let accessory {
                Text(accessory.uppercased())
                    .font(.vsMono(8.5, weight: .semibold))
                    .tracking(1.2)
                    .foregroundStyle(VColor.muted.opacity(0.85))
            }
        }
    }
}

/// Compact glass toolbar button used for sheet dismissal and icon actions.
struct VCloseButton: View {
    let title: String
    var icon: String = "xmark"
    let action: () -> Void

    var body: some View {
        Button {
            VHaptic.tap()
            action()
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.vsRounded(13.5, weight: .bold))
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .heavy))
            }
            .foregroundStyle(VColor.text)
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
            .background(Capsule().fill(Color.white.opacity(0.08)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
        .frame(minHeight: 44)
    }
}
