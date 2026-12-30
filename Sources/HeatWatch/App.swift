import AppKit
import Combine
import SwiftUI
import HeatWatchCore

enum CopyState {
    case idle, copied, failed
    var symbol: String {
        switch self {
        case .idle: return "doc.on.doc"
        case .copied: return "checkmark"
        case .failed: return "exclamationmark.triangle"
        }
    }
    var help: String {
        switch self {
        case .idle: return "Copy JSON readings"
        case .copied: return "Copied"
        case .failed: return "Copy failed"
        }
    }
}

/// Thin AppKit/SwiftUI bridge around MonitorCore, SamplingWorker, Timer, and NotificationAdapter.
@MainActor
final class Monitor: ObservableObject {
    @Published var observation: SampleObservation?
    @Published var history: [HistoryPoint] = []
    @Published var copyState = CopyState.idle
    @Published private(set) var panelVisible = false
    @Published private(set) var throttledPIDs: Set<Int32> = []
    /// Session-only record of automatic guard actions. Never exported.
    @Published private(set) var guardLog = GuardActivityLog()

    let preferences: Preferences
    let controller: ProcessController
    private let agentGuard: AgentGuard
    private let worker: SamplingWorker
    private let notifications: NotificationAdapter
    private var core = MonitorCore()
    private var timer: Timer?
    private var currentInterval: TimeInterval = 0
    private let copyResetTimer = HoldTimer()
    private var copyHovered = false
    private var thermalObserver: NSObjectProtocol?
    private var cancellables: Set<AnyCancellable> = []
    private var started = false
    var onUpdate: ((Snapshot?) -> Void)?
    var onSleep: (() -> Void)?
    var hasReadings: Bool { core.latestObservation != nil || observation != nil }

    init(
        preferences: Preferences = .shared,
        controller: ProcessController = ProcessController(),
        worker: SamplingWorker = SamplingWorker(),
        notifications: NotificationAdapter = NotificationAdapter()
    ) {
        self.preferences = preferences
        self.controller = controller
        agentGuard = AgentGuard(controller: controller)
        self.worker = worker
        self.notifications = notifications
    }

    func start() {
        guard !started else { return }
        started = true
        preferences.onAlertsEnabled = { [weak notifications] in
            notifications?.requestPermissionIfNeeded()
        }
        notifications.configureIfNeeded()
        notifications.onAction = { [weak self] request in
            self?.handleNotificationAction(request)
        }
        preferences.$samplingProfile
            .dropFirst()
            .sink { [weak self] _ in self?.rescheduleTimerIfNeeded() }
            .store(in: &cancellables)
        preferences.$autoThrottleHotAgents
            .dropFirst()
            .sink { [weak self] enabled in
                guard let self, !enabled else { return }
                // The next sample lifts the automatic throttles and records it once.
                self.refresh()
            }
            .store(in: &cancellables)

        refresh()
        rescheduleTimerIfNeeded()

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(self, selector: #selector(willSleep),
                                    name: NSWorkspace.willSleepNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(woke),
                                    name: NSWorkspace.didWakeNotification, object: nil)
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stop() {
        started = false
        timer?.invalidate()
        timer = nil
        currentInterval = 0
        cancellables.removeAll()
        copyResetTimer.cancel()
        preferences.onAlertsEnabled = nil
        notifications.onAction = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
            self.thermalObserver = nil
        }
    }

    /// Stops sampling, then lifts automatic throttles. The app must wait for this before it quits.
    func shutdown() async {
        stop()
        await agentGuard.shutdown()
    }

    func syncThrottledPIDs() async {
        let live = await controller.throttledPIDs()
        if throttledPIDs != live {
            throttledPIDs = live
        }
    }

