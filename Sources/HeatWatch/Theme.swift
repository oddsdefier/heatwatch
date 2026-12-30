import SwiftUI
import HeatWatchCore

extension Color {
    /// Converts perceptual OKLCH `(L 0...1, C >= 0, H degrees)` into sRGB.
    static func oklch(_ l: Double, _ c: Double, _ h: Double, opacity: Double = 1) -> Color {
        let safeL = l.isFinite ? max(0.0, min(1.0, l)) : 0.5
        let safeC = c.isFinite ? max(0.0, c) : 0.0
        let safeH = h.isFinite ? h : 0.0
        let safeOpacity = opacity.isFinite ? max(0.0, min(1.0, opacity)) : 1.0
        let radians = safeH * .pi / 180.0
        let a = safeC * cos(radians)
        let b = safeC * sin(radians)

        let l_ = safeL + 0.3963377774 * a + 0.2158037573 * b
        let m_ = safeL - 0.1055613458 * a - 0.0638541728 * b
        let s_ = safeL - 0.0894841775 * a - 1.2914855480 * b

        let l3 = l_ * l_ * l_
        let m3 = m_ * m_ * m_
        let s3 = s_ * s_ * s_

        let rLin = +4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
        let gLin = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
        let bLin = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3

        func gamma(_ x: Double) -> Double {
            guard x.isFinite else { return 0 }
            let v = max(0.0, min(1.0, x))
            return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1.0 / 2.4) - 0.055
        }
        return Color(.sRGB, red: gamma(rLin), green: gamma(gLin), blue: gamma(bLin), opacity: safeOpacity)
    }
}

enum TypeRamp {
    static let display = Font.system(size: 46, weight: .light).monospacedDigit()
    static let displayTracking: CGFloat = -1

    static let value = Font.system(size: 18).monospacedDigit()
    static let valueTracking: CGFloat = -0.15
    static let statusValue = Font.system(size: 14, weight: .medium).monospacedDigit()
    static let statusValueTracking: CGFloat = -0.15

    /// Popover titles sit visibly above popover body copy (15pt vs 12.5pt).
    static let popoverTitle = Font.system(size: 15, weight: .semibold)
    static let popoverTitleTracking: CGFloat = -0.2
    static let popoverBody = Font.system(size: 12.5)

    static let title = Font.system(size: 13, weight: .semibold)
    static let body = Font.system(size: 13)
    static let caption = Font.system(size: 11.5)

    static let readout = body.monospacedDigit()
    static let readoutSmall = caption.monospacedDigit()
}

/// Fixed icon sizing tokens matching adjacent text stroke weights.
enum IconSize {
    static let disclosure = Font.system(size: 8.5, weight: .semibold)
    static let micro = Font.system(size: 9.5, weight: .semibold)
    static let badge = Font.system(size: 10.5, weight: .medium)
    static let inline = Font.system(size: 11.5)
    static let footer = Font.system(size: 13, weight: .medium)
}

/// One curve and duration, for SwiftUI and for Core Animation.
struct MotionTiming {
    let x1, y1, x2, y2, duration: Double

    var animation: Animation { .timingCurve(x1, y1, x2, y2, duration: duration) }
    var mediaTimingFunction: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: Float(x1), Float(y1), Float(x2), Float(y2))
    }
}

enum Motion {
    static let hoverTiming = MotionTiming(x1: 0.23, y1: 1, x2: 0.32, y2: 1, duration: 0.14)
    static let meterTiming = MotionTiming(x1: 0.77, y1: 0, x2: 0.175, y2: 1, duration: 0.24)

    static let enter = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.20)
    static let exit = Animation.timingCurve(0.32, 0.72, 0, 1, duration: 0.14)
    static let popover = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.175)
    static let hover = hoverTiming.animation
    static let scrubEnter = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.11)
    static let scrubExit = Animation.timingCurve(0.32, 0.72, 0, 1, duration: 0.08)
    static let press = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.14)
    static let holdDrain = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.18)
    static let meter = meterTiming.animation
    static let segment = Animation.spring(duration: 0.22, bounce: 0)
    static let iconSwap = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.20)
    static let reducedFade = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.14)
    static let skeletonPulse = Animation.timingCurve(0.77, 0, 0.175, 1, duration: 1.1)
}

extension AnyTransition {
    /// Old content leaves at once. New content fades in, so the two never overlap.
    static var contentSwap: AnyTransition {
        .asymmetric(insertion: .opacity.animation(Motion.scrubEnter), removal: .identity)
    }
}

