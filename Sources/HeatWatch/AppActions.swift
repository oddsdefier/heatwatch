import AppKit
import Foundation
import HeatWatchCore

struct NoticeAction: Equatable, Sendable {
    let id: UUID
    let title: String
    let destructive: Bool

    init(id: UUID = UUID(), title: String, destructive: Bool = false) {
        self.id = id
        self.title = title
        self.destructive = destructive
    }
}

struct ActionNotice: Equatable, Sendable {
    let id: UUID
    let text: String
    let tone: BannerTone
    let action: NoticeAction?
    let dismissible: Bool

    init(
        id: UUID = UUID(),
        text: String,
        tone: BannerTone,
        action: NoticeAction? = nil,
        dismissible: Bool = true
    ) {
        self.id = id
        self.text = text
        self.tone = tone
        self.action = action
        self.dismissible = dismissible
    }
}

enum ArmedRowActionKind: Equatable, Sendable {
    case confirmQuitApp(name: String, instanceCount: Int, onlyPID: pid_t?)
    case confirmStopProcess(name: String, pid: Int32)
    case holdForceQuitApp(name: String, instanceCount: Int, onlyPID: pid_t?)
    case holdForceStopProcess(name: String, pid: Int32)

    var isHoldForce: Bool {
        switch self {
        case .holdForceQuitApp, .holdForceStopProcess:
            return true
        case .confirmQuitApp, .confirmStopProcess:
            return false
        }
    }

    var buttonTitle: String {
        switch self {
        case .confirmQuitApp(_, let count, _):
            return count > 1 ? "Quit \(count)" : "Quit"
        case .confirmStopProcess:
            return "Stop"
        case .holdForceQuitApp:
            return "Hold to quit"
        case .holdForceStopProcess:
            return "Hold to stop"
        }
    }
}

struct ArmedRowAction: Equatable, Sendable {
    let id: String
    let kind: ArmedRowActionKind
    let summary: String
    let helperCount: Int
}

/// Thin AppKit UI adapter (`NSRunningApplication`, `NSPasteboard`, `NSWorkspace`)
/// delegating process-tree discovery, signaling, and multi-wave teardown to ProcessController.
/// Drives inline zero-popup confirmation, hold-to-force-quit, and row-level progress feedback.
@MainActor
final class AppActions: ObservableObject {
    @Published private(set) var notice: ActionNotice?
    @Published private(set) var activeRowAction: ActiveRowAction?
    @Published private(set) var armedRowAction: ArmedRowAction?
    @Published private(set) var isActivatingTargetForSavePrompt = false

    var hasArmedInlineAction: Bool { armedRowAction != nil }
    var hasActiveRowAction: Bool { activeRowAction != nil }

    private let controller: ProcessController
    private let noticeTimer = HoldTimer()
    private var currentHolds: Set<TimerHold> = []
    private var noticeHovered = false
    private var noticePressed = false
    private var noticeActionHandler: (() -> Void)?

    private let progress = RowActionProgress()
    private var savePromptFlagTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?

    private var armedExecution: (() -> Void)?
    private var launchingGracefulAction = false

    private var cachedSnapshotDate: Date?
    private var cachedRunningApps: [RunningApp] = []
    private var cachedInstances: [String: [NSRunningApplication]] = [:]
    private var canonicalPathCache: [String: String] = [:]

    init(controller: ProcessController = ProcessController()) {
        self.controller = controller
        progress.onChange = { [weak self] in self?.activeRowAction = $0 }
    }

    func setNoticeHovered(_ hovered: Bool) {
        noticeHovered = hovered
        syncNoticeInteractionHold()
    }

    func setNoticePressed(_ pressed: Bool) {
        noticePressed = pressed
        syncNoticeInteractionHold()
    }

    func setPanelVisible(_ visible: Bool) {
        if visible {
            currentHolds.remove(.panelHidden)
            noticeTimer.release(.panelHidden)
        } else {
            currentHolds.insert(.panelHidden)
            noticeTimer.hold(.panelHidden)
            noticeHovered = false
            noticePressed = false
            syncNoticeInteractionHold()
            disarmInlineAction()
        }
    }

    func triggerNoticeAction() {
        let handler = noticeActionHandler
        dismissNotice()
        handler?()
    }

