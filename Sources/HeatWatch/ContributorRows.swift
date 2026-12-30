import AppKit
import SwiftUI
import HeatWatchCore

// MARK: Row Identity, Icon, & Order Freeze

enum ContributorRowIcon {
    case app(String)
    case tool
    case system
    case agent(id: String, kind: AgentKind)
}

enum InlineRowPrimaryAction {
    case none
    case quitApp(optionHeld: Bool, onQuit: () -> Void, onForceQuit: () -> Void)
    case processControls(
        isPaused: Bool,
        optionHeld: Bool,
        onPauseToggle: () -> Void,
        onStop: () -> Void,
        onForceStop: () -> Void
    )
    case agentControls(
        isThrottled: Bool,
        isPaused: Bool,
        optionHeld: Bool,
        canControl: Bool,
        onThrottleToggle: () -> Void,
        onResume: (() -> Void)?,
        onOptimize: () -> Void,
        onForceStop: (() -> Void)?
    )
}

@MainActor
private enum ContributorIconCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let store = NSCache<NSString, NSImage>()
        store.countLimit = 64
        return store
    }()

    private static var vendorPathCache: [String: String?] = [:]

    /// A CLI has no icon of its own. Use the icon of the same vendor's installed app.
    static func vendorIcon(agentID: String) -> NSImage? {
        if let cachedPath = vendorPathCache[agentID] {
            return cachedPath.map(icon(forFile:))
        }
        let bundleID: String
        switch agentID {
        case "claude-code": bundleID = "com.anthropic.claudefordesktop"
        case "codex": bundleID = "com.openai.codex"
        case "gemini-cli": bundleID = "com.google.GeminiMacOS"
        case "agy": bundleID = "com.google.antigravity"
        case "cursor-agent": bundleID = "com.todesktop.230313mzl4w4u92"
        case "opencode": bundleID = "ai.opencode.desktop"
        default:
            vendorPathCache[agentID] = .some(nil)
            return nil
        }
        let path = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?.path
        vendorPathCache[agentID] = .some(path)
        return path.map(icon(forFile:))
    }

    static func icon(forFile path: String) -> NSImage {
        let key = path as NSString
        if let existing = cache.object(forKey: key) {
            return existing
        }
        let image = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(image, forKey: key)
        return image
    }
}

/// Freezes displayed row ID order while hovering, arming, or running an in-row action so live
/// 2 to 5 second telemetry updates never swap a different app under the cursor before a click.
@MainActor
final class RowOrderState: ObservableObject {
    @Published private(set) var hoveredRowID: String?
    @Published private(set) var optionHeld = false
    @Published private(set) var isOrderFrozen = false

    private var frozenIDs: [String] = []
    private var thawTask: Task<Void, Never>?

    func updateHover(index: Int?, orderedIDs: [String], locked: Bool) {
        if let index, index >= 0, index < orderedIDs.count {
            thawTask?.cancel()
            thawTask = nil
            if !isOrderFrozen {
                frozenIDs = orderedIDs
                isOrderFrozen = true
            }
            let nextID = orderedIDs[index]
            if hoveredRowID != nextID {
                hoveredRowID = nextID
            }
        } else {
            if hoveredRowID != nil {
                hoveredRowID = nil
            }
            if optionHeld {
                optionHeld = false
            }
            scheduleThawIfNeeded(locked: locked)
        }
    }

    func setOptionHeld(_ held: Bool) {
        if optionHeld != held {
            optionHeld = held
        }
    }

    func syncLock(locked: Bool, orderedIDs: [String]) {
        if locked {
            thawTask?.cancel()
            thawTask = nil
            if !isOrderFrozen {
                frozenIDs = orderedIDs
                isOrderFrozen = true
            }
        } else {
            scheduleThawIfNeeded(locked: false)
        }
    }

    func ordered<Row>(_ rows: [Row], id: (Row) -> String, locked: Bool) -> [Row] {
        guard (isOrderFrozen || locked), !frozenIDs.isEmpty else {
            return rows
        }
        var byID: [String: Row] = [:]
        byID.reserveCapacity(rows.count)
        for row in rows {
            byID[id(row)] = row
        }
        var result: [Row] = []
        result.reserveCapacity(rows.count)
        var seen: Set<String> = []
        for savedID in frozenIDs {
            if let match = byID[savedID] {
                result.append(match)
                seen.insert(savedID)
            }
        }
        for row in rows where result.count < rows.count {
            let rowID = id(row)
            if !seen.contains(rowID) {
                result.append(row)
                seen.insert(rowID)
            }
        }
        return result
    }