struct SurfaceElevation {
    let ring: Color
    let ringWidth: CGFloat
}

/// One jewel hue per signal: emerald, sapphire, honey, ember, ruby. Hues stay apart, so states differ at a glance.
/// Ink draws text and marks; wash is the solid chip fill on the same hue.
enum SignalHue {
    case emerald, sky, amber, coral, crimson

    /// Gold turns brown when it darkens, so light appearance moves amber toward copper.
    fileprivate var degrees: (dark: Double, light: Double) {
        switch self {
        case .emerald: return (162, 162)
        case .sky: return (252, 252)
        case .amber: return (82, 57)
        case .coral: return (36, 33)
        case .crimson: return (14, 14)
        }
    }
}

/// A color for each appearance. Each pair converts from OKLCH once, not on each draw.
private struct SchemePair {
    let dark: Color
    let light: Color

    init(dark: Color, light: Color) {
        self.dark = dark
        self.light = light
    }

    /// Clean cool neutrals. Low chroma keeps the grays crisp, not muddy.
    init(neutral dark: Double, _ light: Double, chroma: Double = 0.004) {
        self.init(dark: .oklch(dark, chroma, 265), light: .oklch(light, chroma * 0.75, 265))
    }

    /// A hairline: white on dark surfaces, black on light surfaces.
    init(hairline dark: Double, _ light: Double) {
        self.init(dark: .white.opacity(dark), light: .black.opacity(light))
    }

    init(_ hue: SignalHue, dark: (Double, Double), light: (Double, Double)) {
        self.init(dark: .oklch(dark.0, dark.1, hue.degrees.dark),
                  light: .oklch(light.0, light.1, hue.degrees.light))
    }

    func callAsFunction(_ scheme: ColorScheme) -> Color { scheme == .dark ? dark : light }
}

/// Near-black and white surfaces with clear steps between them. Only signals carry strong color.
enum Theme {
    static func hairline(_ displayScale: CGFloat) -> CGFloat {
        guard displayScale.isFinite, displayScale > 0 else { return 1.0 }
        return 1.0 / max(1.0, displayScale)
    }

    private static let canvasPair = SchemePair(neutral: 0.155, 0.948)
    private static let cardPair = SchemePair(dark: .oklch(0.205, 0.004, 265), light: .white)
    private static let cardHoverPair = SchemePair(neutral: 0.240, 0.968)
    private static let raisedPair = SchemePair(dark: .oklch(0.250, 0.004, 265), light: .white)
    private static let popoverWellPair = SchemePair(neutral: 0.195, 0.950)
    private static let popoverHighlightPair = SchemePair(neutral: 0.320, 0.918)
    private static let rowHoverPair = SchemePair(neutral: 0.250, 0.920)
    private static let segmentThumbPair = SchemePair(neutral: 0.315, 0.890)
    private static let hoverFillPair = SchemePair(neutral: 0.300, 0.905)
    private static let softHoverPair = SchemePair(neutral: 0.200, 0.918)
    private static let pressFillPair = SchemePair(neutral: 0.345, 0.865)
    private static let trackPair = SchemePair(neutral: 0.320, 0.845)
    private static let trackStrongPair = SchemePair(neutral: 0.420, 0.740)
    private static let trackOnHoverPair = SchemePair(neutral: 0.375, 0.795)
    private static let neutralBarPair = SchemePair(neutral: 0.700, 0.540, chroma: 0.006)
    private static let lowBarPair = SchemePair(neutral: 0.660, 0.360, chroma: 0.006)
    private static let mutedTextPair = SchemePair(neutral: 0.775, 0.390, chroma: 0.007)
    private static let mutedTextStrongPair = SchemePair(neutral: 0.880, 0.280, chroma: 0.007)
    private static let disabledTextPair = SchemePair(neutral: 0.560, 0.640)
    private static let skeletonFillPair = SchemePair(neutral: 0.285, 0.895)

    private static let raisedRing = SchemePair(hairline: 0.11, 0.12)
    private static let raisedHoverRing = SchemePair(hairline: 0.17, 0.18)
    private static let thumbRing = SchemePair(hairline: 0.12, 0.12)
    private static let panelRingPair = SchemePair(hairline: 0.15, 0.14)
    private static let panelRingStrongPair = SchemePair(hairline: 0.32, 0.30)
    private static let dividerPair = SchemePair(hairline: 0.10, 0.10)
    private static let dividerStrongPair = SchemePair(hairline: 0.24, 0.24)
    private static let cardBorderPair = SchemePair(hairline: 0.10, 0.10)
    private static let cardBorderStrongPair = SchemePair(hairline: 0.26, 0.24)
    private static let scrollThumbPair = SchemePair(hairline: 0.32, 0.32)
    private static let scrollThumbStrong = SchemePair(hairline: 0.8, 0.8)