    func refreshAndSyncThrottle() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.syncThrottledPIDs()
            self.refresh()
        }
    }

    private func handleNotificationAction(_ request: NotificationActionRequest) {
        let target = ProcessTarget(pid: request.pid, birth: request.birth)
        Task { @MainActor [weak self, controller] in
            guard let self else { return }
            let report: ActionReport
            switch request.kind {
            case .throttle:
                let outcome = await controller.throttleTree(ProcessScope(root: target))
                report = .adjusted(.throttle, name: request.name, outcome: outcome)
            case .pause:
                report = .adjusted(.pause, name: request.name, outcome: await controller.pauseTree(root: target))
            case .stop:
                report = .ended(.stop, name: request.name, outcome: await controller.stopProcessTree(root: target))
            }
            // The panel can be closed, so a failure needs its own notification.
            if let message = report.message, report.offer == .forceStop || report.tone == .warning {
                self.notifications.deliver([
                    ThermalAlert(category: "action_failed_\(request.pid)", title: "HeatWatch action failed", body: message)
                ])
            }
            await self.syncThrottledPIDs()
            self.refresh()
        }
    }

    private func runGuard(on observation: SampleObservation) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let alerts = await self.agentGuard.respond(to: observation, settings: self.preferences.agentGuardSettings)
            if self.preferences.alertsEnabled { self.notifications.deliver(alerts) }
            await self.publishGuardState()
        }
    }

    private func publishGuardState() async {
        if guardLog != agentGuard.log { guardLog = agentGuard.log }
        await syncThrottledPIDs()
    }

    /// Reverses one logged automatic action.
    func undoGuardEvent(id: Int) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.agentGuard.undo(eventID: id)
            await self.publishGuardState()
            self.refresh()
        }
    }

    /// Exempts the event's target name from future automatic actions, then undoes the event.
    func exemptAndUndoGuardEvent(id: Int) {
        guard let event = guardLog.events.first(where: { $0.id == id }), event.kind != .restored else { return }
        preferences.guardExemptNames.insert(event.target)
        undoGuardEvent(id: id)
    }

    func setPanelVisible(_ visible: Bool) {
        guard panelVisible != visible else { return }
        panelVisible = visible
        let shouldFlushAndRefresh = core.setPanelVisible(visible)
        if visible {
            copyResetTimer.release(.panelHidden)
            if shouldFlushAndRefresh, let latest = core.latestObservation {
                observation = latest
                history = core.latestHistory
            }
            rescheduleTimerIfNeeded()
            refresh()
        } else {
            if copyHovered {
                copyHovered = false
                copyResetTimer.release(.hover)
            }
            copyResetTimer.hold(.panelHidden)
            rescheduleTimerIfNeeded()
        }
    }

    func setCopyHovered(_ hovered: Bool) {
        guard copyHovered != hovered else { return }
        copyHovered = hovered
        if hovered {
            copyResetTimer.hold(.hover)
        } else {
            copyResetTimer.release(.hover)
        }
    }

    private func rescheduleTimerIfNeeded() {
        guard started, !core.sleeping else { return }
        let target = core.desiredInterval(profile: preferences.samplingProfile)
        guard timer == nil || abs(currentInterval - target) > 0.1 else { return }
        currentInterval = target
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: target, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer?.tolerance = min(1.0, target * 0.15)
    }

    func refresh() {
        guard started else { return }
        guard let expectedGeneration = core.beginRefresh() else { return }
        Task { [weak self, worker] in
            let result = await worker.sample(generation: expectedGeneration)
            guard let self, self.started else { return }
            let completion = self.core.completeSample(
                result,
                forGeneration: expectedGeneration,
                profile: self.preferences.samplingProfile,
                alertsEnabled: self.preferences.alertsEnabled,
                unit: self.preferences.temperatureUnit
            )
            if completion.accepted {
                self.notifications.deliver(completion.alerts)
                self.runGuard(on: result)
                if completion.shouldPublishUI {
                    await self.syncThrottledPIDs()
                    guard self.started, !self.core.sleeping, self.core.generation == expectedGeneration else { return }
                    self.observation = result
                    self.history = self.core.latestHistory
                }
                self.onUpdate?(result.snapshot)
                self.rescheduleTimerIfNeeded()
            }
            if completion.shouldResample, self.started {
                self.refresh()
            }
        }
    }

    @objc private func willSleep() {
        core.handleWillSleep()
        timer?.invalidate()
        timer = nil
        currentInterval = 0
        onSleep?()
    }

    @objc private func woke() {
        core.handleDidWake()
        agentGuard.handleWake()
        observation = nil
        history.removeAll()
        onUpdate?(nil)
        rescheduleTimerIfNeeded()
        refresh()
    }

    @discardableResult
    func copyReadings(format: ExportFormat = .compact) -> Bool {
        guard let current = core.latestObservation ?? observation else { return false }
        copyResetTimer.cancel()
        do {
            let data: Data
            switch format {
            case .compact:
                data = try CompactReport(observation: current, redacted: false).jsonData(pretty: false)
            case .redacted:
                data = try CompactReport(observation: current, redacted: true).jsonData(pretty: false)
            case .full:
                let hist = core.latestHistory.isEmpty ? history : core.latestHistory
                data = try SharedReadings(snapshot: current.snapshot, history: hist).jsonData(pretty: true)
            }
            NSPasteboard.general.clearContents()
            copyState = NSPasteboard.general.setString(String(decoding: data, as: UTF8.self), forType: .string)
                ? .copied : .failed
        } catch { copyState = .failed }
        let succeeded = copyState == .copied
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: succeeded ? "Copied readings to clipboard." : "Could not copy readings.",
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
        var holds: Set<TimerHold> = []
        if !panelVisible { holds.insert(.panelHidden) }
        if copyHovered { holds.insert(.hover) }
        copyResetTimer.start(durationSeconds: 1.8, initialHolds: holds) { [weak self] in
            self?.copyState = .idle
        }
        return succeeded
    }
}