    func reset() {
        thawTask?.cancel()
        thawTask = nil
        hoveredRowID = nil
        optionHeld = false
        isOrderFrozen = false
        frozenIDs = []
    }

    private func scheduleThawIfNeeded(locked: Bool) {
        guard hoveredRowID == nil, !locked, isOrderFrozen else { return }
        thawTask?.cancel()
        thawTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled, self.hoveredRowID == nil else { return }
            self.isOrderFrozen = false
            self.frozenIDs = []
        }
    }
}

// MARK: AppKit Row Hover + Option-Key Tracker

/// AppKit `NSTrackingArea` (`.activeAlways`) pointer tracker for contributor lists inside a
/// `.nonactivatingPanel`: never fights child `Menu` controls and tracks Option (`⌥`) while hovering.
struct InlineRowHoverTracker: NSViewRepresentable {
    let rowCount: Int
    let rowHeight: CGFloat
    let rowSpacing: CGFloat
    let onHoverIndex: (Int?) -> Void
    var onOptionHeld: ((Bool) -> Void)? = nil

    func makeNSView(context: Context) -> TrackingNSView {
        let view = TrackingNSView()
        view.configure(
            rowCount: rowCount,
            rowHeight: rowHeight,
            rowSpacing: rowSpacing,
            onHoverIndex: onHoverIndex,
            onOptionHeld: onOptionHeld
        )
        return view
    }

    func updateNSView(_ nsView: TrackingNSView, context: Context) {
        nsView.configure(
            rowCount: rowCount,
            rowHeight: rowHeight,
            rowSpacing: rowSpacing,
            onHoverIndex: onHoverIndex,
            onOptionHeld: onOptionHeld
        )
    }

    static func dismantleNSView(_ nsView: TrackingNSView, coordinator: ()) {
        nsView.teardown(clearCallbacks: true)
    }

    @MainActor
    final class TrackingNSView: NSView {
        private var rowCount = 0
        private var rowHeight: CGFloat = 35
        private var rowSpacing: CGFloat = 2
        private var onHoverIndex: ((Int?) -> Void)?
        private var onOptionHeld: ((Bool) -> Void)?
        private var trackingArea: NSTrackingArea?
        private var flagsMonitor: Any?
        private var pointerInside = false

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        func configure(
            rowCount: Int,
            rowHeight: CGFloat,
            rowSpacing: CGFloat,
            onHoverIndex: @escaping (Int?) -> Void,
            onOptionHeld: ((Bool) -> Void)?
        ) {
            self.rowCount = rowCount
            self.rowHeight = rowHeight
            self.rowSpacing = rowSpacing
            self.onHoverIndex = onHoverIndex
            self.onOptionHeld = onOptionHeld
        }

        func teardown(clearCallbacks: Bool = false) {
            removeFlagsMonitor()
            if let existing = trackingArea {
                removeTrackingArea(existing)
                trackingArea = nil
            }
            let optionCallback = pointerInside ? onOptionHeld : nil
            let hoverCallback = pointerInside ? onHoverIndex : nil
            pointerInside = false
            if clearCallbacks {
                onHoverIndex = nil
                onOptionHeld = nil
            }
            if optionCallback != nil || hoverCallback != nil {
                DispatchQueue.main.async {
                    optionCallback?(false)
                    hoverCallback?(nil)
                }
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                teardown(clearCallbacks: false)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            pointerInside = true
            installFlagsMonitorIfNeeded()
            onOptionHeld?(event.modifierFlags.contains(.option))
            update(for: event)
        }

        override func mouseMoved(with event: NSEvent) {
            if !pointerInside {
                pointerInside = true
                installFlagsMonitorIfNeeded()
            }
            onOptionHeld?(event.modifierFlags.contains(.option))
            update(for: event)
        }

        override func mouseExited(with event: NSEvent) {
            pointerInside = false
            removeFlagsMonitor()
            onOptionHeld?(false)
            onHoverIndex?(nil)
        }

        private func installFlagsMonitorIfNeeded() {
            guard flagsMonitor == nil, onOptionHeld != nil else { return }
            flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                guard let self, self.pointerInside else { return event }
                self.onOptionHeld?(event.modifierFlags.contains(.option))
                return event
            }
        }

        private func removeFlagsMonitor() {
            if let monitor = flagsMonitor {
                NSEvent.removeMonitor(monitor)
                flagsMonitor = nil
            }
        }