    private static let warningBorderPair = SchemePair(.amber, dark: (0.480, 0.095), light: (0.740, 0.115))
    private static let successBorderPair = SchemePair(.emerald, dark: (0.460, 0.085), light: (0.740, 0.095))

    private static let emeraldPair = SchemePair(.emerald, dark: (0.800, 0.145), light: (0.470, 0.102))
    private static let skyPair = SchemePair(.sky, dark: (0.760, 0.120), light: (0.470, 0.140))
    private static let amberPair = SchemePair(.amber, dark: (0.845, 0.150), light: (0.497, 0.118))
    private static let coralPair = SchemePair(.coral, dark: (0.705, 0.190), light: (0.500, 0.172))
    private static let crimsonPair = SchemePair(.crimson, dark: (0.700, 0.193), light: (0.480, 0.185))

    /// Bars and lines need less contrast than text, so light fills stay bright instead of brown.
    private static let amberFillPair = SchemePair(.amber, dark: (0.845, 0.150), light: (0.638, 0.155))
    private static let coralFillPair = SchemePair(.coral, dark: (0.705, 0.190), light: (0.580, 0.210))

    static func canvas(_ scheme: ColorScheme) -> Color { canvasPair(scheme) }
    static func card(_ scheme: ColorScheme) -> Color { cardPair(scheme) }
    static func cardHover(_ scheme: ColorScheme) -> Color { cardHoverPair(scheme) }
    static func raised(_ scheme: ColorScheme) -> Color { raisedPair(scheme) }
    static func popoverWell(_ scheme: ColorScheme) -> Color { popoverWellPair(scheme) }
    static func popoverHighlight(_ scheme: ColorScheme) -> Color { popoverHighlightPair(scheme) }
    static func rowHover(_ scheme: ColorScheme) -> Color { rowHoverPair(scheme) }
    static func segmentThumb(_ scheme: ColorScheme) -> Color { segmentThumbPair(scheme) }
    static func hoverFill(_ scheme: ColorScheme) -> Color { hoverFillPair(scheme) }
    /// One faint step above the canvas, for hover on large areas.
    static func softHover(_ scheme: ColorScheme) -> Color { softHoverPair(scheme) }
    static func pressFill(_ scheme: ColorScheme) -> Color { pressFillPair(scheme) }

    /// Single depth cue per inner surface: physical 1px hairline border + tonal step, no drop-shadow hedging.
    static func raisedElevation(_ scheme: ColorScheme, displayScale: CGFloat, hovered: Bool = false) -> SurfaceElevation {
        SurfaceElevation(ring: hovered ? raisedHoverRing(scheme) : raisedRing(scheme), ringWidth: hairline(displayScale))
    }

    static func thumbElevation(_ scheme: ColorScheme, displayScale: CGFloat) -> SurfaceElevation {
        SurfaceElevation(ring: thumbRing(scheme), ringWidth: hairline(displayScale))
    }