    func dismissNotice() {
        noticeTimer.cancel()
        noticeActionHandler = nil
        noticeHovered = false
        noticePressed = false
        syncNoticeInteractionHold()
        notice = nil
    }

    func disarmInlineAction() {
        previewTask?.cancel()
        previewTask = nil
        armedExecution = nil
        if armedRowAction != nil {
            armedRowAction = nil
        }
    }

    func confirmArmedAction() {
        guard let run = armedExecution else { return }
        disarmInlineAction()
        run()
    }

    func forceEscalateActiveAction() {
        disarmInlineAction()
        progress.escalate()
    }

    func invalidateCache() {
        cachedSnapshotDate = nil
        cachedRunningApps = []
        cachedInstances = [:]
        canonicalPathCache = [:]
    }

    private func cachedCanonicalPath(for url: URL) -> String {
        let key = url.standardizedFileURL.path
        if let hit = canonicalPathCache[key] { return hit }
        let resolved = LiveProcessAdapter.canonicalPath(url)
        if canonicalPathCache.count >= 256 {
            canonicalPathCache.removeAll(keepingCapacity: true)
        }
        canonicalPathCache[key] = resolved
        return resolved
    }

    /// Returns outer `.app` instances when running; falls back to nested LoginItem/Helper `.app`s
    /// only when no outer app instance is alive, so nested helpers never fragment a single app into
    /// multi-instance menu items or skip helper teardown.
    func instances(for control: ContributorControl, snapshotDate: Date? = nil) -> [NSRunningApplication] {
        guard let rawPath = control.primaryApplicationPath else { return [] }
        let apps = eligibleRunningApps(for: snapshotDate)
        if snapshotDate != nil, let cached = cachedInstances[rawPath] { return cached }
        var resolvedTarget: String?
        var exactOuter: [NSRunningApplication] = []
        var nested: [NSRunningApplication] = []
        let rawPrefix = rawPath + "/"
        for app in apps {
            if app.path == rawPath {
                exactOuter.append(app.instance)
                continue
            }
            if app.path.hasPrefix(rawPrefix) {
                nested.append(app.instance)
                continue
            }
            let target = resolvedTarget ?? {
                let value = cachedCanonicalPath(for: URL(fileURLWithPath: rawPath))
                resolvedTarget = value
                return value
            }()
            let candidate = cachedCanonicalPath(for: app.bundleURL)
            if candidate == target {
                exactOuter.append(app.instance)
            } else if candidate.hasPrefix(target + "/") {
                nested.append(app.instance)
            }
        }
        let chosen = (!exactOuter.isEmpty ? exactOuter : nested)
            .sorted { $0.processIdentifier < $1.processIdentifier }
        if snapshotDate != nil { cachedInstances[rawPath] = chosen }
        return chosen
    }

    private func resolveBundleIdentifier(bundlePath: String, instances: [NSRunningApplication]) -> String? {
        if let exact = instances.first(where: {
            guard let url = $0.bundleURL else { return false }
            return cachedCanonicalPath(for: url) == bundlePath
        }), let id = exact.bundleIdentifier, !id.isEmpty {
            return id
        }
        if let id = Bundle(url: URL(fileURLWithPath: bundlePath))?.bundleIdentifier, !id.isEmpty {
            return id
        }
        return instances.first?.bundleIdentifier
    }

    func hasRegularWindowInstance(_ instances: [NSRunningApplication]) -> Bool {
        instances.contains { $0.activationPolicy == .regular }
    }

    func show(_ control: ContributorControl) {
        invalidateCache()
        guard let app = instances(for: control).first(where: { $0.activationPolicy == .regular }) else {
            showMessage("App already closed.")
            return
        }
        app.unhide()
        app.activate(options: [])
    }

    func hide(_ control: ContributorControl) {
        invalidateCache()
        let regularApps = instances(for: control).filter { $0.activationPolicy == .regular }
        guard !regularApps.isEmpty else {
            showMessage("App already closed.")
            return
        }
        for app in regularApps { app.hide() }
    }