        private func update(for event: NSEvent) {
            guard rowCount > 0 else {
                onHoverIndex?(nil)
                return
            }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else {
                onHoverIndex?(nil)
                return
            }
            let stride = max(1, rowHeight + rowSpacing)
            let index = Int(floor(point.y / stride))
            if index >= 0 && index < rowCount {
                onHoverIndex?(index)
            } else {
                onHoverIndex?(nil)
            }
        }
    }
}

// MARK: Hold-to-Confirm Destructive Control (1.6s linear fill, 200ms ease-out drain)

@MainActor
private final class RowHoverBox: ObservableObject {
    @Published var hovering = false
}

/// Grows the confirm buttons from the edge the pointer is on.
/// Arming replaces the whole row view, so a transition inside the row does not run.
private struct ArmedEntrance: ViewModifier {
    let reduceMotion: Bool
    @StateObject private var entrance = EntranceBox()

    func body(content: Content) -> some View {
        content
            .opacity(entrance.shown ? 1 : 0)
            .scaleEffect(entrance.shown || reduceMotion ? 1 : 0.95, anchor: .trailing)
            .onAppear {
                withAnimation(reduceMotion ? Motion.reducedFade : Motion.enter) { entrance.shown = true }
            }
    }
}

@MainActor
private final class EntranceBox: ObservableObject {
    @Published var shown = false
}

@MainActor
private final class RowActionHintBox: ObservableObject {
    @Published var label: String?
}

@MainActor
private final class HoldButtonState: ObservableObject {
    @Published var progress: CGFloat = 0
    @Published var isHolding = false
    @Published var hovered = false
    var committed = false
    var holdTask: Task<Void, Never>?
    private var pendingConfirm: (() -> Void)?

    func start(durationSeconds: Double, reduceMotion: Bool, onConfirm: @escaping () -> Void) {
        holdTask?.cancel()
        let safeDuration = durationSeconds.isFinite ? max(0.05, min(10.0, durationSeconds)) : 1.6
        pendingConfirm = onConfirm
        isHolding = true
        committed = false
        if !reduceMotion {
            withAnimation(.linear(duration: safeDuration)) {
                progress = 1.0
            }
        } else {
            progress = 1.0
        }
        let ms = Int((safeDuration * 1000).rounded())
        holdTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(ms))
            guard let self, !Task.isCancelled, self.isHolding else { return }
            self.commitPending()
        }
    }

    func cancel(reduceMotion: Bool) {
        holdTask?.cancel()
        holdTask = nil
        pendingConfirm = nil
        isHolding = false
        if !reduceMotion {
            withAnimation(Motion.holdDrain) {
                progress = 0
            }
        } else {
            progress = 0
        }
    }

    func commit(onConfirm: () -> Void) {
        holdTask?.cancel()
        holdTask = nil
        pendingConfirm = nil
        committed = true
        isHolding = false
        progress = 0
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        onConfirm()
    }

    private func commitPending() {
        let handler = pendingConfirm
        pendingConfirm = nil
        holdTask?.cancel()
        holdTask = nil
        committed = true
        isHolding = false
        progress = 0
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        handler?()
    }

    func teardown() {
        holdTask?.cancel()
        holdTask = nil
        pendingConfirm = nil
        isHolding = false
        hovered = false
        progress = 0
        committed = false
    }
}

struct HoldConfirmButton: View {
    let title: String
    var compact: Bool = false
    var durationSeconds: Double = 1.6
    var accessibilityLabelText: String? = nil
    let onConfirm: () -> Void

    @StateObject private var state = HoldButtonState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var radius: CGFloat { 6 }
    private var safeDuration: Double {
        durationSeconds.isFinite ? max(0.05, min(10.0, durationSeconds)) : 1.6
    }

    var body: some View {
        let crimson = Theme.crimson(scheme)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)

