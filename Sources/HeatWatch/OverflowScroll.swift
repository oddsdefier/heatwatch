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
        view.tint = NSColor(Theme.scrollThumb(environment.colorScheme, contrast: environment.colorSchemeContrast))
    }

    final class Anchor: NSView {
        var tint = NSColor.clear {
            didSet {
                if tint != oldValue, let scroller = enclosingScrollView?.verticalScroller as? SlimScroller {
                    scroller.tint = tint
                    scroller.needsDisplay = true
                }
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // SwiftUI attaches its scroller after it inserts the content view.
            DispatchQueue.main.async { [weak self] in
                guard let self, let scroll = enclosingScrollView, let current = scroll.verticalScroller else { return }
                if !(current is SlimScroller) {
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
        let thumb = NSRect(x: knob.midX - 1.5, y: knob.minY, width: 3, height: knob.height)
        tint.setFill()
        NSBezierPath(roundedRect: thumb, xRadius: 1.5, yRadius: 1.5).fill()
    }
}

extension View {
    func popoverOverflow(width: CGFloat, maxHeight: CGFloat = 520) -> some View {
        OverflowScroll(maxHeight: maxHeight) { self }
            .frame(width: width)
    }
}
