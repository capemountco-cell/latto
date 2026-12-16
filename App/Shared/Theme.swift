import SwiftUI

/// Design tokens taken from the reference design (dark glass, white pill CTAs, orbit accents).
enum Theme {
    static let background = Color.black
    static let accent = Color(red: 0x5D / 255, green: 0xA2 / 255, blue: 0xFF / 255)   // oklch(0.72 0.18 260)
    static let accent2 = Color(red: 0xE4 / 255, green: 0x93 / 255, blue: 0xF6 / 255)  // oklch(0.78 0.16 320)
    static let accent3 = Color(red: 0x00 / 255, green: 0xDF / 255, blue: 0xE8 / 255)  // oklch(0.82 0.14 200)
    static let surface = Color.white.opacity(0.05)
    static let surfaceStrong = Color.white.opacity(0.08)
    static let hairline = Color.white.opacity(0.10)
    static let textPrimary = Color.white
    static let textSecondary = Color.white.opacity(0.70)
    static let textTertiary = Color.white.opacity(0.55)
    static let success = Color(red: 0.30, green: 0.85, blue: 0.55)
    static let danger = Color(red: 0.94, green: 0.27, blue: 0.27)
    static let warning = Color(red: 1.0, green: 0.62, blue: 0.04)
    /// Pressed / opened highlight (#FFD60A), so it's clear what was tapped.
    static let pressed = Color(red: 0xFF / 255, green: 0xD6 / 255, blue: 0x0A / 255)

    static let panelRadius: CGFloat = 24
    static let sheetRadius: CGFloat = 28
    static let minTouch: CGFloat = 44
    static let pagePadding: CGFloat = 24
}

extension Font {
    static let lattoHero = Font.system(size: 44, weight: .semibold).leading(.tight)
    static let lattoTitle = Font.system(size: 26, weight: .semibold)
    static let lattoHeadline = Font.system(size: 17, weight: .semibold)
    static let lattoBody = Font.system(size: 15)
    static let lattoCaption = Font.system(size: 13)
    static let lattoEyebrow = Font.system(size: 12, weight: .medium)
}

/// "ANONYMOUS · 18+" style label.
struct Eyebrow: View {
    let text: String
    var body: some View {
        Text(text.uppercased())
            .font(.lattoEyebrow)
            .tracking(3.4)
            .foregroundStyle(Theme.textTertiary)
    }
}

/// Boxed wordmark, like the reference logo.
struct Wordmark: View {
    var size: CGFloat = 22
    var body: some View {
        Text("LATTO")
            .font(.system(size: size, weight: .black, design: .default))
            .tracking(-0.5)
            .foregroundStyle(.black)
            .padding(.horizontal, size * 0.28)
            .padding(.vertical, size * 0.08)
            .background(Color.white)
            .accessibilityLabel("Latto")
    }
}

// MARK: Buttons

enum PillVariant { case primary, secondary, ghost, danger }
enum PillSize {
    case sm, md, lg
    var height: CGFloat {
        switch self {
        case .sm: return 44
        case .md: return 48
        case .lg: return 56
        }
    }
    var font: Font {
        switch self {
        case .sm: return .system(size: 14, weight: .medium)
        case .md: return .system(size: 15, weight: .medium)
        case .lg: return .system(size: 16, weight: .semibold)
        }
    }
    var hPad: CGFloat {
        switch self {
        case .sm: return 16
        case .md: return 24
        case .lg: return 32
        }
    }
}

struct PillButtonStyle: ButtonStyle {
    var variant: PillVariant = .primary
    var size: PillSize = .lg
    var fullWidth = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(size.font)
            .tracking(-0.2)
            .lineLimit(1)
            .padding(.horizontal, size.hPad)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: size.height)
            .foregroundStyle(foreground)
            .background(background, in: Capsule())
            .overlay(Capsule().strokeBorder(variant == .secondary ? Theme.hairline : .clear, lineWidth: 1))
            .shadow(color: variant == .primary ? .white.opacity(0.25) : .clear, radius: 20, y: 10)
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(isEnabled ? 1 : 0.4)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }

    private var foreground: Color {
        switch variant {
        case .primary: return .black
        case .secondary, .danger: return .white
        case .ghost: return .white.opacity(0.75)
        }
    }

    private var background: AnyShapeStyle {
        switch variant {
        case .primary: return AnyShapeStyle(Color.white)
        case .secondary: return AnyShapeStyle(Material.ultraThinMaterial.opacity(0.6))
        case .ghost: return AnyShapeStyle(Color.clear)
        case .danger: return AnyShapeStyle(Theme.danger.opacity(0.9))
        }
    }
}

/// Round 44pt glass icon button.
struct GlassIconButton: View {
    let systemName: String
    let label: String
    var size: CGFloat = 44
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Material.ultraThinMaterial.opacity(0.7), in: Circle())
                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: Surfaces

struct GlassPanel: ViewModifier {
    var radius: CGFloat = Theme.panelRadius
    func body(content: Content) -> some View {
        content
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
    }
}