        ZStack {
            shape.fill(crimson.opacity(state.hovered || state.isHolding ? 0.16 : 0.10))

            if !reduceMotion {
                Rectangle()
                    .fill(crimson.opacity(0.38))
                    .scaleEffect(x: max(0, min(1, state.progress)), y: 1, anchor: .leading)
                    .clipShape(shape)
                    .allowsHitTesting(false)
            } else if state.isHolding {
                shape
                    .fill(crimson.opacity(0.28))
                    .allowsHitTesting(false)
            }

            HStack(spacing: 3) {
                Image(systemName: "bolt.fill")
                    .font(IconSize.micro)
                    .accessibilityHidden(true)
                Text(title)
                    .font(TypeRamp.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(state.isHolding ? Color.primary : crimson)
            .padding(.horizontal, compact ? 7 : 9)
        }
        .frame(height: 24)
        .fixedSize(horizontal: true, vertical: false)
        .overlay(
            shape.strokeBorder(
                crimson.opacity(state.isHolding ? 0.65 : (state.hovered ? 0.45 : 0.30)),
                lineWidth: Theme.hairline(displayScale)
            )
        )
        .scaleEffect(state.isHolding && !reduceMotion ? 0.97 : 1.0)
        .animation(reduceMotion ? Motion.reducedFade : Motion.press, value: state.isHolding)
        .contentShape(Rectangle())
        .onHover { state.hovered = $0 }
        .overlay {
            GeometryReader { geo in
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .local)
                            .onChanged { value in
                                let slopBounds = CGRect(origin: .zero, size: geo.size).insetBy(dx: -10, dy: -10)
                                if slopBounds.contains(value.location) {
                                    if !state.isHolding && !state.committed {
                                        state.start(
                                            durationSeconds: safeDuration,
                                            reduceMotion: reduceMotion,
                                            onConfirm: onConfirm
                                        )
                                    }
                                } else if state.isHolding {
                                    state.cancel(reduceMotion: reduceMotion)
                                }
                            }
                            .onEnded { _ in
                                if !state.committed {
                                    state.cancel(reduceMotion: reduceMotion)
                                }
                                state.committed = false
                            }
                    )
            }
        }
        .onDisappear {
            state.teardown()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(accessibilityLabelText ?? title)
        .accessibilityHint("Hold \(String(format: "%.1f", safeDuration)) seconds to confirm, or activate with the keyboard")
        .accessibilityAction {
            state.commit(onConfirm: onConfirm)
        }
        .help("Hold \(String(format: "%.1f", safeDuration))s to confirm. Unsaved work is lost.")
    }
}

// MARK: Interactive Banner Row (Inline Action + Dismiss + Hover/Press Pause)

struct InteractiveBannerRow: View {
    let tone: BannerTone
    let text: String
    var actionTitle: String? = nil
    var actionDestructive: Bool = false
    var dismissible: Bool = false
    var onAction: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil
    var onHoverChanged: ((Bool) -> Void)? = nil
    var onPressChanged: ((Bool) -> Void)? = nil

    @StateObject private var dismissHover = RowHoverBox()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var symbol: String {
        switch tone {
        case .warning: return "exclamationmark.triangle.fill"
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle"
        }
    }

    private var iconTint: Color {
        switch tone {
        case .warning: return Theme.amber(scheme)
        case .success: return Theme.emerald(scheme)
        case .info: return Theme.mutedText(scheme)
        }
    }

    private var borderTint: Color {
        switch tone {
        case .warning: return Theme.warningBorder(scheme)
        case .success: return Theme.successBorder(scheme)
        case .info: return Theme.cardBorder(scheme)
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: symbol)
                .font(IconSize.inline)
                .foregroundStyle(iconTint)
                .accessibilityHidden(true)

            Text(text)
                .font(TypeRamp.body)
                .foregroundStyle(.primary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let actionTitle, let onAction {
                Button(action: onAction) {
                    Text(actionTitle)
                        .font(TypeRamp.caption.weight(.semibold))
                        .foregroundStyle(actionDestructive ? Theme.crimson(scheme) : Color.primary)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(
                            actionDestructive
                                ? Theme.wash(.crimson, scheme)
                                : Theme.hoverFill(scheme),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(
                                    actionDestructive
                                        ? Theme.crimson(scheme).opacity(0.32)
                                        : Theme.cardBorder(scheme),
                                    lineWidth: Theme.hairline(displayScale)
                                )
                        )
                }
                .buttonStyle(PressButtonStyle(pressedScale: 0.97))
                .focusable(false)
                .focusEffectDisabled()
            }

            if dismissible, let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(IconSize.micro)
                        .foregroundStyle(dismissHover.hovering ? Color.primary : Theme.mutedText(scheme))
                        .frame(width: 20, height: 20)
                        .background(
                            dismissHover.hovering ? Theme.hoverFill(scheme) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressButtonStyle(pressedScale: 0.97))
                .focusable(false)
                .focusEffectDisabled()
                .onHover { dismissHover.hovering = $0 }
                .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: dismissHover.hovering)
                .accessibilityLabel("Dismiss notice")
                .help("Dismiss")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card(scheme), in: shape)
        .overlay(shape.strokeBorder(borderTint, lineWidth: Theme.hairline(displayScale)))
        .onHover { onHoverChanged?($0) }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in onPressChanged?(true) }
                .onEnded { _ in onPressChanged?(false) }
        )
        .onDisappear {
            dismissHover.hovering = false
            onHoverChanged?(false)
            onPressChanged?(false)
        }
    }
}

