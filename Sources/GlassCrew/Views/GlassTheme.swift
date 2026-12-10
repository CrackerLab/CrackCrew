import SwiftUI
import GlassCrewCore
import AppKit

// MARK: - Appearance Mode (System / Light / Dark)

enum AppAppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色模式"
        case .dark: return "深色模式"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    @MainActor func applyToApplication() {
        switch self {
        case .system:
            NSApp.appearance = nil
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

// MARK: - Authentic Apple macOS 26 Adaptive Design System

enum GlassTheme {
    // Adaptive Apple semantic text tokens (auto-switch Light & Dark)
    static let textPrimary = Color.primary
    static let textSecondary = Color.secondary
    static let textTertiary = Color(nsColor: .tertiaryLabelColor)

    // Adaptive native Apple surfaces (NOT global see-through glass!)
    static func detailCanvasBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.110, green: 0.110, blue: 0.118)   // Apple Dark #1C1C1E
            : Color(red: 0.992, green: 0.992, blue: 0.996)   // Crisp Apple Light #FDFDFE
    }

    static func sheetBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.125, green: 0.125, blue: 0.133)
            : Color(nsColor: .windowBackgroundColor)
    }

    static func incomingBubbleFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.165, green: 0.165, blue: 0.176)   // Apple Dark #2A2A2D
            : Color(red: 0.953, green: 0.953, blue: 0.965)   // Apple Light #F3F3F6
    }

    static func subtlePillFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(white: 1.0, opacity: 0.065)
            : Color(white: 0.0, opacity: 0.048)
    }

    static func sidebarRowSelectedFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(white: 1.0, opacity: 0.12)
            : Color(white: 0.0, opacity: 0.075)
    }

    static func sidebarRowHoverFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(white: 1.0, opacity: 0.055)
            : Color(white: 0.0, opacity: 0.04)
    }

    static func hairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(white: 1.0, opacity: 0.10)
            : Color(white: 0.0, opacity: 0.08)
    }

    static func hairlineSubtle(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(white: 1.0, opacity: 0.065)
            : Color(white: 0.0, opacity: 0.055)
    }

    static func userBubbleBlue(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.039, green: 0.518, blue: 1.000)   // #0A84FF
            : Color(red: 0.000, green: 0.478, blue: 1.000)   // #007AFF (classic Apple Messages)
    }

    static func errorTextColor(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 1.000, green: 0.560, blue: 0.525)
            : Color(red: 0.780, green: 0.120, blue: 0.120)
    }

    // Semantic Apple HIG system colors (auto-adapt nicely in both modes)
    static let appleBlue = Color(nsColor: .systemBlue)
    static let appleGreen = Color(nsColor: .systemGreen)
    static let appleOrange = Color(nsColor: .systemOrange)
    static let appleRed = Color(nsColor: .systemRed)

    static func glassRim(_ scheme: ColorScheme) -> LinearGradient {
        if scheme == .dark {
            return LinearGradient(
                colors: [
                    Color(white: 1.0, opacity: 0.22),
                    Color(white: 1.0, opacity: 0.06),
                    Color(white: 1.0, opacity: 0.12)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else {
            return LinearGradient(
                colors: [
                    Color(white: 1.0, opacity: 0.88),
                    Color(white: 0.0, opacity: 0.06),
                    Color(white: 0.0, opacity: 0.10)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    static func glassShadow(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(white: 0.0, opacity: 0.28)
            : Color(white: 0.0, opacity: 0.10)
    }
}

// MARK: - Native Adaptive Sidebar Vibrancy (Like Finder / Notes / Mail)

struct AdaptiveSidebarBackdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = .behindWindow
    }
}

// MARK: - macOS 26 GlassEffectContainer Bridge

struct GlassGroup<Content: View>: View {
    var spacing: CGFloat = 10
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

// MARK: - Local Floating Liquid Glass Chrome Modifiers (Reserved Strictly for Floating Controls)

struct LiquidGlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 18
    var interactive: Bool = false
    var tint: Color? = nil

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        if reduceTransparency {
            content
                .background(shape.fill(GlassTheme.incomingBubbleFill(scheme)))
                .overlay {
                    shape.strokeBorder(GlassTheme.hairline(scheme), lineWidth: 0.6)
                        .allowsHitTesting(false)
                }
        } else if #available(macOS 26.0, *) {
            content
                .glassEffect(glassStyle, in: shape)
                .overlay {
                    shape.strokeBorder(GlassTheme.glassRim(scheme), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
                .shadow(color: GlassTheme.glassShadow(scheme), radius: 14, x: 0, y: 5)
        } else {
            content
                .background(
                    ZStack {
                        shape.fill(.regularMaterial)
                        if let tint {
                            shape.fill(tint.opacity(scheme == .dark ? 0.12 : 0.07))
                        }
                    }
                )
                .overlay {
                    shape.strokeBorder(GlassTheme.glassRim(scheme), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
                .shadow(color: GlassTheme.glassShadow(scheme), radius: 14, x: 0, y: 5)
        }
    }

    @available(macOS 26.0, *)
    private var glassStyle: Glass {
        var base: Glass = .regular
        if let tint {
            base = base.tint(tint.opacity(scheme == .dark ? 0.14 : 0.08))
        }
        return interactive ? base.interactive() : base
    }
}

struct LiquidGlassCapsuleModifier: ViewModifier {
    var interactive: Bool = true
    var tint: Color? = nil

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = Capsule()
        if reduceTransparency {
            content
                .background(shape.fill(GlassTheme.incomingBubbleFill(scheme)))
                .overlay {
                    shape.strokeBorder(GlassTheme.hairline(scheme), lineWidth: 0.6)
                        .allowsHitTesting(false)
                }
        } else if #available(macOS 26.0, *) {
            content
                .glassEffect(glassStyle, in: shape)
                .overlay {
                    shape.strokeBorder(GlassTheme.glassRim(scheme), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
                .shadow(color: GlassTheme.glassShadow(scheme), radius: 10, x: 0, y: 4)
        } else {
            content
                .background(
                    ZStack {
                        shape.fill(.regularMaterial)
                        if let tint {
                            shape.fill(tint.opacity(scheme == .dark ? 0.12 : 0.07))
                        }
                    }
                )
                .overlay {
                    shape.strokeBorder(GlassTheme.glassRim(scheme), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
                .shadow(color: GlassTheme.glassShadow(scheme), radius: 10, x: 0, y: 4)
        }
    }

    @available(macOS 26.0, *)
    private var glassStyle: Glass {
        var base: Glass = .regular
        if let tint {
            base = base.tint(tint.opacity(scheme == .dark ? 0.14 : 0.08))
        }
        return interactive ? base.interactive() : base
    }
}

/// Crisp adaptive solid/tinted surface for scrolling chat messages (120fps, Apple Messages legibility).
struct AdaptiveChatSurfaceModifier: ViewModifier {
    var cornerRadius: CGFloat = 18
    var isError: Bool = false

    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(shape.fill(GlassTheme.incomingBubbleFill(scheme)))
            .overlay(
                shape.strokeBorder(
                    isError ? GlassTheme.appleRed.opacity(scheme == .dark ? 0.34 : 0.28) : GlassTheme.hairlineSubtle(scheme),
                    lineWidth: 0.55
                )
            )
    }
}

extension View {
    func liquidGlassCard(cornerRadius: CGFloat = 18, interactive: Bool = false, tint: Color? = nil) -> some View {
        modifier(LiquidGlassCardModifier(cornerRadius: cornerRadius, interactive: interactive, tint: tint))
    }

    func liquidGlassCapsule(interactive: Bool = true, tint: Color? = nil) -> some View {
        modifier(LiquidGlassCapsuleModifier(interactive: interactive, tint: tint))
    }

    func adaptiveChatSurface(cornerRadius: CGFloat = 18, isError: Bool = false) -> some View {
        modifier(AdaptiveChatSurfaceModifier(cornerRadius: cornerRadius, isError: isError))
    }
}

// MARK: - Refined Apple Indicators & Optical Accents

/// Calm 6pt Apple semantic dot with gentle pulse ring when active.
struct AppleStatusDot: View {
    var color: Color
    var isActive: Bool
    var size: CGFloat = 6

    @State private var pulse = false

    var body: some View {
        ZStack {
            if isActive {
                Circle()
                    .stroke(color.opacity(0.45), lineWidth: 1.1)
                    .frame(width: size + 2, height: size + 2)
                    .scaleEffect(pulse ? 1.85 : 1.0)
                    .opacity(pulse ? 0.0 : 0.75)
                    .onAppear {
                        pulse = false
                        withAnimation(.easeOut(duration: 1.5).repeatForever(autoreverses: false)) {
                            pulse = true
                        }
                    }
                    .onDisappear { pulse = false }
            }
            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
        .frame(width: size + 6, height: size + 6)
    }
}

/// Delicate optical shimmer sweep for the implicit Dynamic Island Review Pill.
struct AppleShimmerOverlay: View {
    @Environment(\.colorScheme) private var scheme
    @State private var phase: CGFloat = -0.8

    var body: some View {
        GeometryReader { geo in
            LinearGradient(
                colors: [
                    Color.clear,
                    scheme == .dark ? Color(white: 1.0, opacity: 0.14) : Color(white: 1.0, opacity: 0.55),
                    Color.clear
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: max(60, geo.size.width * 0.45))
            .offset(x: phase * geo.size.width)
            .onAppear {
                phase = -0.7
                withAnimation(.linear(duration: 2.4).repeatForever(autoreverses: false)) {
                    phase = 1.4
                }
            }
        }
        .allowsHitTesting(false)
        .clipShape(Capsule())
    }
}

/// Minimalist Apple-style line-art winking Cracker sketch (echoing the CrackCrew mascot!) for "开始新任务".
struct AppleTriadEmblem: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { ctx, size in
            let strokeCol = scheme == .dark
                ? Color(white: 1.0, opacity: 0.48)
                : Color(white: 0.12, opacity: 0.38)
            let fillCol = scheme == .dark
                ? Color(white: 1.0, opacity: 0.045)
                : Color(white: 0.0, opacity: 0.025)

            let cx = size.width * 0.5
            let cy = size.height * 0.52
            let half = min(size.width, size.height) * 0.34

            // Slightly tilted playful scalloped Cracker outline (no stick arms — pure minimal graphic!)
            var biscuit = Path()
            let steps = 180
            for i in 0...steps {
                let theta = Double(i) / Double(steps) * .pi * 2.0
                let n = 3.8
                let denom = pow(pow(abs(cos(theta)), n) + pow(abs(sin(theta)), n), 1.0 / n)
                let baseR = Double(half) / max(denom, 0.001)
                let wave = cos(theta * 16.0)
                let damp = 0.60 + 0.40 * abs(cos(2.0 * theta))
                let r = baseR + 2.2 * wave * damp
                let pt = CGPoint(x: cx + cos(theta) * r, y: cy + sin(theta) * r)
                if i == 0 { biscuit.move(to: pt) } else { biscuit.addLine(to: pt) }
            }
            biscuit.closeSubpath()

            ctx.fill(biscuit, with: .color(fillCol))
            ctx.stroke(biscuit, with: .color(strokeCol), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))

            // 4 tiny subtle symmetric cracker corner dimples
            let dOff = half * 0.56
            for pt in [
                CGPoint(x: cx - dOff, y: cy - dOff),
                CGPoint(x: cx + dOff, y: cy - dOff),
                CGPoint(x: cx - dOff, y: cy + dOff),
                CGPoint(x: cx + dOff, y: cy + dOff)
            ] {
                ctx.fill(Path(ellipseIn: CGRect(x: pt.x - 1.1, y: pt.y - 1.1, width: 2.2, height: 2.2)), with: .color(strokeCol.opacity(0.55)))
            }

            // Forward-facing minimalist eyes matching the CrackCrew icon: left vertical pill + right "<" wink!
            let eyeY = cy - 1.0
            let eyeW: CGFloat = 3.4
            let eyeH: CGFloat = 10.2
            ctx.fill(
                Path(roundedRect: CGRect(x: cx - 9.8, y: eyeY - eyeH * 0.5, width: eyeW, height: eyeH), cornerRadius: eyeW * 0.5),
                with: .color(strokeCol)
            )

            var wink = Path()
            let wx = cx + 7.6
            wink.move(to: CGPoint(x: wx + 2.8, y: eyeY - 3.6))
            wink.addLine(to: CGPoint(x: wx - 2.6, y: eyeY))
            wink.addLine(to: CGPoint(x: wx + 2.8, y: eyeY + 3.6))
            ctx.stroke(wink, with: .color(strokeCol), style: StrokeStyle(lineWidth: 2.7, lineCap: .round, lineJoin: .round))

            // Tiny 4-point AI sparkle floating at top-left (echoing the icon!)
            let sx = cx - half - 5.0
            let sy = cy - half + 1.0
            let sr: CGFloat = 4.2
            var spark = Path()
            spark.move(to: CGPoint(x: sx, y: sy - sr))
            spark.addQuadCurve(to: CGPoint(x: sx + sr, y: sy), control: CGPoint(x: sx + 1.0, y: sy - 1.0))
            spark.addQuadCurve(to: CGPoint(x: sx, y: sy + sr), control: CGPoint(x: sx + 1.0, y: sy + 1.0))
            spark.addQuadCurve(to: CGPoint(x: sx - sr, y: sy), control: CGPoint(x: sx - 1.0, y: sy + 1.0))
            spark.addQuadCurve(to: CGPoint(x: sx, y: sy - sr), control: CGPoint(x: sx - 1.0, y: sy - 1.0))
            spark.closeSubpath()
            ctx.fill(spark, with: .color(strokeCol.opacity(0.8)))
        }
        .frame(width: 72, height: 64)
    }
}
