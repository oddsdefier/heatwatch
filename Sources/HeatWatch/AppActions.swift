import AppKit
import Foundation
import HeatWatchCore

enum BannerTone: Equatable, Sendable {
    case info
    case success
    case warning
}

struct ActionNotice: Equatable, Sendable {
    let text: String
    let tone: BannerTone
}

/// Thin AppKit UI adapter (`NSAlert`, `NSRunningApplication`, `NSPasteboard`, `NSWorkspace`)
/// delegating all process-tree discovery, signaling, and multi-wave teardown to ProcessController.
@MainActor
final class AppActions: ObservableObject {
    @Published private(set) var notice: ActionNotice?

    private let controller: ProcessController
    private let noticeTimer = HoldTimer()
    private var currentHolds: Set<TimerHold> = []
    private var pendingNoticeTask: Task<Void, Never>?
    private var pendingShownAt: Double?
    private var cachedSnapshotDate: Date?
    private var cachedRunningApps: [NSRunningApplication] = []

    init(controller: ProcessController = ProcessController()) {
        self.controller = controller
    }

    func setNoticeHovered(_ hovered: Bool) {
        if hovered {
            currentHolds.insert(.hover)
            noticeTimer.hold(.hover)
        } else {
            currentHolds.remove(.hover)
            noticeTimer.release(.hover)
        }
    }

    func setPanelVisible(_ visible: Bool) {
        if visible {
            currentHolds.remove(.panelHidden)
            noticeTimer.release(.panelHidden)
        } else {
            currentHolds.insert(.panelHidden)
            noticeTimer.hold(.panelHidden)
        }
    }

    func invalidateCache() {
        cachedSnapshotDate = nil
        cachedRunningApps = []
    }

    func instances(for control: ContributorControl, snapshotDate: Date? = nil) -> [NSRunningApplication] {
        guard let path = control.singleApplicationPath else { return [] }
        let apps = eligibleRunningApps(for: snapshotDate)
        if let owner = apps.first(where: { $0.bundleURL?.standardizedFileURL.path == path }),
           let identifier = owner.bundleIdentifier, !identifier.isEmpty {
            return apps.filter {
                $0.bundleIdentifier == identifier && $0.bundleURL?.standardizedFileURL.path == path
            }.sorted { $0.processIdentifier < $1.processIdentifier }
        }
        let target = LiveProcessAdapter.canonicalPath(URL(fileURLWithPath: path))
        let resolved = apps.compactMap { app -> (NSRunningApplication, String, String)? in
            guard let id = app.bundleIdentifier, !id.isEmpty,
                  let url = app.bundleURL else { return nil }
            return (app, id, LiveProcessAdapter.canonicalPath(url))
        }
        guard let (_, identifier, _) = resolved.first(where: { $0.2 == target }) else { return [] }
        return resolved.compactMap { $0.1 == identifier && $0.2 == target ? $0.0 : nil }
            .sorted { $0.processIdentifier < $1.processIdentifier }
    }

    func hasRegularWindowInstance(_ instances: [NSRunningApplication]) -> Bool {
        instances.contains { $0.activationPolicy == .regular }
    }

    func show(_ control: ContributorControl) {
        invalidateCache()
        guard let app = instances(for: control).first(where: { $0.activationPolicy == .regular }) else { return }
        app.activate(options: [])
    }

    func hide(_ control: ContributorControl) {
        invalidateCache()
        for app in instances(for: control) where app.activationPolicy == .regular { app.hide() }
    }

    func canSignalProcess(pid: Int32, birth: UInt64, isOwnUser: Bool, isSystem: Bool) -> Bool {
        controller.canSignal(pid: pid, birth: birth, isOwnUser: isOwnUser, isSystem: isSystem)
    }