// MARK: Interactive Usage Row (Exact 35pt Height, Hover Quick Actions, Inline Confirm, In-Flight State)

struct InteractiveUsageRow<TrailingMenu: View>: View {
    static var rowHeight: CGFloat { 35 }
    static var rowBleed: CGFloat { 8 }

    let iconKind: ContributorRowIcon
    let name: String
    let subtitle: String?
    let fraction: Double
    let value: Double
    let barTint: Color
    let valueTint: Color
    let dimmed: Bool
    let hovered: Bool
    let hasTrailingActions: Bool
    var primaryAction: InlineRowPrimaryAction = .none
    var armedAction: ArmedRowAction? = nil
    var activeAction: ActiveRowAction? = nil
    var onConfirmArmed: (() -> Void)? = nil
    var onCancelArmed: (() -> Void)? = nil
    var onForceEscalateActive: (() -> Void)? = nil
    let onTap: (() -> Void)?
    @ViewBuilder let trailingMenu: () -> TrailingMenu

    @StateObject private var actionHint = RowActionHintBox()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let interactive = onTap != nil || hasTrailingActions
        let isArmed = armedAction != nil
        let isActive = activeAction != nil
        let effectiveDimmed = dimmed || (isActive && !(activeAction?.justCompleted ?? false))

        let rowBackground: Color = {
            if let armed = armedAction {
                return armed.kind.isHoldForce
                    ? Theme.crimson(scheme).opacity(0.08)
                    : Theme.rowHover(scheme)
            }
            if hovered && interactive {
                return Theme.rowHover(scheme)
            }
            return Color.clear
        }()

        let rowBorder: Color = {
            if let armed = armedAction {
                return armed.kind.isHoldForce
                    ? Theme.crimson(scheme).opacity(0.28)
                    : Theme.cardBorder(scheme)
            }
            return Color.clear
        }()

        let rowContent = HStack(spacing: 8) {
            icon(dimmed: effectiveDimmed)
                .frame(width: 20, height: 20)
                .opacity(isActive && !(activeAction?.justCompleted ?? false) ? 0.72 : 1.0)
                .accessibilityHidden(true)

            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(name)
                    .font(TypeRamp.body)
                    .foregroundStyle(effectiveDimmed ? Theme.mutedText(scheme) : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                if let effectiveSubtitle = resolvedSubtitle {
                    let subtitleText = Text(effectiveSubtitle.text)
                        .font(TypeRamp.caption.weight(effectiveSubtitle.emphasized ? .medium : .regular))
                        .monospacedDigit()
                        .foregroundStyle(effectiveSubtitle.color)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        // The data-loss warning keeps its full width. The name gives way.
                        .layoutPriority(isArmed ? 2 : 0)
                    if let armed = armedAction {
                        subtitleText.help(armedHelp(armed))
                    } else {
                        subtitleText
                    }
                }
            }
            .opacity(isActive && !(activeAction?.justCompleted ?? false) ? 0.78 : 1.0)

            Spacer(minLength: 6)

            trailingCluster(interactive: interactive)
        }
        .padding(.horizontal, Self.rowBleed)
        .padding(.vertical, 6)
        .frame(height: Self.rowHeight)
        .background(
            rowBackground,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(rowBorder, lineWidth: Theme.hairline(displayScale))
        )
        .contentShape(Rectangle())