    func copyPID(_ pid: Int32) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(String(pid), forType: .string) {
            showMessage("Copied PID \(pid).", tone: .success)
        } else {
            showMessage("Could not copy PID. Try again.", tone: .warning)
        }
    }

    func revealBinary(at path: String) {
        guard FileManager.default.fileExists(atPath: path) else {
            showMessage("Binary no longer exists on disk.", tone: .warning)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func copyGuardrailSnippet(_ snippet: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(snippet, forType: .string) {
            showMessage("Copied config.", tone: .success)
        } else {
            showMessage("Could not copy config. Try again.", tone: .warning)
        }
    }

    // MARK: Efficiency-core throttling (PRIO_DARWIN_BG, zero-root, reversible)

    func throttleTree(name: String, control: ContributorControl, onComplete: (() -> Void)? = nil) {
        Task { @MainActor [weak self, controller] in
            let outcome = await controller.throttleTree(ProcessScope(control))
            self?.show(.adjusted(.throttle, name: name, outcome: outcome), onComplete: onComplete) { [weak self] in
                self?.unthrottleTree(name: name, control: control, onComplete: onComplete)
            }
        }
    }

    func unthrottleTree(name: String, control: ContributorControl, onComplete: (() -> Void)? = nil) {
        Task { @MainActor [weak self, controller] in
            let outcome = await controller.unthrottleTree(ProcessScope(control))
            self?.show(.adjusted(.restoreSpeed, name: name, outcome: outcome), onComplete: onComplete)
        }
    }

    // MARK: Process-tree actions (Pause / Resume / Stop / Force Stop)

    func pauseProcess(pid: Int32, birth: UInt64, name: String, onComplete: (() -> Void)? = nil) {
        Task { @MainActor [weak self, controller] in
            let outcome = await controller.pauseTree(root: ProcessTarget(pid: pid, birth: birth))
            self?.show(.adjusted(.pause, name: name, outcome: outcome), onComplete: onComplete) { [weak self] in
                self?.resumeProcess(pid: pid, birth: birth, name: name, onComplete: onComplete)
            }
        }
    }

    func resumeProcess(pid: Int32, birth: UInt64, name: String, onComplete: (() -> Void)? = nil) {
        Task { @MainActor [weak self, controller] in
            let outcome = await controller.resumeTree(root: ProcessTarget(pid: pid, birth: birth))
            self?.show(.adjusted(.resume, name: name, outcome: outcome), onComplete: onComplete)
        }
    }

    /// Arms an inline confirmation or hold-to-kill strip for a CLI/process tree (zero NSAlert).
    func armStopProcess(
        rowID: String,
        pid: Int32,
        birth: UInt64,
        name: String,
        bundlePath rawBundlePath: String? = nil,
        force: Bool = false,
        onComplete: (() -> Void)? = nil
    ) {
        disarmInlineAction()
        let scope = ProcessScope(root: ProcessTarget(pid: pid, birth: birth), applicationPath: rawBundlePath)

        let kind: ArmedRowActionKind = force
            ? .holdForceStopProcess(name: name, pid: pid)
            : .confirmStopProcess(name: name, pid: pid)
        let baseSummary = force ? "Unsaved work lost" : "PID \(pid)"
        armedRowAction = ArmedRowAction(id: rowID, kind: kind, summary: baseSummary, helperCount: 0)
        armedExecution = { [weak self] in
            self?.executeStopProcess(
                rowID: rowID,
                pid: pid,
                birth: birth,
                name: name,
                bundlePath: rawBundlePath,
                force: force,
                onComplete: onComplete
            )
        }

        previewTask = Task { @MainActor [weak self, controller] in
            let children = await controller.previewDescendants(
                roots: [pid],
                bundlePath: scope.bundlePath,
                bundleIdentifier: scope.bundleIdentifier,
                includeBundleHelpers: scope.includesBundleHelpers
            )
            guard let self, !Task.isCancelled, self.armedRowAction?.id == rowID else { return }
            let count = children.count
            guard count > 0 else { return }
            let childNoun = count == 1 ? "child" : "children"
            let summary = force ? baseSummary : "+\(count) \(childNoun)"
            self.armedRowAction = ArmedRowAction(id: rowID, kind: kind, summary: summary, helperCount: count)
        }
    }

    /// Executes graceful Stop or Force Stop immediately (called after inline confirm or hold-to-kill).
    func executeStopProcess(
        rowID: String,
        pid: Int32,
        birth: UInt64,
        name: String,
        bundlePath rawBundlePath: String? = nil,
        force: Bool = false,
        onComplete: (() -> Void)? = nil
    ) {
        disarmInlineAction()
        let scope = ProcessScope(root: ProcessTarget(pid: pid, birth: birth), applicationPath: rawBundlePath)

        Task { @MainActor [weak self, controller] in
            guard let self else { return }
            let kind: RowActionKind = force ? .forceStop : .stop
            let offerForce: () -> Void = { [weak self] in
                self?.armStopProcess(
                    rowID: rowID,
                    pid: pid,
                    birth: birth,
                    name: name,
                    bundlePath: rawBundlePath,
                    force: true,
                    onComplete: onComplete
                )
            }
            if !force {
                if self.launchingGracefulAction {
                    self.show(.busy(kind), onOffer: offerForce)
                    return
                }
                self.launchingGracefulAction = true
            }
            defer {
                if !force { self.launchingGracefulAction = false }
            }
            if !force, await controller.isBusy {
                self.show(.busy(kind), onOffer: offerForce)
                return
            }

            let token = self.progress.begin(
                rowID: rowID,
                label: force ? "Force stopping…" : "Stopping…",
                forceEscalation: force ? nil : { [weak self] in
                    self?.executeStopProcess(
                        rowID: rowID,
                        pid: pid,
                        birth: birth,
                        name: name,
                        bundlePath: rawBundlePath,
                        force: true,
                        onComplete: onComplete
                    )
                }
            )

            let rootTarget = ProcessTarget(pid: pid, birth: birth)
            let outcome: TeardownOutcome
            if force {
                outcome = await controller.forceKillTree(
                    roots: [pid],
                    explicitTargets: [rootTarget],
                    bundlePath: scope.bundlePath,
                    bundleIdentifier: scope.bundleIdentifier,
                    includeBundleHelpers: scope.includesBundleHelpers
                )
            } else {
                outcome = await controller.stopProcessTree(
                    root: rootTarget,
                    bundlePath: scope.bundlePath,
                    bundleIdentifier: scope.bundleIdentifier,
                    includeBundleHelpers: scope.includesBundleHelpers
                )
            }
            await self.finish(
                token,
                report: .ended(kind, name: name, outcome: outcome),
                onComplete: onComplete,
                onOffer: offerForce
            )
        }
    }

    // MARK: App bundle actions (1-Click Quit / Inline Confirm / Hold-to-Force-Quit)

    /// 1-click graceful Quit for single regular GUI apps; arms inline confirm for multi-instance or windowless apps.
    func requestQuitApp(
        rowID: String,
        name: String,
        control: ContributorControl,
        onlyPID: pid_t? = nil,
        onComplete: (() -> Void)? = nil
    ) {
        invalidateCache()
        let allInstances = instances(for: control)
        let targets = allInstances.filter { onlyPID == nil || $0.processIdentifier == onlyPID }
        guard !targets.isEmpty, control.primaryApplicationPath != nil else {
            showMessage("App already closed.")
            return
        }

        let isSingleRegular = targets.count == 1 && targets[0].activationPolicy == .regular
        if isSingleRegular {
            executeQuitApp(
                rowID: rowID,
                name: name,
                control: control,
                onlyPID: onlyPID,
                preloadedInstances: allInstances,
                onComplete: onComplete
            )
        } else {
            armQuitApp(
                rowID: rowID,
                name: name,
                control: control,
                onlyPID: onlyPID,
                force: false,
                preloadedInstances: allInstances,
                onComplete: onComplete
            )
        }
    }

    /// Arms an inline confirmation or Hold-to-Force-Quit strip inside the row (zero NSAlert).
    func armQuitApp(
        rowID: String,
        name: String,
        control: ContributorControl,
        onlyPID: pid_t? = nil,
        force: Bool = false,
        onComplete: (() -> Void)? = nil
    ) {
        armQuitApp(
            rowID: rowID,
            name: name,
            control: control,
            onlyPID: onlyPID,
            force: force,
            preloadedInstances: nil,
            onComplete: onComplete
        )
    }

    private func armQuitApp(
        rowID: String,
        name: String,
        control: ContributorControl,
        onlyPID: pid_t?,
        force: Bool,
        preloadedInstances: [NSRunningApplication]?,
        onComplete: (() -> Void)?
    ) {
        disarmInlineAction()
        let allInstances: [NSRunningApplication]
        if let preloadedInstances {
            allInstances = preloadedInstances
        } else {
            invalidateCache()
            allInstances = instances(for: control)
        }
        let targets = allInstances.filter { onlyPID == nil || $0.processIdentifier == onlyPID }
        guard !targets.isEmpty, let rawPath = control.primaryApplicationPath else {
            showMessage("App already closed.")
            return
        }
        let bundlePath = cachedCanonicalPath(for: URL(fileURLWithPath: rawPath))
        let bundleID = resolveBundleIdentifier(bundlePath: bundlePath, instances: allInstances)
        let includeHelpers = onlyPID == nil || allInstances.count <= targets.count

        let kind: ArmedRowActionKind = force
            ? .holdForceQuitApp(name: name, instanceCount: targets.count, onlyPID: onlyPID)
            : .confirmQuitApp(name: name, instanceCount: targets.count, onlyPID: onlyPID)
        let baseSummary: String = {
            if force { return "Unsaved work lost" }
            if targets.count > 1 { return "\(targets.count) instances" }
            return "Background app"
        }()
        armedRowAction = ArmedRowAction(id: rowID, kind: kind, summary: baseSummary, helperCount: 0)
        armedExecution = { [weak self] in
            if force {
                self?.executeForceQuitApp(
                    rowID: rowID,
                    name: name,
                    control: control,
                    onlyPID: onlyPID,
                    onComplete: onComplete
                )
            } else {
                self?.executeQuitApp(
                    rowID: rowID,
                    name: name,
                    control: control,
                    onlyPID: onlyPID,
                    onComplete: onComplete
                )
            }
        }

        let previewRoots = Set(targets.map(\.processIdentifier))
        previewTask = Task { @MainActor [weak self, controller] in
            let children = await controller.previewDescendants(
                roots: previewRoots,
                bundlePath: bundlePath,
                bundleIdentifier: bundleID,
                includeBundleHelpers: includeHelpers
            )
            guard let self, !Task.isCancelled, self.armedRowAction?.id == rowID else { return }
            let count = children.count
            guard count > 0 else { return }
            let noun = count == 1 ? "helper" : "helpers"
            // Force keeps the short warning, so the app name stays readable. The tooltip gives the count.
            let summary = force ? baseSummary : "\(baseSummary) · +\(count) \(noun)"
            self.armedRowAction = ArmedRowAction(id: rowID, kind: kind, summary: summary, helperCount: count)
        }
    }

    /// Runs graceful `quitAppTree` immediately with row-level pending/spinner/escalation feedback.
    func executeQuitApp(
        rowID: String,
        name: String,
        control: ContributorControl,
        onlyPID: pid_t? = nil,
        onComplete: (() -> Void)? = nil
    ) {
        executeQuitApp(
            rowID: rowID,
            name: name,
            control: control,
            onlyPID: onlyPID,
            preloadedInstances: nil,
            onComplete: onComplete
        )
    }

    private func executeQuitApp(
        rowID: String,
        name: String,
        control: ContributorControl,
        onlyPID: pid_t?,
        preloadedInstances: [NSRunningApplication]?,
        onComplete: (() -> Void)?
    ) {
        disarmInlineAction()
        let allInstances: [NSRunningApplication]
        if let preloadedInstances {
            allInstances = preloadedInstances
        } else {
            invalidateCache()
            allInstances = instances(for: control)
        }
        let targets = allInstances.filter { onlyPID == nil || $0.processIdentifier == onlyPID }
        guard !targets.isEmpty, let rawPath = control.primaryApplicationPath else {
            showMessage("App already closed.")
            return
        }
        let bundlePath = cachedCanonicalPath(for: URL(fileURLWithPath: rawPath))
        let bundleID = resolveBundleIdentifier(bundlePath: bundlePath, instances: allInstances)
        let includeHelpers = onlyPID == nil || allInstances.count <= targets.count

        Task { @MainActor [weak self, controller] in
            guard let self else { return }
            let offerForce: () -> Void = { [weak self] in
                self?.armQuitApp(
                    rowID: rowID,
                    name: name,
                    control: control,
                    onlyPID: onlyPID,
                    force: true,
                    onComplete: onComplete
                )
            }
            if self.launchingGracefulAction {
                self.show(.busy(.quit), onOffer: offerForce)
                return
            }
            self.launchingGracefulAction = true
            defer { self.launchingGracefulAction = false }
            if await controller.isBusy {
                self.show(.busy(.quit), onOffer: offerForce)
                return
            }

            let live = targets.filter(self.eligible)
            guard !live.isEmpty else {
                self.showMessage("\(name) already closed.")
                onComplete?()
                return
            }

            let token = self.progress.begin(
                rowID: rowID,
                label: "Quitting…",
                forceEscalation: { [weak self] in
                    self?.executeForceQuitApp(
                        rowID: rowID,
                        name: name,
                        control: control,
                        onlyPID: onlyPID,
                        onComplete: onComplete
                    )
                }
            )

            let rootPIDs = Set(live.map(\.processIdentifier))
            let acceptedBox = RunningAppBox()
            let outcome = await controller.quitAppTree(
                roots: rootPIDs,
                bundlePath: bundlePath,
                bundleIdentifier: bundleID,
                includeBundleHelpers: includeHelpers,
                shouldEscalateRootsToSIGTERM: { @MainActor stillLivePIDs in
                    let stillLiveApps = acceptedBox.apps.filter { stillLivePIDs.contains($0.processIdentifier) && !$0.isTerminated }
                    if !stillLiveApps.contains(where: { $0.activationPolicy == .regular }) {
                        return true
                    }
                    return !Self.hasVisibleNormalWindow(for: stillLivePIDs)
                },
                onBeforeWait: { @MainActor in
                    acceptedBox.apps = live
                    let accepted = live.filter { $0.terminate() }
                    return !accepted.isEmpty
                },
                onStillOpenAfterGrace: { @MainActor [weak self] in
                    if let regular = acceptedBox.apps.first(where: { !$0.isTerminated && $0.activationPolicy == .regular }) {
                        self?.markActivatingTargetForSavePrompt()
                        regular.activate(options: [])
                    }
                },
                activeRootPIDs: { @MainActor in
                    Set(acceptedBox.apps.filter { !$0.isTerminated }.map(\.processIdentifier))
                }
            )
            await self.finish(
                token,
                report: .ended(.quit, name: name, outcome: outcome),
                onComplete: onComplete,
                onOffer: offerForce
            )
        }
    }

    /// Runs `forceKillTree` immediately (invoked after Hold-to-Force-Quit completes).
    func executeForceQuitApp(
        rowID: String,
        name: String,
        control: ContributorControl,
        onlyPID: pid_t? = nil,
        onComplete: (() -> Void)? = nil
    ) {
        disarmInlineAction()
        invalidateCache()
        let allInstances = instances(for: control)
        let targets = allInstances.filter { onlyPID == nil || $0.processIdentifier == onlyPID }
        guard !targets.isEmpty, let rawPath = control.primaryApplicationPath else {
            showMessage("App already closed.")
            return
        }
        let bundlePath = cachedCanonicalPath(for: URL(fileURLWithPath: rawPath))
        let bundleID = resolveBundleIdentifier(bundlePath: bundlePath, instances: allInstances)
        let includeHelpers = onlyPID == nil || allInstances.count <= targets.count

        Task { @MainActor [weak self, controller] in
            guard let self else { return }
            let offerForce: () -> Void = { [weak self] in
                self?.armQuitApp(
                    rowID: rowID,
                    name: name,
                    control: control,
                    onlyPID: onlyPID,
                    force: true,
                    onComplete: onComplete
                )
            }
            let live = targets.filter(self.eligible)
            guard !live.isEmpty else {
                self.showMessage("\(name) already closed.")
                onComplete?()
                return
            }

            let token = self.progress.begin(
                rowID: rowID,
                label: "Force quitting…"
            )

            let rootPIDs = Set(live.map(\.processIdentifier))
            let outcome = await controller.forceKillTree(
                roots: rootPIDs,
                bundlePath: bundlePath,
                bundleIdentifier: bundleID,
                includeBundleHelpers: includeHelpers,
                onForceTerminateRoots: { @MainActor in
                    for app in live where !app.isTerminated {
                        _ = app.forceTerminate()
                    }
                }
            )
            await self.finish(
                token,
                report: .ended(.forceQuit, name: name, outcome: outcome, rootCount: live.count),
                onComplete: onComplete,
                onOffer: offerForce
            )
        }
    }

    // MARK: Row action results

    private func finish(
        _ token: RowActionProgress.Token,
        report: ActionReport,
        onComplete: (() -> Void)?,
        onOffer: @escaping () -> Void
    ) async {
        await progress.settle(token)
        invalidateCache()
        progress.end(token, doneLabel: report.doneLabel)
        show(report, onComplete: onComplete, onOffer: onOffer)
    }

    private func show(_ report: ActionReport, onComplete: (() -> Void)? = nil, onOffer: (() -> Void)? = nil) {
        if let message = report.message {
            showMessage(
                message,
                tone: report.tone,
                transient: report.isTransient,
                action: report.offer.map { NoticeAction(title: $0.title, destructive: $0.isDestructive) },
                onAction: report.offer == nil ? nil : onOffer
            )
        }
        if report.needsRefresh { onComplete?() }
    }

    private func markActivatingTargetForSavePrompt() {
        savePromptFlagTask?.cancel()
        isActivatingTargetForSavePrompt = true
        savePromptFlagTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard let self, !Task.isCancelled else { return }
            self.isActivatingTargetForSavePrompt = false
        }
    }

    // MARK: Banner timing & AppKit helpers

    private func syncNoticeInteractionHold() {
        if noticeHovered || noticePressed {
            currentHolds.insert(.hover)
            noticeTimer.hold(.hover)
        } else {
            currentHolds.remove(.hover)
            noticeTimer.release(.hover)
        }
    }

    /// One running app with its paths. Canonical path resolution runs lazily only on non-matching paths.
    private struct RunningApp {
        let instance: NSRunningApplication
        let bundleURL: URL
        let path: String
    }

    private func eligibleRunningApps(for snapshotDate: Date?) -> [RunningApp] {
        if let snapshotDate, cachedSnapshotDate == snapshotDate {
            return cachedRunningApps
        }
        let apps = NSWorkspace.shared.runningApplications.filter(eligible).compactMap { app in
            app.bundleURL.map {
                RunningApp(instance: app, bundleURL: $0, path: $0.standardizedFileURL.path)
            }
        }
        cachedSnapshotDate = snapshotDate
        cachedRunningApps = apps
        cachedInstances = [:]
        return apps
    }

    private func showMessage(
        _ text: String,
        tone: BannerTone = .info,
        transient: Bool = true,
        action: NoticeAction? = nil,
        onAction: (() -> Void)? = nil
    ) {
        noticeTimer.cancel()
        noticeActionHandler = onAction
        notice = ActionNotice(text: text, tone: tone, action: action, dismissible: true)
        if !currentHolds.contains(.panelHidden) {
            NSAccessibility.post(
                element: NSApp as Any,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: text,
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue
                ]
            )
        }
        guard transient else { return }
        let words = text.split(whereSeparator: \.isWhitespace).count
        let minDuration = action != nil ? 6.0 : 4.0
        let duration = min(8.5, max(minDuration, 2.5 + Double(words) * 0.28))
        noticeTimer.start(durationSeconds: duration, initialHolds: currentHolds) { [weak self] in
            self?.noticeActionHandler = nil
            self?.notice = nil
        }
    }

    private func eligible(_ app: NSRunningApplication) -> Bool {
        guard !app.isTerminated,
              app.processIdentifier > 1,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let id = app.bundleIdentifier, !id.isEmpty,
              let url = app.bundleURL else { return false }
        if app.activationPolicy == .regular { return true }
        if app.activationPolicy == .accessory {
            return !url.standardizedFileURL.path.hasPrefix("/System/")
        }
        return false
    }

    /// Checks only CoreGraphics window owner PID, layer, alpha, and bounds (no titles or content)
    /// to distinguish an app holding a visible Save sheet from a windowless/menu-bar background app.
    private static func hasVisibleNormalWindow(for pids: Set<Int32>) -> Bool {
        guard !pids.isEmpty,
              let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let modalLayer = Int(CGWindowLevelForKey(.modalPanelWindow))
        for window in info {
            guard let pid = window[kCGWindowOwnerPID as String] as? Int32,
                  pids.contains(pid),
                  let layer = window[kCGWindowLayer as String] as? Int,
                  layer == 0 || layer == modalLayer,
                  let alpha = window[kCGWindowAlpha as String] as? Double, alpha > 0.01,
                  let rawBounds = window[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: rawBounds as CFDictionary) else {
                continue
            }
            if bounds.width >= 50, bounds.height >= 50 {
                return true
            }
        }
        return false
    }
}

@MainActor
private final class RunningAppBox {
    var apps: [NSRunningApplication] = []
}
