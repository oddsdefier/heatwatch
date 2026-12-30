import AppKit
import SwiftUI

struct OverflowScroll<Content: View>: View {
    let maxHeight: CGFloat
    var fixedHeight = false
    @ViewBuilder let content: Content
    @StateObject private var measure = OverflowMeasure()

    private var overflows: Bool { measure.height > maxHeight + 0.5 }
    private var viewport: CGFloat { fixedHeight ? maxHeight : min(max(measure.height, 1), maxHeight) }

    var body: some View {
        ScrollView(.vertical) {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    guard height.isFinite, height >= 0 else { return }
                    if abs(height - measure.height) > 0.5 {
                        measure.height = height
                    }
                }
                .background {
                    if overflows {
                        ScrollerStyle().allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        }
        .scrollIndicators(overflows ? .automatic : .never)
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: viewport, alignment: .top)
    }
}

@MainActor
private final class OverflowMeasure: ObservableObject {
    @Published var height: CGFloat = 0
}

private struct ScrollerStyle: NSViewRepresentable {
    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {
        let environment = context.environment
        view.updateAppearance(scheme: environment.colorScheme, contrast: environment.colorSchemeContrast)
    }

    final class Anchor: NSView {
        private var lastScheme: ColorScheme?
        private var lastContrast: ColorSchemeContrast?
        var tint = NSColor.clear {
            didSet {
                if tint != oldValue, let scroller = enclosingScrollView?.verticalScroller as? SlimScroller {
                    scroller.tint = tint
                    scroller.needsDisplay = true
                }
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func updateAppearance(scheme: ColorScheme, contrast: ColorSchemeContrast) {
            guard lastScheme != scheme || lastContrast != contrast else { return }
            lastScheme = scheme
            lastContrast = contrast
            tint = NSColor(Theme.scrollThumb(scheme, contrast: contrast))
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // SwiftUI attaches its scroller after it inserts the content view.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil,
                      let scroll = enclosingScrollView,
                      let current = scroll.verticalScroller else { return }
                if let existing = current as? SlimScroller {
                    existing.tint = tint
                    existing.needsDisplay = true
                } else {
                    let scroller = SlimScroller(frame: current.frame)
                    scroller.tint = tint
                    scroll.verticalScroller = scroller
                }
                scroll.reflectScrolledClipView(scroll.contentView)
                scroll.flashScrollers()
            }
        }
    }
}

/// Narrow the painted thumb without shrinking the native drag target.
private final class SlimScroller: NSScroller {
    var tint = NSColor.clear
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func drawKnob() {
        let knob = rect(for: .knob)
        guard !knob.isEmpty else { return }
        let width = min(3, knob.width)
        guard width > 0, knob.height > 0 else { return }
        let radius = width / 2
        let thumb = NSRect(x: knob.midX - radius, y: knob.minY, width: width, height: knob.height)
        tint.setFill()
        NSBezierPath(roundedRect: thumb, xRadius: radius, yRadius: radius).fill()
    }
}

extension View {
    func popoverOverflow(width: CGFloat, maxHeight: CGFloat = 520) -> some View {
        OverflowScroll(maxHeight: maxHeight) { self }
            .frame(width: width)
    }
}