        Group {
            if let onTap, !isArmed, !isActive {
                Button(action: onTap) { rowContent }
                    .buttonStyle(PressButtonStyle(pressedScale: 0.99))
                    .focusable(false)
                    .focusEffectDisabled()
            } else {
                rowContent
            }
        }
        .onChange(of: hovered) { _, isNowHovered in
            if !isNowHovered && actionHint.label != nil {
                actionHint.label = nil
            }
        }
        .onChange(of: isArmed) { _, armedNow in
            if armedNow && actionHint.label != nil {
                actionHint.label = nil
            }
        }
        .onChange(of: isActive) { _, activeNow in
            if activeNow && actionHint.label != nil {
                actionHint.label = nil
            }
        }
        .onDisappear {
            if actionHint.label != nil {
                actionHint.label = nil
            }
        }
    }

    private var resolvedSubtitle: (text: String, color: Color, emphasized: Bool)? {
        if let active = activeAction {
            let color = active.justCompleted ? Theme.emerald(scheme) : Theme.mutedText(scheme)
            return (active.label, color, active.justCompleted)
        }
        if let armed = armedAction {
            let color = armed.kind.isHoldForce ? Theme.crimson(scheme) : Theme.mutedText(scheme)
            return (armed.summary, color, false)
        }
        if hovered, let hint = actionHint.label {
            return (hint, Color.primary, true)
        }
        if let subtitle {
            return (subtitle, Theme.mutedText(scheme), false)
        }
        return nil
    }

    private func armedHelp(_ armed: ArmedRowAction) -> String {
        guard armed.helperCount > 0 else { return "\(name): \(armed.summary)" }
        return "\(name): \(armed.summary). Child processes: \(armed.helperCount)"
    }

    @ViewBuilder
    private func trailingCluster(interactive: Bool) -> some View {
        if let armed = armedAction {
            HStack(spacing: 4) {
                if armed.kind.isHoldForce {
                    HoldConfirmButton(
                        title: armed.kind.buttonTitle,
                        compact: true,
                        accessibilityLabelText: "\(armed.kind.buttonTitle) \(name)"
                    ) {
                        onConfirmArmed?()
                    }
                } else {
                    InlineRowPillButton(
                        title: armed.kind.buttonTitle,
                        tint: Theme.coral(scheme),
                        fill: Theme.wash(.coral, scheme),
                        border: Theme.coral(scheme).opacity(0.32),
                        accessibilityLabelText: "\(armed.kind.buttonTitle) \(name)"
                    ) {
                        onConfirmArmed?()
                    }
                }
                InlineRowPillButton(
                    title: "Cancel",
                    tint: Theme.mutedText(scheme),
                    fill: Theme.hoverFill(scheme),
                    border: Theme.cardBorder(scheme),
                    accessibilityLabelText: "Cancel \(name) action"
                ) {
                    onCancelArmed?()
                }
            }
            .modifier(ArmedEntrance(reduceMotion: reduceMotion))
        } else {
            restingCluster(interactive: interactive)
        }
    }

    @ViewBuilder
    private func restingCluster(interactive: Bool) -> some View {
        let safeValue = value.isFinite ? max(0, min(99_999, value)) : 0
        let roundedPct = Int(safeValue.rounded())

        if let active = activeAction {
            HStack(spacing: 6) {
                if active.justCompleted {
                    Image(systemName: "checkmark.circle.fill")
                        .font(IconSize.inline)
                        .foregroundStyle(Theme.emerald(scheme))
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.90)))
                        .accessibilityHidden(true)
                } else {
                    if active.showSpinner {
                        if reduceMotion {
                            Text("…")
                                .font(TypeRamp.readoutSmall)
                                .foregroundStyle(Theme.mutedText(scheme))
                                .accessibilityLabel("Working")
                        } else {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.75)
                                .frame(width: 14, height: 14)
                        }
                    }
                    if active.canForceEscalate, let escalate = onForceEscalateActive {
                        HoldConfirmButton(
                            title: "Force",
                            compact: true,
                            accessibilityLabelText: "Hold to force quit \(name)"
                        ) {
                            escalate()
                        }
                    }
                }
            }
            .animation(reduceMotion ? Motion.reducedFade : Motion.iconSwap, value: active.justCompleted)
            .frame(minWidth: 26, alignment: .trailing)
        } else if case .processControls(true, _, let onResume, _, _) = primaryAction, !hovered {
            // Persistent Resume pill on paused rows even without hovering.
            HStack(spacing: 8) {
                InlineRowPillButton(
                    title: "Resume",
                    tint: Theme.emerald(scheme),
                    fill: Theme.wash(.emerald, scheme),
                    border: Theme.emerald(scheme).opacity(0.30),
                    accessibilityLabelText: "Resume \(name)"
                ) {
                    onResume()
                }
                Text("\(roundedPct)%")
                    .font(TypeRamp.readout)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(valueTint)
                    .frame(width: 42, alignment: .trailing)
                trailingMenuSlot(interactive: interactive)
            }
        } else if case .agentControls(_, true, _, _, _, let onResume?, _, _) = primaryAction, !hovered {
            HStack(spacing: 8) {
                InlineRowPillButton(
                    title: "Resume",
                    tint: Theme.emerald(scheme),
                    fill: Theme.wash(.emerald, scheme),
                    border: Theme.emerald(scheme).opacity(0.30),
                    accessibilityLabelText: "Resume \(name)"
                ) {
                    onResume()
                }
                Text("\(roundedPct)%")
                    .font(TypeRamp.readout)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(valueTint)
                    .frame(width: 42, alignment: .trailing)
                trailingMenuSlot(interactive: interactive)
            }
        } else if hovered, hasHoverQuickActions {
            // 138pt trailing budget: % stays visible; quick actions + ellipsis touch with 0px dead gap.
            HStack(spacing: 8) {
                Text("\(roundedPct)%")
                    .font(TypeRamp.readout)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(valueTint)
                    .frame(width: 42, alignment: .trailing)

                HStack(spacing: 0) {
                    hoverQuickActionControls
                    trailingMenuSlot(interactive: interactive)
                }
            }
        } else {
            HStack(spacing: 8) {
                InteractiveUsageBar(
                    fraction: fraction,
                    tint: dimmed ? Theme.neutralBar(scheme) : barTint,
                    hovered: hovered && interactive
                )
                .frame(width: 54)

                Text("\(roundedPct)%")
                    .font(TypeRamp.readout)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(valueTint)
                    .frame(width: 42, alignment: .trailing)

                trailingMenuSlot(interactive: interactive)
            }
        }
    }

    private var hasHoverQuickActions: Bool {
        switch primaryAction {
        case .none: return false
        case .quitApp, .processControls, .agentControls: return true
        }
    }

    @ViewBuilder
    private var hoverQuickActionControls: some View {
        switch primaryAction {
        case .none:
            EmptyView()
        case .quitApp(let optionHeld, let onQuit, let onForceQuit):
            if optionHeld {
                HoldConfirmButton(
                    title: "Force",
                    compact: true,
                    accessibilityLabelText: "Hold to force quit \(name)"
                ) {
                    onForceQuit()
                }
                .padding(.trailing, 2)
            } else {
                InlineRowPillButton(
                    title: "Quit",
                    tint: Color.primary,
                    fill: Theme.hoverFill(scheme),
                    border: Theme.cardBorder(scheme),
                    accessibilityLabelText: "Quit \(name)"
                ) {
                    onQuit()
                }
                .padding(.trailing, 2)
                .help("Quit \(name) (⌥ to Force Quit)")
            }
        case .processControls(let isPaused, let optionHeld, let onPauseToggle, let onStop, let onForceStop):
            if optionHeld {
                HoldConfirmButton(
                    title: "Force",
                    compact: true,
                    accessibilityLabelText: "Hold to force stop \(name)"
                ) {
                    onForceStop()
                }
                .padding(.trailing, 2)
            } else {
                HStack(spacing: 0) {
                    InlineRowIconButton(
                        symbol: isPaused ? "play.fill" : "pause.fill",
                        tint: isPaused ? Theme.emerald(scheme) : Color.primary,
                        hoverTitle: isPaused ? "Resume tree" : "Pause tree",
                        helpText: isPaused ? "Resume \(name)" : "Pause \(name)",
                        onHoverTitle: { actionHint.label = $0 }
                    ) {
                        onPauseToggle()
                    }
                    InlineRowIconButton(
                        symbol: "stop.fill",
                        tint: Theme.coral(scheme),
                        hoverTitle: "Stop tree",
                        helpText: "Stop \(name) and its children (⌥ to Force Stop)",
                        onHoverTitle: { actionHint.label = $0 }
                    ) {
                        onStop()
                    }
                }
            }
        case .agentControls(let isThrottled, let isPaused, let optionHeld, let canControl, let onThrottleToggle, let onResume, let onOptimize, let onForceStop):
            if optionHeld, let onForceStop {
                HoldConfirmButton(
                    title: "Force",
                    compact: true,
                    accessibilityLabelText: "Hold to force stop \(name)"
                ) {
                    onForceStop()
                }
                .padding(.trailing, 2)
            } else if isPaused, let onResume {
                InlineRowPillButton(
                    title: "Resume",
                    tint: Theme.emerald(scheme),
                    fill: Theme.wash(.emerald, scheme),
                    border: Theme.emerald(scheme).opacity(0.30),
                    accessibilityLabelText: "Resume \(name)"
                ) {
                    onResume()
                }
                .padding(.trailing, 2)
                .help("Resume \(name)")
            } else {
                HStack(spacing: 0) {
                    if canControl {
                        InlineRowIconButton(
                            symbol: isThrottled ? "leaf.fill" : "leaf",
                            tint: isThrottled ? Theme.emerald(scheme) : Color.primary,
                            hoverTitle: isThrottled ? "Restore speed" : "Shift to E-cores",
                            helpText: isThrottled
                                ? "Restore \(name) speed"
                                : "Shift \(name) to E-cores",
                            onHoverTitle: { actionHint.label = $0 }
                        ) {
                            onThrottleToggle()
                        }
                    }
                    InlineRowIconButton(
                        symbol: "slider.horizontal.3",
                        tint: Color.primary,
                        hoverTitle: "Optimize",
                        helpText: "Optimize \(name)",
                        onHoverTitle: { actionHint.label = $0 }
                    ) {
                        onOptimize()
                    }
                }
            }
        }
    }

    private func trailingMenuSlot(interactive: Bool) -> some View {
        ZStack {
            Color.clear
            if hasTrailingActions || onTap != nil {
                trailingMenu()
            }
        }
        .frame(width: 26, height: 28)
        .foregroundStyle(hovered && interactive ? Color.primary : Theme.mutedText(scheme))
    }

    @ViewBuilder
    private func icon(dimmed: Bool) -> some View {
        switch iconKind {
        case .app(let path):
            appIcon(ContributorIconCache.icon(forFile: path), dimmed: dimmed)
        case .tool:
            systemBadge("terminal")
        case .system:
            systemBadge("cpu")
        case .agent(let id, let kind):
            if let image = ContributorIconCache.vendorIcon(agentID: id) {
                appIcon(image, dimmed: dimmed)
            } else {
                switch kind {
                case .codingAgent: systemBadge("terminal")
                case .aiIDE: systemBadge("macwindow")
                case .localModel: systemBadge("cube")
                }
            }
        }
    }

    private func appIcon(_ image: NSImage, dimmed: Bool) -> some View {
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: 20, height: 20)
            .saturation(dimmed ? 0.35 : 1.0)
    }

    private func systemBadge(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(IconSize.footer)
            .foregroundStyle(Theme.mutedText(scheme))
            .frame(width: 18, height: 18)
    }
}

