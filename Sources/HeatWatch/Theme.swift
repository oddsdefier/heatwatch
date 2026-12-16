import SwiftUI
import HeatWatchCore

extension Color {
    /// Converts perceptual OKLCH `(L 0...1, C >= 0, H degrees)` into sRGB.
    static func oklch(_ l: Double, _ c: Double, _ h: Double, opacity: Double = 1) -> Color {
        let radians = h * .pi / 180.0
        let a = c * cos(radians)
        let b = c * sin(radians)

        let l_ = l + 0.3963377774 * a + 0.2158037573 * b
        let m_ = l - 0.1055613458 * a - 0.0638541728 * b
        let s_ = l - 0.0894841775 * a - 1.2914855480 * b

        let l3 = l_ * l_ * l_
        let m3 = m_ * m_ * m_
        let s3 = s_ * s_ * s_

        let rLin = +4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
        let gLin = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
        let bLin = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3

        func gamma(_ x: Double) -> Double {
            let v = max(0.0, min(1.0, x))
            return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1.0 / 2.4) - 0.055
        }
        return Color(.sRGB, red: gamma(rLin), green: gamma(gLin), blue: gamma(bLin), opacity: opacity)
    }
}

/// Role-based type scale: architectural SF Pro numerals paired with SF Mono hardware telemetry.
enum TypeRamp {
    static let display = Font.system(size: 40, weight: .medium)
    static let displayTracking: CGFloat = -1.0

    static let value = Font.system(size: 18, weight: .medium)
    static let valueTracking: CGFloat = -0.3

    /// Popover titles sit visibly above popover body copy (15pt vs 12.5pt).
    static let popoverTitle = Font.system(size: 15, weight: .semibold)
    static let popoverTitleTracking: CGFloat = -0.2
    static let popoverBody = Font.system(size: 12.5)

    static let title = Font.system(size: 13, weight: .semibold)
    static let body = Font.system(size: 13)
    static let caption = Font.system(size: 11.5)

    /// Monospace strictly for measured hardware telemetry (watts, slopes, percentages, sensor keys).
    static let mono = Font.system(size: 12, weight: .medium, design: .monospaced)
    static let monoSmall = Font.system(size: 11, weight: .regular, design: .monospaced)
}

/// Fixed icon sizing tokens matching adjacent text stroke weights.
enum IconSize {
    static let micro = Font.system(size: 9.5, weight: .semibold)
    static let badge = Font.system(size: 10.5, weight: .medium)
    static let inline = Font.system(size: 11.5, weight: .semibold)
    static let footer = Font.system(size: 13, weight: .medium)
}

enum Motion {
    static let enter = Animation.timingCurve(0.165, 0.84, 0.44, 1, duration: 0.21)
    static let exit = Animation.timingCurve(0.32, 0.72, 0, 1, duration: 0.14)
    static let popover = Animation.timingCurve(0.215, 0.61, 0.355, 1, duration: 0.175)
    static let hover = Animation.timingCurve(0.25, 0.46, 0.45, 0.94, duration: 0.15)
    static let press = Animation.timingCurve(0.215, 0.61, 0.355, 1, duration: 0.14)
    static let meter = Animation.timingCurve(0.645, 0.045, 0.355, 1, duration: 0.26)
    static let number = Animation.timingCurve(0.215, 0.61, 0.355, 1, duration: 0.22)
    static let segment = Animation.spring(duration: 0.24, bounce: 0)
    static let iconSwap = Animation.spring(duration: 0.30, bounce: 0)
    static let reducedFade = Animation.easeOut(duration: 0.14)
}

struct SurfaceElevation {
    let ring: Color
    let ringWidth: CGFloat
    let tightShadow: Color
    let tightRadius: CGFloat
    let tightY: CGFloat
    let ambientShadow: Color
    let ambientRadius: CGFloat
    let ambientY: CGFloat
}

/// Hardware-derived OKLCH palette: anodized graphite neutrals (H = 55°, zero indigo) where
/// color is reserved strictly for thermal signal (amber/vermilion/crimson) and the GPU trace.
enum Theme {
    static func hairline(_ displayScale: CGFloat) -> CGFloat {
        1.0 / max(1.0, displayScale)
    }