extension View {
    func glassPanel(radius: CGFloat = Theme.panelRadius) -> some View { modifier(GlassPanel(radius: radius)) }
}

/// Filter chip, ≥44pt tall.
struct Chip: View {
    let title: String
    var systemImage: String?
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage { Image(systemName: systemImage).font(.system(size: 12, weight: .semibold)) }
                Text(title).font(.system(size: 14, weight: .medium))
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .foregroundStyle(isOn ? Color.black : Color.white.opacity(0.8))
            .background(isOn ? Color.white : Color.white.opacity(0.04), in: Capsule())
            .overlay(Capsule().strokeBorder(isOn ? Color.white : Theme.hairline, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Small read-only tag (size, seeders, source).
struct Tag: View {
    let text: String
    var systemImage: String?
    var tint: Color = .white.opacity(0.7)
    var body: some View {
        HStack(spacing: 4) {
            if let systemImage { Image(systemName: systemImage).font(.system(size: 10, weight: .bold)) }
            Text(text).font(.system(size: 12, weight: .medium)).monospacedDigit()
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.05), in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
    }
}

/// Slow-moving aurora glow, the reference design's signature backdrop.
struct AuroraBackdrop: View {
    @State private var animate = false
    var intensity: Double = 1

    var body: some View {
        ZStack {
            Color.black
            Circle().fill(Theme.accent).frame(width: 420, height: 420).blur(radius: 120)
                .offset(x: animate ? -60 : 40, y: animate ? -220 : -160).opacity(0.45 * intensity)
            Circle().fill(Theme.accent2).frame(width: 360, height: 360).blur(radius: 130)
                .offset(x: animate ? 140 : 90, y: animate ? 60 : 120).opacity(0.30 * intensity)
            Circle().fill(Theme.accent3).frame(width: 300, height: 300).blur(radius: 140)
                .offset(x: animate ? -120 : -160, y: animate ? 280 : 220).opacity(0.22 * intensity)
            LinearGradient(colors: [.black.opacity(0.35), .black.opacity(0.55), .black.opacity(0.92)], startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .onAppear {
            withAnimation(.easeInOut(duration: 12).repeatForever(autoreverses: true)) { animate = true }
        }
        .accessibilityHidden(true)
    }
}

/// Orbiting rings + breathing core used while a stream warms up.
struct OrbitLoader: View {
    var progress: Double
    @State private var spin = false
    @State private var breathe = false

    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.06), lineWidth: 1.5)
            Circle()
                .trim(from: 0, to: max(0.001, min(1, progress)))
                .stroke(Theme.accent.opacity(0.7), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.8), value: progress)
            ZStack {
                Circle().strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                    .rotationEffect(.degrees(spin ? 360 : 0))
                Circle().strokeBorder(Color.white.opacity(0.07), lineWidth: 1).padding(16)
                    .rotationEffect(.degrees(spin ? -360 : 0))
                Circle().strokeBorder(Color.white.opacity(0.15), lineWidth: 1).padding(36)
                Circle().fill(.white).frame(width: 12, height: 12)
                    .shadow(color: Theme.accent, radius: 14)
                    .offset(y: -80)
                    .rotationEffect(.degrees(spin ? 360 : 0))
                Circle().fill(.white).frame(width: 56, height: 56)
                    .shadow(color: Theme.accent.opacity(0.8), radius: 24)
                    .scaleEffect(breathe ? 1.08 : 1)
                    .opacity(breathe ? 1 : 0.75)
            }
            .frame(width: 160, height: 160)
        }
        .frame(width: 208, height: 208)
        .onAppear {
            withAnimation(.linear(duration: 14).repeatForever(autoreverses: false)) { spin = true }
            withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) { breathe = true }
        }
        .accessibilityElement()
        .accessibilityLabel("Loading, \(Int(progress * 100)) percent")
    }
}

/// A pill-shaped status readout (peers · speed · buffer), like the reference ConnectionHUD.
struct StatusHUD: View {
    let items: [(String, String)]
    var live = true
    @State private var ping = false

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(live ? Theme.success : Color.orange).frame(width: 8, height: 8)
                Circle().stroke(live ? Theme.success : Color.orange, lineWidth: 1).frame(width: 8, height: 8)
                    .scaleEffect(ping ? 2.2 : 1).opacity(ping ? 0 : 0.6)
            }
            ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                if i > 0 { Text("·").foregroundStyle(.white.opacity(0.25)) }
                HStack(spacing: 4) {
                    Image(systemName: item.0).font(.system(size: 11, weight: .semibold))
                    Text(item.1).monospacedDigit()
                }
            }
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 16)
        .frame(minHeight: 40)
        .background(Material.ultraThinMaterial.opacity(0.7), in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
        .onAppear { withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) { ping = true } }
    }
}

#if os(iOS)
enum Haptics {
    static func tap() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
}
#else
enum Haptics {
    static func tap() {}
    static func success() {}
}
#endif