// MARK: Compact Row Controls & Meter

private struct InlineRowPillButton: View {
    let title: String
    let tint: Color
    let fill: Color
    let border: Color
    var accessibilityLabelText: String? = nil
    let action: () -> Void
    @StateObject private var hover = RowHoverBox()
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(TypeRamp.caption.weight(.medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(tint)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    fill.opacity(hover.hovering ? 1.0 : 0.85),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(border, lineWidth: Theme.hairline(displayScale))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(PressButtonStyle(pressedScale: 0.97))
        .focusable(false)
        .focusEffectDisabled()
        .onHover { hover.hovering = $0 }
        .onDisappear { hover.hovering = false }
        .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: hover.hovering)
        .accessibilityLabel(accessibilityLabelText ?? title)
    }
}

private struct InlineRowIconButton: View {
    let symbol: String
    let tint: Color
    let hoverTitle: String
    let helpText: String
    let onHoverTitle: (String?) -> Void
    let action: () -> Void
    @StateObject private var hover = RowHoverBox()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(IconSize.micro)
                .foregroundStyle(hover.hovering ? tint : Theme.mutedText(scheme))
                .frame(width: 24, height: 24)
                .background(
                    hover.hovering ? Theme.hoverFill(scheme) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .frame(width: 26, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressButtonStyle(pressedScale: 0.97))
        .focusable(false)
        .focusEffectDisabled()
        .onHover { isHovering in
            hover.hovering = isHovering
            onHoverTitle(isHovering ? hoverTitle : nil)
        }
        .onDisappear {
            if hover.hovering {
                hover.hovering = false
                onHoverTitle(nil)
            }
        }
        .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: hover.hovering)
        .accessibilityLabel(helpText)
        .help(helpText)
    }
}

private struct InteractiveUsageBar: View {
    let fraction: Double
    let tint: Color
    var hovered = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        MeterBar(
            fraction: fraction.isFinite ? max(0, min(1, fraction)) : 0,
            tint: tint,
            track: hovered ? Theme.trackOnHover(scheme) : Theme.track(scheme),
            thickness: 3
        )
        .frame(height: 3)
    }
}
