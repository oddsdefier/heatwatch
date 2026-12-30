import SwiftUI
import HeatWatchCore

@MainActor
private final class RangeBarLayoutState: ObservableObject {
    @Published var hasLaidOut = false
}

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

    private var validValue: Double? {
        value.flatMap { $0.isFinite ? $0 : nil }
    }

    var body: some View {
        if labeled {
            SegmentedRangeGuide(scale: scale, validValue: validValue, thickness: thickness)
        } else {
            progressMeter
        }
    }

    private var progressMeter: some View {
        MeterBar(
            fraction: validValue.map(scale.fraction),
            tint: Theme.toneFill(validValue.map { scale.band(for: $0).tone } ?? .low, scheme),
            track: Theme.track(scheme),
            thickness: thickness,
            minimumFill: thickness,
            gaps: gaps == nil ? [] : scale.bands.dropLast().map { scale.fraction($0.upper) },
            gapColor: gaps ?? .clear,
            marker: marker ? .init(ink: .primary, cutout: gaps ?? Theme.canvas(scheme)) : nil
        )
        .frame(height: marker ? max(thickness, MeterBar.markerSize) : thickness)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(validValue.map { "\(scale.band(for: $0).name) range" } ?? "Unavailable")
        .accessibilityValue(validValue.map { "\(Int((scale.fraction($0) * 100).rounded()))%" } ?? "Unavailable")
    }
}

private struct SegmentedRangeGuide: View {
    let scale: HeatScale
    let validValue: Double?
    let thickness: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var layout = RangeBarLayoutState()

    private static let markerWidth = MeterBar.markerWidth
    private static let markerSize = MeterBar.markerSize
    private static let bandGap = MeterBar.gapWidth

    private var spatialAnimation: Animation? {
        (!reduceMotion && layout.hasLaidOut) ? Motion.meter : nil
    }

    private var toneAnimation: Animation? {
        layout.hasLaidOut ? (reduceMotion ? Motion.reducedFade : Motion.hover) : nil
    }

    private var opacityAnimation: Animation? {
        layout.hasLaidOut ? Motion.reducedFade : nil
    }

    private func indicator(cutout: Color) -> some View {
        ZStack {
            Capsule()
                .fill(cutout)
                .frame(width: Self.markerWidth + 3, height: Self.markerSize + 2)
            Capsule()
                .fill(Color.primary)
                .frame(width: Self.markerWidth, height: Self.markerSize)
        }
        .frame(width: Self.markerWidth, height: Self.markerSize)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = max(0, proxy.size.width)
            let gap = Self.bandGap
            let usable = max(0, width - gap * CGFloat(max(0, scale.bands.count - 1)))
            let span = max(1, scale.maximum - scale.minimum)
            let activeBandID = validValue.map { scale.band(for: $0).id }
            let markerX = validValue.map {
                min(max(0, width - Self.markerWidth),
                    max(0, scale.fraction($0) * width - Self.markerWidth / 2))
            } ?? 0
            VStack(alignment: .leading, spacing: 5) {
                ZStack(alignment: .leading) {
                    HStack(spacing: gap) {
                        ForEach(scale.bands) { band in
                            let isActive = activeBandID == band.id
                            Rectangle()
                                .fill(isActive ? band.swatch(scheme) : Theme.track(scheme))
                                .animation(toneAnimation, value: activeBandID)
                                .frame(width: usable * max(0, band.upper - band.lower) / span)
                        }
                    }
                    .frame(height: thickness)
                    .clipShape(Capsule())
                    indicator(cutout: Theme.raised(scheme))
                        .offset(x: markerX)
                        .animation(spatialAnimation, value: markerX)
                        .opacity(validValue == nil ? 0 : 1)
                        .animation(opacityAnimation, value: validValue == nil)
                }
                .frame(height: max(thickness, Self.markerSize))
                HStack(spacing: gap) {
                    ForEach(scale.bands) { band in
                        Text(band.name)
                            .font(TypeRamp.caption.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .foregroundStyle(activeBandID == band.id
                                             ? Color.primary : Theme.mutedText(scheme))
                            .animation(toneAnimation, value: activeBandID)
                            .frame(width: usable * max(0, band.upper - band.lower) / span)
                    }
                }
            }
        }
        .frame(height: max(thickness, Self.markerSize) + 19)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(validValue.map { "\(scale.band(for: $0).name) range" } ?? "Unavailable")
        .accessibilityValue(validValue.map { "\(Int((scale.fraction($0) * 100).rounded()))%" } ?? "Unavailable")
        .task { @MainActor in
            await Task.yield()
            layout.hasLaidOut = true
        }
    }
}
