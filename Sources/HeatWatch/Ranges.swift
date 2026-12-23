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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var layout = RangeBarLayoutState()

    private var spatialAnimation: Animation? {
        (!reduceMotion && layout.hasLaidOut) ? Motion.meter : nil
    }

    private var toneAnimation: Animation? {
        layout.hasLaidOut ? (reduceMotion ? Motion.reducedFade : Motion.hover) : nil
    }

    private var opacityAnimation: Animation? {
        layout.hasLaidOut ? Motion.reducedFade : nil
    }

    var body: some View {
        Group {
            if labeled {
                segmentedGuide
            } else {
                progressMeter
            }
        }
        .task { @MainActor in
            await Task.yield()
            layout.hasLaidOut = true
        }
    }

    private var progressMeter: some View {
        MeterBar(
            fraction: value.map(scale.fraction),
            tint: Theme.toneFill(value.map { scale.band(for: $0).tone } ?? .low, scheme),
            track: Theme.track(scheme),
            thickness: thickness,
            minimumFill: thickness,
            gaps: gaps == nil ? [] : scale.bands.dropLast().map { scale.fraction($0.upper) },
            gapColor: gaps ?? .clear,
            marker: marker ? .init(ink: .primary, cutout: gaps ?? Theme.canvas(scheme)) : nil
        )
        .frame(height: marker ? max(thickness, Self.markerSize) : thickness)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(value.map { "\(scale.band(for: $0).name) range" } ?? "Unavailable")
    }

    private static let markerWidth = MeterBar.markerWidth
    private static let markerSize = MeterBar.markerSize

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
    private static let bandGap = MeterBar.gapWidth

    private var segmentedGuide: some View {
        GeometryReader { proxy in
            let width = max(0, proxy.size.width)
            let gap = Self.bandGap
            let usable = max(0, width - gap * CGFloat(scale.bands.count - 1))
            let span = max(1, scale.maximum - scale.minimum)
            let activeBandID = value.map { scale.band(for: $0).id }
            let markerX = value.map {
                min(width - Self.markerWidth,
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
                                .frame(width: usable * (band.upper - band.lower) / span)
                        }
                    }
                    .frame(height: thickness)
                    .clipShape(Capsule())
                    indicator(cutout: Theme.raised(scheme))
                        .offset(x: markerX)
                        .animation(spatialAnimation, value: markerX)
                        .opacity(value == nil ? 0 : 1)
                        .animation(opacityAnimation, value: value == nil)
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