    func copyPID(_ pid: Int32) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(String(pid), forType: .string) {
            showMessage("Copied PID \(pid).", tone: .success)
        }
    }

    func revealBinary(at path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    // MARK: Process-tree actions

    func pauseProcess(pid: Int32, birth: UInt64, name: String, onComplete: (() -> Void)? = nil) {
        let target = ProcessTarget(pid: pid, birth: birth)
        Task { @MainActor [weak self, controller] in
            let outcome = await controller.pauseTree(root: target)
            guard let self else { return }
            switch outcome {
            case .changed(let count) where count > 1:
                self.showMessage("Paused \(name) and \(count - 1) child process(es). Choose Resume to continue.", tone: .success)
                onComplete?()
            case .changed:
                self.showMessage("Paused \(name) (PID \(pid)). Choose Resume to continue.", tone: .success)
                onComplete?()
            case .alreadyExited:
                self.showMessage("\(name) (PID \(pid)) already exited.", tone: .info)
                onComplete?()
            case .failed:
                self.showMessage("Could not pause \(name) (PID \(pid)).", tone: .warning)
            }
        }
    }

    func resumeProcess(pid: Int32, birth: UInt64, name: String, onComplete: (() -> Void)? = nil) {
        let target = ProcessTarget(pid: pid, birth: birth)
        Task { @MainActor [weak self, controller] in
            let outcome = await controller.resumeTree(root: target)
            guard let self else { return }
            switch outcome {
            case .changed(let count) where count > 1:
                self.showMessage("Resumed \(name) and \(count - 1) child process(es).", tone: .success)
                onComplete?()
            case .changed:
                self.showMessage("Resumed \(name) (PID \(pid)).", tone: .success)
                onComplete?()
            case .alreadyExited:
                self.showMessage("\(name) (PID \(pid)) already exited.", tone: .info)
                onComplete?()
            case .failed:
                self.showMessage("Could not resume \(name) (PID \(pid)).", tone: .warning)
            }
        }
    }

    func confirmStopProcess(pid: Int32, birth: UInt64, name: String, force: Bool = false,
                            onComplete: (() -> Void)? = nil) {
        Task { @MainActor [weak self, controller] in
            guard let self else { return }
            if !force, await controller.isBusy {
                self.showMessage("Another stop/quit action is in progress. Choose Force Stop to override.", transient: false)
                return
            }
            let previewChildren = await controller.previewDescendants(
                roots: [pid], bundlePath: nil, includeBundleHelpers: false
            )
            let childNote = previewChildren.isEmpty
                ? "PID \(pid)"
                : "PID \(pid) · \(previewChildren.count) child \(previewChildren.count == 1 ? "process" : "processes")"

            let alert = NSAlert()
            alert.alertStyle = force ? .critical : .warning
            alert.messageText = force ? "Force Stop \(name)?" : "Stop \(name)?"
            alert.informativeText = force
                ? "Immediately kills \(name) and all of its child processes with SIGKILL. Unsaved work will be lost.\n\nTarget: \(childNote)"
                : "Sends a normal stop signal (SIGTERM) to \(name) and all of its child processes, then cleans up any leftover children after exit.\n\nTarget: \(childNote)"
            alert.addButton(withTitle: "Cancel")
            let actionButton = alert.addButton(withTitle: force ? "Force Stop" : "Stop Process")
            if force { actionButton.hasDestructiveAction = true }
            let response = alert.runModal()
            Self.clearWindowFocus()
            guard response == .alertSecondButtonReturn else { return }

            let rootTarget = ProcessTarget(pid: pid, birth: birth)
            self.schedulePendingMessage(force ? "Force stopping \(name) and child processes…"
                                              : "Stopping \(name) and child processes…")
            let outcome: TeardownOutcome
            if force {
                outcome = await controller.forceKillTree(
                    roots: [pid],
                    explicitTargets: [rootTarget],
                    bundlePath: nil,
                    includeBundleHelpers: false
                )
            } else {
                outcome = await controller.stopProcessTree(root: rootTarget)
            }
            await self.finishPendingGrace()
            self.invalidateCache()

            switch outcome {
            case .cancelled:
                return
            case .busy:
                self.showMessage("Another stop/quit action is in progress. Choose Force Stop to override.", transient: false)
            case .stillOpen:
                self.showMessage("\(name) (PID \(pid)) is still running. Choose Force Stop to kill it and its children.", tone: .warning)
                onComplete?()
            case .completed(let stopped, let remaining):
                onComplete?()
                if remaining > 0 {
                    self.showMessage("\(force ? "Force stopped" : "Stopped") \(name). \(remaining) process(es) could not be stopped.", tone: .warning)
                } else if force && stopped > 1 {
                    self.showMessage("Force stopped \(name) and \(stopped - 1) child process(es).", tone: .success)
                } else if !force && stopped > 0 {
                    let noun = stopped == 1 ? "child process" : "child processes"
                    self.showMessage("Stopped \(name) and \(stopped) \(noun).", tone: .success)
                } else {
                    self.showMessage("\(force ? "Force stopped" : "Stopped") \(name) (PID \(pid)).", tone: .success)
                }
            }
        }
    }

    // MARK: App bundle actions

    func confirmQuit(_ name: String, control: ContributorControl, onlyPID: pid_t? = nil,
                     onComplete: (() -> Void)? = nil) {
        invalidateCache()
        let allInstances = instances(for: control)
        let targets = allInstances.filter { onlyPID == nil || $0.processIdentifier == onlyPID }
        guard !targets.isEmpty, let rawPath = control.singleApplicationPath else {
            showMessage("No eligible app instances remain.")
            return
        }
        let bundlePath = LiveProcessAdapter.canonicalPath(URL(fileURLWithPath: rawPath))
        let includeHelpers = onlyPID == nil || allInstances.count <= targets.count

        Task { @MainActor [weak self, controller] in
            guard let self else { return }
            if await controller.isBusy {
                self.showMessage("A Quit action is in progress. Finish any save prompt or choose Force Quit.", transient: false)
                return
            }
            let previewRoots = Set(targets.map(\.processIdentifier))
            let previewChildren = await controller.previewDescendants(
                roots: previewRoots, bundlePath: bundlePath, includeBundleHelpers: includeHelpers
            )
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = targets.count == 1 ? "Quit \(name)?" : "Quit all \(targets.count) instances of \(name)?"
            let pids = targets.map { String($0.processIdentifier) }.joined(separator: ", ")
            let helperSummary = previewChildren.isEmpty
                ? "Instances: \(pids)"
                : "Instances: \(pids) · \(previewChildren.count) child/helper \(previewChildren.count == 1 ? "process" : "processes")"
            alert.informativeText = "Requests a normal Quit first so you can save open work. After the app closes, HeatWatch stops all leftover helper, child, and subprocesses.\n\n\(helperSummary)"
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Quit App")
            let response = alert.runModal()
            Self.clearWindowFocus()
            guard response == .alertSecondButtonReturn else { return }

            let live = targets.filter(self.eligible)
            guard !live.isEmpty else {
                self.showMessage("\(name) already closed.")
                onComplete?()
                return
            }
            let rootPIDs = Set(live.map(\.processIdentifier))
            self.schedulePendingMessage("Waiting for \(name) to close…")

            let acceptedBox = RunningAppBox()
            let outcome = await controller.quitAppTree(
                roots: rootPIDs,
                bundlePath: bundlePath,
                includeBundleHelpers: includeHelpers,
                onBeforeWait: { @MainActor in
                    let accepted = live.filter { $0.terminate() }
                    guard !accepted.isEmpty else { return false }
                    if let regular = accepted.first(where: { $0.activationPolicy == .regular }) {
                        regular.activate(options: [])
                    }
                    acceptedBox.apps = accepted
                    return true
                },
                activeRootPIDs: { @MainActor in
                    Set(acceptedBox.apps.filter { !$0.isTerminated }.map(\.processIdentifier))
                }
            )
            await self.finishPendingGrace()
            self.invalidateCache()

            switch outcome {
            case .cancelled:
                return
            case .busy:
                self.showMessage("A Quit action is in progress. Finish any save prompt or choose Force Quit.", transient: false)
            case .stillOpen:
                let acceptedCount = acceptedBox.apps.count
                if acceptedCount == 0 {
                    self.showMessage("Could not request Quit for \(name). Choose Force Quit if it is stuck.", tone: .warning)
                } else {
                    self.showMessage("\(name) is still open. Save or cancel in the app, or choose Force Quit if it is stuck.", tone: .warning)
                }
            case .completed(let stopped, let remaining):
                onComplete?()
                if remaining > 0 {
                    self.showMessage("Quit \(name). \(remaining) helper/child process(es) could not be stopped.", tone: .warning)
                } else if stopped > 0 {
                    let noun = stopped == 1 ? "helper/child process" : "helper/child processes"
                    self.showMessage("Quit \(name) and stopped \(stopped) leftover \(noun).", tone: .success)
                } else {
                    self.showMessage("Quit \(name).", tone: .success)
                }
            }
        }
    }

    func confirmForceQuit(_ name: String, control: ContributorControl, onlyPID: pid_t? = nil,
                          onComplete: (() -> Void)? = nil) {
        invalidateCache()
        let allInstances = instances(for: control)
        let targets = allInstances.filter { onlyPID == nil || $0.processIdentifier == onlyPID }
        guard !targets.isEmpty, let rawPath = control.singleApplicationPath else {
            showMessage("No eligible app instances remain.")
            return
        }
        let bundlePath = LiveProcessAdapter.canonicalPath(URL(fileURLWithPath: rawPath))
        let includeHelpers = onlyPID == nil || allInstances.count <= targets.count

        Task { @MainActor [weak self, controller] in
            guard let self else { return }
            let previewRoots = Set(targets.map(\.processIdentifier))
            let previewChildren = await controller.previewDescendants(
                roots: previewRoots, bundlePath: bundlePath, includeBundleHelpers: includeHelpers
            )
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = targets.count == 1 ? "Force Quit \(name)?" : "Force Quit all \(targets.count) instances of \(name)?"
            let pids = targets.map { String($0.processIdentifier) }.joined(separator: ", ")
            let helperSummary = previewChildren.isEmpty
                ? "Instances: \(pids)"
                : "Instances: \(pids) · \(previewChildren.count) child/helper \(previewChildren.count == 1 ? "process" : "processes")"
            alert.informativeText = "Unsaved work in \(name) will be lost immediately. Freezes and kills the app plus every child, helper, and subprocess.\n\n\(helperSummary)"
            alert.addButton(withTitle: "Cancel")
            let forceButton = alert.addButton(withTitle: "Force Quit")
            forceButton.hasDestructiveAction = true
            let response = alert.runModal()
            Self.clearWindowFocus()
            guard response == .alertSecondButtonReturn else { return }

            let live = targets.filter(self.eligible)
            guard !live.isEmpty else {
                self.showMessage("\(name) already closed.")
                onComplete?()
                return
            }
            let rootPIDs = Set(live.map(\.processIdentifier))
            self.schedulePendingMessage("Force quitting \(name) and all child/helper processes…")

            let outcome = await controller.forceKillTree(
                roots: rootPIDs,
                bundlePath: bundlePath,
                includeBundleHelpers: includeHelpers,
                onForceTerminateRoots: { @MainActor in
                    for app in live where !app.isTerminated {
                        _ = app.forceTerminate()
                    }
                }
            )
            await self.finishPendingGrace()
            self.invalidateCache()

            switch outcome {
            case .cancelled, .busy, .stillOpen:
                return
            case .completed(let stopped, let remaining):
                onComplete?()
                if remaining > 0 {
                    self.showMessage("Force quit \(name). \(remaining) process(es) could not be stopped.", tone: .warning)
                } else {
                    let extra = max(0, stopped - live.count)
                    if extra > 0 {
                        let noun = extra == 1 ? "child/helper process" : "child/helper processes"
                        self.showMessage("Force quit \(name) and \(extra) \(noun).", tone: .success)
                    } else {
                        self.showMessage("Force quit \(name).", tone: .success)
                    }
                }
            }
        }
    }

    // MARK: Banner timing & AppKit helpers

    private func eligibleRunningApps(for snapshotDate: Date?) -> [NSRunningApplication] {
        if let snapshotDate, cachedSnapshotDate == snapshotDate {
            return cachedRunningApps
        }
        let apps = NSWorkspace.shared.runningApplications.filter(eligible)
        cachedSnapshotDate = snapshotDate
        cachedRunningApps = apps
        return apps
    }

    private func schedulePendingMessage(_ text: String) {
        pendingNoticeTask?.cancel()
        pendingShownAt = nil
        noticeTimer.cancel()
        pendingNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            self.pendingShownAt = MonotonicClock.nowSeconds()
            self.notice = ActionNotice(text: text, tone: .info)
        }
    }

    private func finishPendingGrace() async {
        pendingNoticeTask?.cancel()
        pendingNoticeTask = nil
        if let shownAt = pendingShownAt {
            let elapsed = MonotonicClock.nowSeconds() - shownAt
            if elapsed < 0.30 {
                try? await Task.sleep(for: .milliseconds(Int(((0.30 - elapsed) * 1000).rounded())))
            }
            pendingShownAt = nil
        }
    }

    private func showMessage(_ text: String, tone: BannerTone = .info, transient: Bool = true) {
        pendingNoticeTask?.cancel()
        pendingNoticeTask = nil
        pendingShownAt = nil
        noticeTimer.cancel()
        notice = ActionNotice(text: text, tone: tone)
        guard transient else { return }
        let words = text.split(whereSeparator: \.isWhitespace).count
        let duration = min(8.5, max(4.0, 2.5 + Double(words) * 0.28))
        noticeTimer.start(durationSeconds: duration, initialHolds: currentHolds) { [weak self] in
            self?.notice = nil
        }
    }

    private func eligible(_ app: NSRunningApplication) -> Bool {
        guard !app.isTerminated,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let id = app.bundleIdentifier, !id.isEmpty,
              let url = app.bundleURL else { return false }
        if app.activationPolicy == .regular { return true }
        if app.activationPolicy == .accessory {
            return !url.standardizedFileURL.path.hasPrefix("/System/")
        }
        return false
    }

    private static func clearWindowFocus() {
        for window in NSApp.windows {
            window.makeFirstResponder(nil)
        }
        DispatchQueue.main.async {
            for window in NSApp.windows {
                window.makeFirstResponder(nil)
            }
        }
    }
}

@MainActor
private final class RunningAppBox {
    var apps: [NSRunningApplication] = []
}
