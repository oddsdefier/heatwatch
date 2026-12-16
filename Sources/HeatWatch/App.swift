import AppKit
import Combine
import QuartzCore
import SwiftUI
import Charts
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

    let preferences: Preferences
    private let worker: SamplingWorker
    private let notifications: NotificationAdapter
    private var core = MonitorCore()
    private var timer: Timer?
    private var currentInterval: TimeInterval = 0
    private let copyResetTimer = HoldTimer()
    private var thermalObserver: NSObjectProtocol?
    private var cancellables: Set<AnyCancellable> = []
    private var started = false
    var onUpdate: ((Snapshot?) -> Void)?
    var onSleep: (() -> Void)?

    init(
        preferences: Preferences = .shared,
        worker: SamplingWorker = SamplingWorker(),
        notifications: NotificationAdapter = NotificationAdapter()
    ) {
        self.preferences = preferences
        self.worker = worker
        self.notifications = notifications
    }

    func start() {
        guard !started else { return }
        started = true
        preferences.onAlertsEnabled = { [weak notifications] in
            notifications?.requestPermissionIfNeeded()
        }
        preferences.$samplingProfile
            .dropFirst()
            .sink { [weak self] _ in self?.rescheduleTimerIfNeeded() }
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
        timer?.invalidate()
        timer = nil
        currentInterval = 0
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
            self.thermalObserver = nil
        }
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
            copyResetTimer.hold(.panelHidden)
            rescheduleTimerIfNeeded()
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
        guard let expectedGeneration = core.beginRefresh() else { return }
        Task { [weak self, worker] in
            let result = await worker.sample(generation: expectedGeneration)
            guard let self else { return }
            let completion = self.core.completeSample(
                result,
                forGeneration: expectedGeneration,
                profile: self.preferences.samplingProfile,
                alertsEnabled: self.preferences.alertsEnabled,
                unit: self.preferences.temperatureUnit
            )
            if completion.accepted {
                self.notifications.deliver(completion.alerts)
                if completion.shouldPublishUI {
                    self.observation = result
                    self.history = self.core.latestHistory
                }
                self.onUpdate?(result.snapshot)
                self.rescheduleTimerIfNeeded()
            }
            if completion.shouldResample {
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
        observation = nil
        history.removeAll()
        onUpdate?(nil)
        rescheduleTimerIfNeeded()
        refresh()
    }

    func copyReadings(format: ExportFormat = .compact) {
        guard let current = core.latestObservation ?? observation else { return }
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
        let holds: Set<TimerHold> = panelVisible ? [] : [.panelHidden]
        copyResetTimer.start(durationSeconds: 1.8, initialHolds: holds) { [weak self] in
            self?.copyState = .idle
        }
    }
}