@MainActor
final class PanelShortcutsBridge: ObservableObject {
    @Published var copyShortcutPressed = false
    @Published var refreshPulseToken = 0
    var dismissTransientInteraction: (() -> Bool)?
    var shouldSuppressAutoDismiss: (() -> Bool)?
    var onToggleSettingsShortcut: (() -> Void)?
    private var copyPulseTask: Task<Void, Never>?

    func pulseCopyShortcut() {
        copyPulseTask?.cancel()
        copyShortcutPressed = true
        copyPulseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            if !Task.isCancelled { self?.copyShortcutPressed = false }
        }
    }

    func reset() {
        copyPulseTask?.cancel()
        copyPulseTask = nil
        if copyShortcutPressed {
            copyShortcutPressed = false
        }
    }

    func triggerRefreshFeedback() {
        refreshPulseToken &+= 1
    }
}

private struct PanelRootView: View {
    let monitor: Monitor
    let viewState: DashboardState
    let preferences: Preferences
    let presentation: PanelPresentation
    let popovers: PopoverCoordinator
    let shortcutsBridge: PanelShortcutsBridge

    var body: some View {
        Dashboard(
            monitor: monitor,
            viewState: viewState,
            preferences: preferences,
            presentation: presentation,
            popovers: popovers,
            shortcutsBridge: shortcutsBridge
        )
    }
}

@MainActor
private final class StatusPanel: NSPanel {
    var onDismiss: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }
}

@MainActor
private final class PanelHostingController<Content: View>: NSHostingController<Content> {
    var onSizeChange: ((NSSize) -> Void)?