    static func panelRing(_ scheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> Color {
        contrast == .increased ? panelRingStrongPair(scheme) : panelRingPair(scheme)
    }

    static func scrollThumb(_ scheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        contrast == .increased ? scrollThumbStrong(scheme) : scrollThumbPair(scheme)
    }

    static func divider(_ scheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> Color {
        contrast == .increased ? dividerStrongPair(scheme) : dividerPair(scheme)
    }
    static func cardBorder(_ scheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> Color {
        contrast == .increased ? cardBorderStrongPair(scheme) : cardBorderPair(scheme)
    }
    static func warningBorder(_ scheme: ColorScheme) -> Color { warningBorderPair(scheme) }
    static func successBorder(_ scheme: ColorScheme) -> Color { successBorderPair(scheme) }
    static func track(_ scheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> Color {
        contrast == .increased ? trackStrongPair(scheme) : trackPair(scheme)
    }
    static func trackOnHover(_ scheme: ColorScheme) -> Color { trackOnHoverPair(scheme) }
    static func neutralBar(_ scheme: ColorScheme) -> Color { neutralBarPair(scheme) }
    static func lowBar(_ scheme: ColorScheme) -> Color { lowBarPair(scheme) }
    static func mutedText(_ scheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> Color {
        contrast == .increased ? mutedTextStrongPair(scheme) : mutedTextPair(scheme)
    }
    static func disabledText(_ scheme: ColorScheme) -> Color { disabledTextPair(scheme) }
    static func skeletonFill(_ scheme: ColorScheme) -> Color { skeletonFillPair(scheme) }

    static func sky(_ scheme: ColorScheme) -> Color { skyPair(scheme) }
    static func amber(_ scheme: ColorScheme) -> Color { amberPair(scheme) }
    static func coral(_ scheme: ColorScheme) -> Color { coralPair(scheme) }
    static func emerald(_ scheme: ColorScheme) -> Color { emeraldPair(scheme) }
    static func crimson(_ scheme: ColorScheme) -> Color { crimsonPair(scheme) }

    static func amberFill(_ scheme: ColorScheme) -> Color { amberFillPair(scheme) }
    static func coralFill(_ scheme: ColorScheme) -> Color { coralFillPair(scheme) }

    static func ink(_ hue: SignalHue, _ scheme: ColorScheme) -> Color {
        switch hue {
        case .emerald: return emerald(scheme)
        case .sky: return sky(scheme)
        case .amber: return amber(scheme)
        case .coral: return coral(scheme)
        case .crimson: return crimson(scheme)
        }
    }

    /// Reduce the tint on dark backgrounds so the label carries the alert color.
    static func wash(_ hue: SignalHue, _ scheme: ColorScheme, lit: Bool = false) -> Color {
        if lit {
            switch hue {
            case .emerald: return emeraldLitWash(scheme)
            case .sky: return skyLitWash(scheme)
            case .amber: return amberLitWash(scheme)
            case .coral: return coralLitWash(scheme)
            case .crimson: return crimsonLitWash(scheme)
            }
        }
        switch hue {
        case .emerald: return emeraldWash(scheme)
        case .sky: return skyWash(scheme)
        case .amber: return amberWash(scheme)
        case .coral: return coralWash(scheme)
        case .crimson: return crimsonWash(scheme)
        }
    }

    private static let emeraldWash = SchemePair(.emerald, dark: (0.255, 0.048 * 0.75), light: (0.935, 0.048 * 0.90))
    private static let skyWash = SchemePair(.sky, dark: (0.255, 0.040 * 0.75), light: (0.935, 0.040 * 0.90))
    private static let amberWash = SchemePair(.amber, dark: (0.255, 0.044 * 0.75), light: (0.935, 0.044 * 0.90))
    private static let coralWash = SchemePair(.coral, dark: (0.255, 0.044 * 0.75), light: (0.935, 0.044 * 0.90))
    private static let crimsonWash = SchemePair(.crimson, dark: (0.255, 0.048 * 0.75), light: (0.935, 0.048 * 0.90))

    private static let emeraldLitWash = SchemePair(.emerald, dark: (0.300, 0.048 * 0.90), light: (0.895, 0.048 * 1.15))
    private static let skyLitWash = SchemePair(.sky, dark: (0.300, 0.040 * 0.90), light: (0.895, 0.040 * 1.15))
    private static let amberLitWash = SchemePair(.amber, dark: (0.300, 0.044 * 0.90), light: (0.895, 0.044 * 1.15))
    private static let coralLitWash = SchemePair(.coral, dark: (0.300, 0.044 * 0.90), light: (0.895, 0.044 * 1.15))
    private static let crimsonLitWash = SchemePair(.crimson, dark: (0.300, 0.048 * 0.90), light: (0.895, 0.048 * 1.15))

    static func thermalHue(_ state: ThermalPressure) -> SignalHue? {
        switch state {
        case .normal: return .emerald
        case .warm: return .amber
        case .high: return .coral
        case .critical: return .crimson
        case .unknown: return nil
        }
    }

    static func toneFill(_ tone: Band.Tone, _ scheme: ColorScheme) -> Color {
        switch tone {
        case .low: return neutralBar(scheme)
        case .mid: return amberFill(scheme)
        case .high: return coralFill(scheme)
        }
    }

    static func severityFill(_ severity: ContributorSeverity, _ scheme: ColorScheme) -> Color {
        switch severity {
        case .system: return neutralBar(scheme)
        case .low: return lowBar(scheme)
        case .warm: return amberFill(scheme)
        case .hot: return coralFill(scheme)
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
        let clampedScale = pressedScale.isFinite ? min(1.0, max(0.95, pressedScale)) : 0.97
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? clampedScale : 1.0)
            .brightness(configuration.isPressed ? -0.02 : 0)
            .animation(reduceMotion ? Motion.reducedFade : Motion.press, value: configuration.isPressed)
    }
}
