import AppKit
import SwiftUI

/// A track with a colored fill, and an optional marker at the value.
/// Core Animation moves the fill outside this process. A SwiftUI animation would redraw the whole
/// panel on each frame, which cost more than all other panel work together.
struct MeterBar: NSViewRepresentable {
    struct Marker {
        let ink: Color
        let cutout: Color
    }

    /// Nil means unavailable: the track stays empty and the marker hides.
    let fraction: Double?
    let tint: Color
    let track: Color
    let thickness: CGFloat
    /// Smallest visible fill, so a value near zero still shows.
    var minimumFill: CGFloat = 0
    /// Fractions where the surface color cuts the bar.
    var gaps: [Double] = []
    var gapColor: Color = .clear
    var marker: Marker?

    static let markerWidth: CGFloat = 2
    static let markerSize: CGFloat = 10
    static let gapWidth: CGFloat = 1.5

    func makeNSView(context: Context) -> MeterView { MeterView() }

    func updateNSView(_ view: MeterView, context: Context) {
        let environment = context.environment
        func resolved(_ color: Color) -> CGColor { color.resolve(in: environment).cgColor }
        view.show(MeterView.Content(
            fraction: fraction.map { max(0, min(1, $0)) },
            tint: resolved(tint),
            track: resolved(track),
            thickness: thickness,
            minimumFill: minimumFill,
            gaps: gaps,
            gapColor: resolved(gapColor),
            markerInk: marker.map { resolved($0.ink) },
            markerCutout: marker.map { resolved($0.cutout) }
        ), reduceMotion: environment.accessibilityReduceMotion)
    }
}

final class MeterView: NSView {
    struct Content: Equatable {
        let fraction: Double?
        let tint: CGColor
        let track: CGColor
        let thickness: CGFloat
        let minimumFill: CGFloat
        let gaps: [Double]
        let gapColor: CGColor
        let markerInk: CGColor?
        let markerCutout: CGColor?
    }

    private let bar = CALayer()
    private let fill = CALayer()
    private let marker = CALayer()
    private let needle = CALayer()
    private var gapLayers: [CALayer] = []
    private var content: Content?
    private var placedSize: CGSize = .zero

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        bar.masksToBounds = true
        fill.anchorPoint = .zero
        needle.cornerRadius = MeterBar.markerWidth / 2
        needle.frame = CGRect(x: 1.5, y: 1, width: MeterBar.markerWidth, height: MeterBar.markerSize)
        marker.bounds.size = CGSize(width: MeterBar.markerWidth + 3, height: MeterBar.markerSize + 2)
        marker.cornerRadius = marker.bounds.width / 2
        marker.addSublayer(needle)
        bar.addSublayer(fill)
        layer?.addSublayer(bar)
        layer?.addSublayer(marker)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Rows own hover and click, so the meter never takes the pointer.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ next: Content, reduceMotion: Bool) {
        guard next != content else { return }
        content = next
        guard placedSize != .zero else { return needsLayout = true }
        apply(spatial: reduceMotion ? nil : Motion.meterTiming, tone: Motion.hoverTiming)
    }

    override func layout() {
        super.layout()
        guard bounds.size != placedSize else { return }
        placedSize = bounds.size
        apply(spatial: nil, tone: nil)
    }

    private func apply(spatial: MotionTiming?, tone: MotionTiming?) {
        guard let content, placedSize.width > 0 else { return }
        let width = placedSize.width
        let thickness = content.thickness
        let raw = CGFloat(content.fraction ?? 0) * width
        let filled = content.fraction == nil ? 0 : min(width, max(content.minimumFill, raw))
        let visible: Float = content.fraction == nil ? 0 : 1

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        bar.frame = CGRect(x: 0, y: (placedSize.height - thickness) / 2, width: width, height: thickness)
        bar.cornerRadius = thickness / 2
        set(bar, "backgroundColor", content.track, tone)

        fill.bounds.size.height = thickness
        set(fill, "bounds.size.width", filled, spatial)
        set(fill, "backgroundColor", content.tint, tone)
        set(fill, "opacity", visible, tone)

        placeGaps(content, width: width)

        marker.isHidden = content.markerInk == nil
        if let ink = content.markerInk {
            let x = min(width - MeterBar.markerWidth / 2, max(MeterBar.markerWidth / 2, max(thickness, raw)))
            marker.position.y = placedSize.height / 2
            set(marker, "position.x", x, spatial)
            set(marker, "opacity", visible, tone)
            marker.backgroundColor = content.markerCutout
            needle.backgroundColor = ink
        }
    }

    private func placeGaps(_ content: Content, width: CGFloat) {
        while gapLayers.count < content.gaps.count {
            let gap = CALayer()
            bar.addSublayer(gap)
            gapLayers.append(gap)
        }
        while gapLayers.count > content.gaps.count { gapLayers.removeLast().removeFromSuperlayer() }
        for (gap, fraction) in zip(gapLayers, content.gaps) {
            gap.backgroundColor = content.gapColor
            gap.frame = CGRect(x: fraction * width - MeterBar.gapWidth / 2, y: 0,
                               width: MeterBar.gapWidth, height: content.thickness)
        }
    }

    /// Sets a value, and moves to it from what is on screen now when a timing is given.
    private func set(_ layer: CALayer, _ key: String, _ value: Any, _ timing: MotionTiming?) {
        let old = layer.value(forKeyPath: key)
        guard !(value as AnyObject).isEqual(old) else { return }
        let shown = layer.presentation()?.value(forKeyPath: key) ?? old
        layer.setValue(value, forKeyPath: key)
        guard let timing else { return layer.removeAnimation(forKey: key) }
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = shown
        animation.toValue = value
        animation.duration = timing.duration
        animation.timingFunction = timing.mediaTimingFunction
        layer.add(animation, forKey: key)
    }
}