    override func viewDidLayout() {
        super.viewDidLayout()
        onSizeChange?(view.fittingSize)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var panel: StatusPanel!
    private var hosting: PanelHostingController<PanelRootView>!
    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?
    private let preferences = Preferences.shared
    private let presentation = PanelPresentation()
    private let dashboardState = DashboardState()
    private let popovers = PopoverCoordinator()
    private let shortcutsBridge = PanelShortcutsBridge()
    private lazy var monitor = Monitor(preferences: preferences)
    private var lastRenderedSnapshot: Snapshot?
    private var lastStatusSymbolName: String?
    private var lastStatusTintKind: Int = -1
    private var lastStatusTitle: String?
    private var lastStatusToolTip: String?
    private var lastStatusAccessibilityValue: String?
    private var panelVisibleTarget = false
    private var isTerminating = false
    private var transitionGeneration = 0
    private var cancellables: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            button.setAccessibilityLabel("HeatWatch")
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        renderStatusBar(nil)

        presentation.isOpen = false
        hosting = PanelHostingController(rootView: PanelRootView(
            monitor: monitor,
            viewState: dashboardState,
            preferences: preferences,
            presentation: presentation,
            popovers: popovers,
            shortcutsBridge: shortcutsBridge
        ))
        hosting.sizingOptions = .preferredContentSize
        panel = StatusPanel(
            contentRect: NSRect(x: 0, y: 0, width: Dashboard.panelWidth, height: 480),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.acceptsMouseMovedEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentViewController = hosting
        panel.onDismiss = { [weak self] in self?.dismissTopLayer() }

        hosting.onSizeChange = { [weak self] size in
            guard let self, let panel = self.panel, self.panelVisibleTarget, panel.isVisible,
                  size.width > 0, size.height > 0 else { return }
            let current = panel.frame
            guard abs(current.width - size.width) > 0.5 || abs(current.height - size.height) > 0.5 else { return }
            let clamped = self.clampedPanelFrame(
                rawOrigin: NSPoint(x: current.minX, y: round(current.maxY - size.height)),
                size: size,
                referencePoint: NSPoint(x: current.midX, y: current.midY),
                fallbackScreen: panel.screen
            )
            panel.setFrame(clamped, display: true)
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidResignActive),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(hidePopoverArrow),
            name: NSPopover.willShowNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        preferences.$temperatureUnit
            .combineLatest(preferences.$menuBarStyle)
            .dropFirst()
            .sink { [weak self] _, _ in
                guard let self else { return }
                self.renderStatusBar(self.lastRenderedSnapshot)
            }
            .store(in: &cancellables)

        monitor.onUpdate = { [weak self] snapshot in
            guard let self else { return }
            self.lastRenderedSnapshot = snapshot
            self.renderStatusBar(snapshot)
        }
        monitor.onSleep = { [weak self] in
            self?.hidePanel(immediate: true)
        }
        monitor.start()
        if CommandLine.arguments.contains("--show") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.togglePanel() }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        hidePanel(immediate: true)
        Task { @MainActor [monitor] in
            await monitor.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        cancellables.removeAll()
        hidePanel(immediate: true)
        removeGlobalClickMonitor()
        removeLocalKeyMonitor()
        monitor.stop()
    }

    private func renderStatusBar(_ snapshot: Snapshot?) {
        guard let button = statusItem.button else { return }
        let unit = preferences.temperatureUnit
        guard let snapshot else {
            updateStatusSymbol(nil)
            let title = preferences.menuBarStyle == .iconOnly ? "" : " —\(unit.label)"
            let tip = "HeatWatch · reading sensors"
            let accessibilityValue = "Reading sensors"
            if lastStatusTitle != title {
                lastStatusTitle = title
                button.title = title
            }
            if lastStatusToolTip != tip {
                lastStatusToolTip = tip
                button.toolTip = tip
            }
            if lastStatusAccessibilityValue != accessibilityValue {
                lastStatusAccessibilityValue = accessibilityValue
                button.setAccessibilityValue(accessibilityValue)
            }
            return
        }
        let status = ThermalAssessment.status(for: snapshot)
        updateStatusSymbol(status)
        let validCPU = ThermalAssessment.validTemperature(snapshot.cpuTemperature)
        let tempFull = validCPU.map { unit.format($0, decimals: 0, includeUnit: true) } ?? "—\(unit.label)"
        let tempCompact = validCPU.map { unit.format($0, decimals: 0, includeUnit: false) } ?? "—°"
        let title: String
        switch preferences.menuBarStyle {
        case .full:
            title = " \(tempFull) · \(status.rawValue)"
        case .compact:
            title = " \(tempCompact)"
        case .iconOnly:
            title = ""
        }
        if lastStatusTitle != title {
            lastStatusTitle = title
            button.title = title
        }
        var tip = "CPU average \(tempFull) · \(status.rawValue) · \(snapshot.chip)"
        var accessibilityValue = "CPU average \(tempFull), \(status.rawValue)"
        if let watts = snapshot.systemPowerWatts, watts.isFinite {
            tip += String(format: " · %.1f W", watts)
            accessibilityValue += String(format: ", %.1f watts", watts)
        }
        tip += "\n\(status.guidance)"
        if lastStatusToolTip != tip {
            lastStatusToolTip = tip
            button.toolTip = tip
        }
        if lastStatusAccessibilityValue != accessibilityValue {
            lastStatusAccessibilityValue = accessibilityValue
            button.setAccessibilityValue(accessibilityValue)
        }
    }

    private func updateStatusSymbol(_ status: HeatStatus?) {
        guard let button = statusItem.button else { return }
        let symbolName = status?.symbol ?? "thermometer.medium"
        if lastStatusSymbolName != symbolName {
            lastStatusSymbolName = symbolName
            button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "HeatWatch")
        }
        let tintKind: Int
        switch status {
        case .warning: tintKind = 1
        case .critical: tintKind = 2
        default: tintKind = 0
        }
        if lastStatusTintKind != tintKind {
            lastStatusTintKind = tintKind
            switch tintKind {
            case 1: button.contentTintColor = .systemOrange
            case 2: button.contentTintColor = .systemRed
            default: button.contentTintColor = nil
            }
        }
    }