@MainActor
private final class StatusPanel: NSPanel {
    var onDismiss: (() -> Void)?
    var onCommandShortcut: ((String) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        if let topPopover = childWindows?.last(where: { $0.isVisible }) {
            topPopover.performClose(nil)
            return
        }
        onDismiss?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !event.isARepeat,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              let chars = event.charactersIgnoringModifiers?.lowercased(),
              let handled = onCommandShortcut?(chars), handled else {
            return super.performKeyEquivalent(with: event)
        }
        return true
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
    private var hosting: PanelHostingController<Dashboard>!
    private var globalClickMonitor: Any?
    private let preferences = Preferences.shared
    private let presentation = PanelPresentation()
    private let dashboardState = DashboardState()
    private lazy var monitor = Monitor(preferences: preferences)
    private var lastRenderedSnapshot: Snapshot?
    private var panelVisibleTarget = false
    private var transitionGeneration = 0
    private var cancellables: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "thermometer.medium", accessibilityDescription: "HeatWatch")
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            button.title = " —°"
            button.target = self
            button.action = #selector(togglePanel)
        }

        presentation.isOpen = false
        hosting = PanelHostingController(rootView: Dashboard(
            monitor: monitor,
            viewState: dashboardState,
            preferences: preferences,
            presentation: presentation
        ))
        hosting.sizingOptions = .preferredContentSize
        panel = StatusPanel(
            contentRect: NSRect(x: 0, y: 0, width: Dashboard.panelWidth, height: 480),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentViewController = hosting
        panel.onDismiss = { [weak self] in self?.hidePanel() }
        panel.onCommandShortcut = { [weak self] key in
            guard let self else { return false }
            switch key {
            case "1":
                self.dashboardState.selectModeFromKeyboard(.apps)
                return true
            case "2":
                self.dashboardState.selectModeFromKeyboard(.trees)
                return true
            case "3":
                self.dashboardState.selectModeFromKeyboard(.processes)
                return true
            case ",":
                self.dashboardState.toggleSettingsFromKeyboard()
                return true
            case "c":
                self.monitor.copyReadings(format: .compact)
                return true
            case "r":
                self.monitor.refresh()
                return true
            default:
                return false
            }
        }

        hosting.onSizeChange = { [weak self] size in
            guard let self, let panel = self.panel, self.panelVisibleTarget, panel.isVisible,
                  size.width > 0, size.height > 0 else { return }
            let current = panel.frame
            guard abs(current.width - size.width) > 0.5 || abs(current.height - size.height) > 0.5 else { return }
            let topY = current.maxY
            panel.setFrame(NSRect(x: current.minX,
                                  y: round(topY - size.height),
                                  width: size.width,
                                  height: size.height),
                           display: true)
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidResignActive),
            name: NSApplication.didResignActiveNotification,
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
            self?.hidePanel()
        }
        monitor.start()
        if CommandLine.arguments.contains("--show") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.togglePanel() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeGlobalClickMonitor()
        monitor.stop()
    }

    private func renderStatusBar(_ snapshot: Snapshot?) {
        guard let button = statusItem.button else { return }
        let unit = preferences.temperatureUnit
        guard let snapshot else {
            updateStatusSymbol(nil)
            button.title = preferences.menuBarStyle == .iconOnly ? "" : " —\(unit.label)"
            button.toolTip = "HeatWatch · reading sensors"
            return
        }
        let status = ThermalAssessment.status(for: snapshot)
        updateStatusSymbol(status)
        let tempFull = snapshot.cpuTemperature.map { unit.format($0, decimals: 0, includeUnit: true) } ?? "—\(unit.label)"
        let tempCompact = snapshot.cpuTemperature.map { unit.format($0, decimals: 0, includeUnit: false) } ?? "—°"
        switch preferences.menuBarStyle {
        case .full:
            button.title = " \(tempFull) · \(status.rawValue)"
        case .compact:
            button.title = " \(tempCompact)"
        case .iconOnly:
            button.title = ""
        }
        var tip = "CPU average \(tempFull) · \(status.rawValue) · \(snapshot.chip)"
        if let watts = snapshot.systemPowerWatts {
            tip += String(format: " · %.1f W", watts)
        }
        tip += "\n\(status.guidance)"
        button.toolTip = tip
    }

    private func updateStatusSymbol(_ status: HeatStatus?) {
        guard let button = statusItem.button else { return }
        button.image = NSImage(systemSymbolName: status?.symbol ?? "thermometer.medium",
                               accessibilityDescription: "HeatWatch")
        switch status {
        case .warning: button.contentTintColor = .systemOrange
        case .critical: button.contentTintColor = .systemRed
        default: button.contentTintColor = nil
        }
    }

    private func installGlobalClickMonitor() {
        guard globalClickMonitor == nil else { return }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.handleOutsideClick() }
        }
    }

    private func removeGlobalClickMonitor() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
    }

    @objc private func appDidResignActive() {
        dismissIfOutside()
    }

    private func handleOutsideClick() {
        guard panelVisibleTarget, NSApp.modalWindow == nil else { return }
        let clickPoint = NSEvent.mouseLocation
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
        hidePanel()
    }

    private func hidePanel() {
        guard panelVisibleTarget else { return }
        panelVisibleTarget = false
        transitionGeneration += 1
        let expectedGen = transitionGeneration
        removeGlobalClickMonitor()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        presentation.isOpen = false

        if !reduceMotion {
            let retractFrame = NSRect(
                x: panel.frame.minX,
                y: panel.frame.minY + 4,
                width: panel.frame.width,
                height: panel.frame.height
            )
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1)
                panel.animator().setFrame(retractFrame, display: false)
            }
        }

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
        let screen = (buttonWindow.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        var x = round(buttonRect.midX - width / 2)
        if screen != .zero {
            x = max(screen.minX + 8, min(x, screen.maxX - width - 8))
        }
        let targetY = round(buttonRect.minY - height - 6)
        let targetFrame = NSRect(x: x, y: targetY, width: width, height: height)

        let anchorX = min(0.92, max(0.08, (buttonRect.midX - x) / width))
        presentation.anchorX = anchorX

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !wasAlreadyVisible {
            presentation.isOpen = false
            let startFrame = reduceMotion
                ? targetFrame
                : NSRect(x: x, y: targetY + 5, width: width, height: height)
            panel.setFrame(startFrame, display: true)
        }

        installGlobalClickMonitor()
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(nil)

        DispatchQueue.main.async { [weak self] in
            guard let self, self.transitionGeneration == expectedGen, self.panelVisibleTarget else { return }
            self.presentation.isOpen = true
            if !reduceMotion {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.21
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.165, 0.84, 0.44, 1)
                    self.panel.animator().setFrame(targetFrame, display: true)
                } completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.transitionGeneration == expectedGen, self.panelVisibleTarget else { return }
                        self.panel.invalidateShadow()
                    }
                }
            } else {
                self.panel.setFrame(targetFrame, display: true)
                self.panel.invalidateShadow()
            }
            self.panel.makeFirstResponder(nil)
        }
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
