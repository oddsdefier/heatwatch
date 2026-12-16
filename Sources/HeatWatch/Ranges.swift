import SwiftUI
import HeatWatchCore

/// Live progress bar on hero, or stepped threshold guide inside popovers.
struct RangeBar: View {
    let scale: HeatScale
    let value: Double?
    var labeled = false
    var thickness: CGFloat = 5
    /// Surface color for the gaps at band thresholds. Nil draws no gaps.
    var gaps: Color? = nil
    var marker = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if labeled {
            segmentedGuide
        } else {
            progressMeter
        }
    }

    private var progressMeter: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let rawFraction = value.map(scale.fraction) ?? 0
            let minFraction = min(1, thickness / width)
            let fillScale = value == nil ? 0 : max(minFraction, rawFraction)
            let markerX = min(width - Self.markerWidth,
                              max(0, max(thickness, rawFraction * width) - Self.markerWidth / 2))
            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Theme.track(scheme))
                    Rectangle()
                        .fill(value.map { Theme.toneFill(scale.band(for: $0).tone, scheme) } ?? Color.clear)
                        .scaleEffect(x: fillScale, y: 1, anchor: .leading)
                        .opacity(value == nil ? 0 : 1)
                        .animation(reduceMotion ? Motion.reducedFade : Motion.meter, value: fillScale)
                    if let gaps {
                        ForEach(scale.bands.dropLast()) { band in
                            Rectangle()
                                .fill(gaps)
                                .frame(width: Self.bandGap)
                                .offset(x: scale.fraction(band.upper) * width - Self.bandGap / 2)
                        }
                    }
                }
                .frame(height: thickness)
                .clipShape(Capsule())

                if marker {
                    Self.indicator
                        .offset(x: markerX)
                        .opacity(value == nil ? 0 : 1)
                        .animation(reduceMotion ? Motion.reducedFade : Motion.meter, value: markerX)
                }
            }
            .frame(width: width, height: proxy.size.height, alignment: .leading)
        }
        .frame(height: marker ? max(thickness, Self.markerSize) : thickness)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(value.map { "\(scale.band(for: $0).name) range" } ?? "Unavailable")
    }

    static let markerWidth: CGFloat = 3
    static let markerSize: CGFloat = 14

    static var indicator: some View {
        Capsule()
            .fill(Color.primary)
            .frame(width: markerWidth, height: markerSize)
    }
    private static let bandGap: CGFloat = 2

    private var segmentedGuide: some View {
        GeometryReader { proxy in
            let width = max(0, proxy.size.width)
            let gap = Self.bandGap
            let usable = max(0, width - gap * CGFloat(scale.bands.count - 1))
            let span = max(1, scale.maximum - scale.minimum)
            VStack(alignment: .leading, spacing: 5) {
                ZStack(alignment: .leading) {
                    HStack(spacing: gap) {
                        ForEach(scale.bands) { band in
                            let isActive = value.map { scale.band(for: $0).id == band.id } == true
                            Rectangle()
                                .fill(isActive ? band.swatch(scheme) : Theme.track(scheme))
                                .frame(width: usable * (band.upper - band.lower) / span)
                        }
                    }
                    .frame(height: thickness)
                    .clipShape(Capsule())
                    if let value {
                        Self.indicator
                            .offset(x: min(width - Self.markerWidth,
                                           max(0, scale.fraction(value) * width - Self.markerWidth / 2)))
                    }
                }
                .frame(height: max(thickness, Self.markerSize))
                HStack(spacing: gap) {
                    ForEach(scale.bands) { band in
                        Text(band.name)
                            .font(TypeRamp.caption.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .foregroundStyle(value.map { scale.band(for: $0).id == band.id } == true
                                             ? Color.primary : Theme.mutedText(scheme))
                            .frame(width: usable * (band.upper - band.lower) / span)
                    }
                }
            }
        }
        .frame(height: max(thickness, Self.markerSize) + 19)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(value.map { "\(scale.band(for: $0).name) range" } ?? "Unavailable")
    }
}