    private func installGlobalClickMonitor() {
        guard globalClickMonitor == nil else { return }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let clickPoint = NSEvent.mouseLocation
            Task { @MainActor in self?.handleOutsideClick(at: clickPoint) }
        }
    }

    private func removeGlobalClickMonitor() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
    }

    private func installLocalKeyMonitor() {
        guard localKeyMonitor == nil else { return }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let consumed = MainActor.assumeIsolated {
                self.handleLocalKeyDown(event)
            }
            return consumed ? nil : event
        }
    }

    private func removeLocalKeyMonitor() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }

    private func handleLocalKeyDown(_ event: NSEvent) -> Bool {
        guard panelVisibleTarget,
              NSApp.modalWindow == nil,
              RunLoop.current.currentMode != .eventTracking else {
            return false
        }
        guard !event.isARepeat else { return false }

        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])

        if event.keyCode == 53 && flags.isEmpty {
            dismissTopLayer()
            return true
        }

        let chars = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command {
            switch chars {
            case "1":
                dismissOpenPopovers()
                dashboardState.selectModeFromKeyboard(.apps)
                return true
            case "2":
                dismissOpenPopovers()
                dashboardState.selectModeFromKeyboard(.trees)
                return true
            case "3":
                dismissOpenPopovers()
                dashboardState.selectModeFromKeyboard(.processes)
                return true
            case "4":
                dismissOpenPopovers()
                dashboardState.selectModeFromKeyboard(.agents)
                return true
            case ",":
                if let handler = shortcutsBridge.onToggleSettingsShortcut {
                    handler()
                } else {
                    popovers.toggle(.settings, fromKeyboard: true)
                }
                return true
            case "c":
                if let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
                   textView.selectedRange().length > 0 {
                    return false
                }
                if monitor.copyReadings(format: .compact) {
                    shortcutsBridge.pulseCopyShortcut()
                }
                return true
            case "r":
                monitor.refresh()
                shortcutsBridge.triggerRefreshFeedback()
                return true
            case "w":
                dismissTopLayer()
                return true
            case "q":
                NSApplication.shared.terminate(nil)
                return true
            default:
                return false
            }
        }

        if flags == [.command, .shift], chars == "c" {
            if monitor.copyReadings(format: .redacted) {
                shortcutsBridge.pulseCopyShortcut()
            }
            return true
        }

        return false
    }

    /// SwiftUI and AppKit have no public option to hide the arrow.
    /// If macOS removes this private property, the arrow returns and the popover still works.
    @objc private func hidePopoverArrow(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover,
              popover.responds(to: NSSelectorFromString("setShouldHideAnchor:")) else { return }
        popover.setValue(true, forKey: "shouldHideAnchor")
    }

    private func dismissOpenPopovers() {
        popovers.dismissAll()
        for child in panel.childWindows ?? [] where child.isVisible {
            child.performClose(nil)
        }
    }

    private func dismissTopLayer() {
        if popovers.isAnyOpen {
            popovers.dismissAll()
            panel.makeKey()
            return
        }
        if let topPopover = panel.childWindows?.last(where: { $0.isVisible }) {
            topPopover.performClose(nil)
            panel.makeKey()
            return
        }
        if shortcutsBridge.dismissTransientInteraction?() == true {
            return
        }
        hidePanel()
    }

    @objc private func appDidResignActive() {
        dismissIfOutside()
    }

    @objc private func screenParametersChanged() {
        guard panelVisibleTarget, panel.isVisible else { return }
        guard let button = statusItem.button, let buttonWindow = button.window else {
            hidePanel(immediate: true)
            return
        }
        let size = panel.frame.size
        let buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let rawOrigin = NSPoint(
            x: round(buttonRect.midX - size.width / 2),
            y: round(buttonRect.minY - size.height - 6)
        )
        let targetFrame = clampedPanelFrame(
            rawOrigin: rawOrigin,
            size: size,
            referencePoint: NSPoint(x: buttonRect.midX, y: buttonRect.midY),
            fallbackScreen: buttonWindow.screen
        )
        presentation.anchorX = min(0.92, max(0.08, (buttonRect.midX - targetFrame.minX) / max(1, targetFrame.width)))
        panel.setFrame(targetFrame, display: true)
    }

    private func clampedPanelFrame(
        rawOrigin: NSPoint,
        size: NSSize,
        referencePoint: NSPoint,
        fallbackScreen: NSScreen?
    ) -> NSRect {
        let screen = NSScreen.screens.first(where: { $0.frame.contains(referencePoint) })
            ?? fallbackScreen
            ?? NSScreen.main
        guard let visible = screen?.visibleFrame, visible != .zero else {
            return NSRect(origin: rawOrigin, size: size)
        }
        let minX = visible.minX + 8
        let maxX = max(minX, visible.maxX - size.width - 8)
        let x = max(minX, min(rawOrigin.x, maxX))
        let minY = visible.minY + 8
        let maxY = max(minY, visible.maxY - size.height - 6)
        let y = max(minY, min(rawOrigin.y, maxY))
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func handleOutsideClick(at clickPoint: NSPoint) {
        guard panelVisibleTarget, NSApp.modalWindow == nil else { return }
        if let button = statusItem.button, let buttonWindow = button.window {
            let buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
            if buttonRect.contains(clickPoint) { return }
        }
        if NSApp.windows.contains(where: { $0.isVisible && $0.frame.contains(clickPoint) }) {
            return
        }
        hidePanel()
    }

    private func dismissIfOutside() {
        guard panelVisibleTarget, NSApp.modalWindow == nil else { return }
        if shortcutsBridge.shouldSuppressAutoDismiss?() == true { return }
        hidePanel()
    }

    private func hidePanel(immediate: Bool = false) {
        guard panelVisibleTarget || (immediate && panel != nil && (panel.isVisible || monitor.panelVisible)) else {
            return
        }
        panelVisibleTarget = false
        transitionGeneration += 1
        let expectedGen = transitionGeneration
        removeGlobalClickMonitor()
        removeLocalKeyMonitor()
        shortcutsBridge.reset()
        statusItem.button?.highlight(false)
        panel.ignoresMouseEvents = true
        dismissOpenPopovers()

        presentation.isOpen = false
        if immediate {
            panel.orderOut(nil)
            monitor.setPanelVisible(false)
            return
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let delay = reduceMotion ? 0.14 : 0.15
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.transitionGeneration == expectedGen, !self.panelVisibleTarget else { return }
            self.panel.orderOut(nil)
            self.monitor.setPanelVisible(false)
        }
    }

    private func showPanel() {
        guard let button = statusItem.button, let buttonWindow = button.window else { return }
        transitionGeneration += 1
        let expectedGen = transitionGeneration
        panelVisibleTarget = true
        let wasAlreadyVisible = panel.isVisible

        monitor.setPanelVisible(true)
        hosting.view.layoutSubtreeIfNeeded()
        let fitted = hosting.view.fittingSize
        let width = max(Dashboard.panelWidth, fitted.width)
        let height = max(240, fitted.height)

        let buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let targetFrame = clampedPanelFrame(
            rawOrigin: NSPoint(x: round(buttonRect.midX - width / 2), y: round(buttonRect.minY - height - 6)),
            size: NSSize(width: width, height: height),
            referencePoint: NSPoint(x: buttonRect.midX, y: buttonRect.midY),
            fallbackScreen: buttonWindow.screen
        )

        let anchorX = min(0.92, max(0.08, (buttonRect.midX - targetFrame.minX) / width))
        presentation.anchorX = anchorX

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !wasAlreadyVisible {
            presentation.isOpen = false
        }
        panel.ignoresMouseEvents = false
        panel.setFrame(targetFrame, display: true)

        installGlobalClickMonitor()
        installLocalKeyMonitor()
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(nil)

        DispatchQueue.main.async { [weak self] in
            guard let self, self.transitionGeneration == expectedGen, self.panelVisibleTarget else { return }
            self.presentation.isOpen = true
            self.statusItem.button?.highlight(true)
            self.panel.invalidateShadow()
            self.panel.makeFirstResponder(nil)
            if !reduceMotion {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                    guard let self, self.transitionGeneration == expectedGen, self.panelVisibleTarget else { return }
                    self.panel.invalidateShadow()
                }
            }
        }
    }

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseDown
            || (event?.type == .leftMouseDown && event?.modifierFlags.contains(.control) == true)
        if isRightClick {
            showStatusBarContextMenu()
            return
        }
        togglePanel()
    }

    private func showStatusBarContextMenu() {
        if panelVisibleTarget {
            hidePanel()
        }
        let menu = NSMenu()
        let copyItem = NSMenuItem(title: "Copy compact JSON", action: #selector(menuCopyCompact), keyEquivalent: "")
        copyItem.target = self
        copyItem.isEnabled = monitor.hasReadings
        menu.addItem(copyItem)

        let refreshItem = NSMenuItem(title: "Refresh now", action: #selector(menuRefreshNow), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        let prefsItem = NSMenuItem(title: "Settings…", action: #selector(menuOpenPreferences), keyEquivalent: "")
        prefsItem.target = self
        menu.addItem(prefsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit HeatWatch", action: #selector(menuQuitApp), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuCopyCompact() {
        monitor.copyReadings(format: .compact)
    }

    @objc private func menuRefreshNow() {
        monitor.refresh()
    }

    @objc private func menuOpenPreferences() {
        if !panelVisibleTarget {
            showPanel()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.panelVisibleTarget else { return }
            if !self.popovers.isPresented(.settings) {
                if let handler = self.shortcutsBridge.onToggleSettingsShortcut {
                    handler()
                } else {
                    self.popovers.open(.settings, fromKeyboard: false)
                }
            }
        }
    }

    @objc private func menuQuitApp() {
        NSApplication.shared.terminate(nil)
    }

    @objc private func togglePanel() {
        if panelVisibleTarget {
            hidePanel()
        } else {
            showPanel()
        }
    }
}

#if !HEATWATCH_UI_CHECKS
@main
struct HeatWatch {
    @MainActor static func main() {
        if let exitCode = HeatWatchCLI.runIfRequested(arguments: CommandLine.arguments) {
            exit(exitCode)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
#endif