    private static let neutralHue = 55.0
    private static let emeraldHue = 154.0
    private static let skyHue = 222.0
    private static let amberHue = 68.0
    private static let coralHue = 30.0
    private static let crimsonHue = 22.0

    static let emeraldDark = Color.oklch(0.725, 0.120, emeraldHue)
    static let emeraldLight = Color.oklch(0.505, 0.112, emeraldHue)
    static let skyDark = Color.oklch(0.725, 0.078, skyHue)
    static let skyLight = Color.oklch(0.505, 0.088, skyHue)
    static let amberDark = Color.oklch(0.755, 0.135, amberHue)
    static let amberLight = Color.oklch(0.525, 0.112, amberHue)
    static let coralDark = Color.oklch(0.715, 0.152, coralHue)
    static let coralLight = Color.oklch(0.530, 0.155, coralHue)
    static let crimsonDark = Color.oklch(0.705, 0.168, crimsonHue)
    static let crimsonLight = Color.oklch(0.510, 0.180, crimsonHue)

    static func canvas(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.172, 0.003, neutralHue)
            : Color.oklch(0.964, 0.003, neutralHue)
    }

    static func card(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.218, 0.004, neutralHue)
            : Color.oklch(1.000, 0.000, neutralHue)
    }

    static func cardHover(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.244, 0.004, neutralHue)
            : Color.oklch(1.000, 0.000, neutralHue)
    }

    static func raised(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.256, 0.004, neutralHue)
            : Color.oklch(1.000, 0.000, neutralHue)
    }

    static func popoverWell(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.205, 0.003, neutralHue)
            : Color.oklch(0.955, 0.004, neutralHue)
    }

    static func popoverHighlight(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.304, 0.005, neutralHue)
            : Color.oklch(0.932, 0.004, neutralHue)
    }

    static func rowHover(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.236, 0.004, neutralHue)
            : Color.oklch(0.925, 0.004, neutralHue)
    }

    static func segmentTrack(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.192, 0.003, neutralHue)
            : Color.oklch(0.934, 0.004, neutralHue)
    }

    static func segmentThumb(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.292, 0.005, neutralHue)
            : Color.oklch(1.000, 0.000, neutralHue)
    }

    static func hoverFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.278, 0.005, neutralHue)
            : Color.oklch(0.918, 0.005, neutralHue)
    }

    static func pressFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.312, 0.005, neutralHue)
            : Color.oklch(0.885, 0.006, neutralHue)
    }

    static func raisedElevation(_ scheme: ColorScheme, displayScale: CGFloat, hovered: Bool = false) -> SurfaceElevation {
        let hairline = Self.hairline(displayScale)
        if scheme == .dark {
            return SurfaceElevation(
                ring: Color.white.opacity(hovered ? 0.10 : 0.06),
                ringWidth: hairline,
                tightShadow: .clear, tightRadius: 0, tightY: 0,
                ambientShadow: .clear, ambientRadius: 0, ambientY: 0
            )
        }
        return SurfaceElevation(
            ring: Color.black.opacity(hovered ? 0.09 : 0.06),
            ringWidth: hairline,
            tightShadow: Color.black.opacity(hovered ? 0.055 : 0.04),
            tightRadius: 1.5, tightY: 1,
            ambientShadow: Color.black.opacity(hovered ? 0.06 : 0.035),
            ambientRadius: 4, ambientY: 2
        )
    }

    static func thumbElevation(_ scheme: ColorScheme, displayScale: CGFloat) -> SurfaceElevation {
        let hairline = Self.hairline(displayScale)
        if scheme == .dark {
            return SurfaceElevation(
                ring: Color.white.opacity(0.07),
                ringWidth: hairline,
                tightShadow: .clear, tightRadius: 0, tightY: 0,
                ambientShadow: .clear, ambientRadius: 0, ambientY: 0
            )
        }
        return SurfaceElevation(
            ring: Color.black.opacity(0.055),
            ringWidth: hairline,
            tightShadow: Color.black.opacity(0.05),
            tightRadius: 1, tightY: 0.5,
            ambientShadow: Color.black.opacity(0.03),
            ambientRadius: 2, ambientY: 1
        )
    }

    static func panelRing(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.085) : Color.black.opacity(0.085)
    }

    static func imageOutline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.09)
    }

    static func divider(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.065) : Color.black.opacity(0.065)
    }

    static func cardBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.055)
    }

    static func warningBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.420, 0.070, amberHue)
            : Color.oklch(0.800, 0.075, amberHue)
    }

    static func successBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.410, 0.065, emeraldHue)
            : Color.oklch(0.800, 0.065, emeraldHue)
    }

    static func track(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.322, 0.005, neutralHue)
            : Color.oklch(0.870, 0.005, neutralHue)
    }

    static func trackOnHover(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.354, 0.005, neutralHue)
            : Color.oklch(0.818, 0.006, neutralHue)
    }

    static func neutralBar(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.545, 0.005, neutralHue)
            : Color.oklch(0.610, 0.006, neutralHue)
    }

    static func lowBar(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.735, 0.005, neutralHue)
            : Color.oklch(0.420, 0.006, neutralHue)
    }

    static func mutedText(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.730, 0.006, neutralHue)
            : Color.oklch(0.505, 0.006, neutralHue)
    }

    static func disabledText(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.495, 0.005, neutralHue)
            : Color.oklch(0.710, 0.005, neutralHue)
    }

    static func skeletonFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.oklch(0.262, 0.004, neutralHue)
            : Color.oklch(0.916, 0.004, neutralHue)
    }

    static func sky(_ scheme: ColorScheme) -> Color { scheme == .dark ? skyDark : skyLight }
    static func amber(_ scheme: ColorScheme) -> Color { scheme == .dark ? amberDark : amberLight }
    static func coral(_ scheme: ColorScheme) -> Color { scheme == .dark ? coralDark : coralLight }
    static func emerald(_ scheme: ColorScheme) -> Color { scheme == .dark ? emeraldDark : emeraldLight }
    static func crimson(_ scheme: ColorScheme) -> Color { scheme == .dark ? crimsonDark : crimsonLight }

    static func toneFill(_ tone: Band.Tone, _ scheme: ColorScheme) -> Color {
        switch tone {
        case .low: return neutralBar(scheme)
        case .mid: return amber(scheme)
        case .high: return coral(scheme)
        }
    }

    static func severityFill(_ severity: ContributorSeverity, _ scheme: ColorScheme) -> Color {
        switch severity {
        case .system: return neutralBar(scheme)
        case .low: return lowBar(scheme)
        case .warm: return amber(scheme)
        case .hot: return coral(scheme)
        }
    }

    static func thermalColor(_ state: ThermalPressure, _ scheme: ColorScheme) -> Color {
        switch state {
        case .normal: return emerald(scheme)
        case .warm: return amber(scheme)
        case .high: return coral(scheme)
        case .critical: return crimson(scheme)
        case .unknown: return mutedText(scheme)
        }
    }

    static func memoryColor(_ pressure: MemoryPressure, _ scheme: ColorScheme) -> Color {
        switch pressure {
        case .warning: return amber(scheme)
        case .critical: return crimson(scheme)
        case .normal: return emerald(scheme)
        case .unavailable: return mutedText(scheme)
        }
    }
}

extension Band {
    func swatch(_ scheme: ColorScheme) -> Color {
        Theme.toneFill(tone, scheme)
    }
}

extension HeatStatus {
    var symbol: String {
        switch self {
        case .ok: return "checkmark.circle"
        case .warm: return "thermometer.medium"
        case .hot: return "thermometer.high"
        case .warning, .critical: return "exclamationmark.triangle.fill"
        case .unavailable: return "questionmark.circle"
        }
    }
}

/// Tactile press feedback (`>= 0.95` scale) respecting Reduce Motion.
struct PressButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.97
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let clampedScale = max(0.95, pressedScale)
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? clampedScale : 1.0)
            .brightness(configuration.isPressed ? -0.02 : 0)
            .animation(reduceMotion ? Motion.reducedFade : Motion.press, value: configuration.isPressed)
    }
}
