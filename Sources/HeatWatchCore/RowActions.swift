import Foundation

// MARK: Row action results (one place for outcome text, labels, and follow-up offers)

public enum BannerTone: Equatable, Sendable {
    case info
    case success
    case warning
}

public enum RowActionKind: Equatable, Sendable {
    case throttle, restoreSpeed, pause, resume
    case stop, forceStop, quit, forceQuit
}

/// What the user reads after a row action ends, and what they can do next.
public struct ActionReport: Equatable, Sendable {
    public enum Offer: Equatable, Sendable {
        case restoreSpeed, resume, forceStop, forceQuit

        public var title: String {
            switch self {
            case .restoreSpeed: return "Restore"
            case .resume: return "Resume"
            case .forceStop: return "Force Stop"
            case .forceQuit: return "Force Quit"
            }
        }

        public var isDestructive: Bool { self == .forceStop || self == .forceQuit }
    }

    /// Banner text. Nil when the row label says enough, or the user cancelled.
    public let message: String?
    /// Short label the row shows after a clean end.
    public let doneLabel: String?
    public let tone: BannerTone
    public let offer: Offer?
    /// False for a banner that waits until the user acts or dismisses it.
    public let isTransient: Bool
    /// True when the process state may have changed, so the caller must sample again.
    public let needsRefresh: Bool

    private init(
        _ message: String?,
        tone: BannerTone,
        doneLabel: String? = nil,
        offer: Offer? = nil,
        isTransient: Bool = true,
        needsRefresh: Bool = true
    ) {
        self.message = message
        self.doneLabel = doneLabel
        self.tone = tone
        self.offer = offer
        self.isTransient = isTransient
        self.needsRefresh = needsRefresh
    }

    /// Report for an action that changes processes and leaves them alive.
    public static func adjusted(_ kind: RowActionKind, name: String, outcome: PauseOutcome) -> ActionReport {
        switch outcome {
        case .changed(let count):
            let tree = count > 1 ? "\(name) tree" : name
            switch kind {
            case .throttle: return ActionReport("Shifted \(name) to E-cores.", tone: .success, offer: .restoreSpeed)
            case .restoreSpeed: return ActionReport("Restored \(name) speed.", tone: .success)
            case .pause: return ActionReport("Paused \(tree).", tone: .success, offer: .resume)
            default: return ActionReport("Resumed \(tree).", tone: .success)
            }
        case .alreadyExited:
            return ActionReport("\(name) already exited.", tone: .info)
        case .failed:
            let attempt: String
            switch kind {
            case .throttle: attempt = "shift \(name) to E-cores"
            case .restoreSpeed: attempt = "restore \(name) speed"
            case .pause: attempt = "pause \(name)"
            default: attempt = "resume \(name)"
            }
            return ActionReport("Could not \(attempt). Try again.", tone: .warning, needsRefresh: false)
        }
    }

    /// Report for an action that ends processes. `rootCount` is the number of main processes targeted.
    public static func ended(
        _ kind: RowActionKind,
        name: String,
        outcome: TeardownOutcome,
        rootCount: Int = 1
    ) -> ActionReport {
        let isQuit = kind == .quit || kind == .forceQuit
        switch outcome {
        case .cancelled:
            return ActionReport(nil, tone: .info, needsRefresh: false)
        case .busy:
            return busy(kind)
        case .stillOpen:
            return ActionReport(
                kind == .quit
                    ? "\(name) is still running. Save or cancel in the app, or force quit."
                    : "\(name) is still running.",
                tone: .warning,
                offer: isQuit ? .forceQuit : .forceStop
            )
        case .completed(let stopped, let remaining, let labels):
            let verb: String
            let shortVerb: String
            let extra: Int
            switch kind {
            case .quit: (verb, shortVerb, extra) = ("Quit", "Quit", stopped)
            case .forceQuit: (verb, shortVerb, extra) = ("Force quit", "Force quit", stopped - rootCount)
            case .forceStop: (verb, shortVerb, extra) = ("Force stopped", "Killed", stopped - rootCount)
            default: (verb, shortVerb, extra) = ("Stopped", "Stopped", stopped)
            }
            if !labels.isEmpty {
                let jobs = labels.joined(separator: ", ")
                let restarted: String
                switch kind {
                case .quit: restarted = "Quit \(name), but macOS restarted its helper"
                case .forceQuit: restarted = "Force quit \(name), but macOS restarted it"
                default: restarted = "macOS restarted \(name)"
                }
                return ActionReport(
                    "\(restarted) (\(jobs)). Turn it off in System Settings → Login Items.",
                    tone: .warning
                )
            }
            if remaining > 0 {
                let rest = "\(remaining) process\(remaining == 1 ? " is" : "es are") still running. Check Activity Monitor."
                return ActionReport("\(verb) \(name). \(rest)", tone: .warning)
            }
            return ActionReport(nil, tone: .success, doneLabel: extra > 0 ? "\(shortVerb) +\(extra)" : shortVerb)
        }
    }

    /// Report for an action that cannot start because another stop or quit runs.
    public static func busy(_ kind: RowActionKind) -> ActionReport {
        let isQuit = kind == .quit || kind == .forceQuit
        return ActionReport(
            isQuit
                ? "Another quit is in progress. Finish its save prompt or force quit."
                : "Another stop or quit is running. Wait or force stop.",
            tone: .info,
            offer: isQuit ? .forceQuit : .forceStop,
            isTransient: false,
            needsRefresh: false
        )
    }
}

// MARK: Row action progress (spinner delay, minimum display, force escalation, done label)

public struct ActiveRowAction: Equatable, Sendable {
    public let id: String
    public internal(set) var label: String
    public internal(set) var startedAt: Double
    public internal(set) var showSpinner = false
    public internal(set) var canForceEscalate = false
    public internal(set) var justCompleted = false
}

/// Tracks the one row action in progress. A newer action replaces it, and late calls from the older one do nothing.
@MainActor
public final class RowActionProgress {
    public typealias Token = UUID

    public static let spinnerDelaySeconds = 0.15
    public static let spinnerMinimumSeconds = 0.30
    public static let escalationDelaySeconds = 1.8
    public static let doneDisplaySeconds = 0.65

    public private(set) var current: ActiveRowAction? {
        didSet { if current != oldValue { onChange?(current) } }
    }
    public var onChange: ((ActiveRowAction?) -> Void)?

    private let clock: any HoldTimerAdapter
    private var token = Token()
    private var spinnerShownAt: Double?
    private var forceEscalation: (() -> Void)?
    private var tasks: [Task<Void, Never>] = []

    public init(clock: any HoldTimerAdapter = LiveHoldTimerAdapter()) {
        self.clock = clock
    }

    /// Starts progress for a row. Pass `forceEscalation` to offer a force action when the wait gets long.
    public func begin(rowID: String, label: String, forceEscalation: (() -> Void)? = nil) -> Token {
        cancelTasks()
        spinnerShownAt = nil
        let token = Token()
        self.token = token
        self.forceEscalation = forceEscalation
        current = ActiveRowAction(id: rowID, label: label, startedAt: clock.nowSeconds())
        after(Self.spinnerDelaySeconds) { progress in
            progress.spinnerShownAt = progress.clock.nowSeconds()
            progress.current?.showSpinner = true
        }
        if forceEscalation != nil {
            after(Self.escalationDelaySeconds) { $0.current?.canForceEscalate = true }
        }
        return token
    }

    /// Waits until a visible spinner has met its minimum display time, so it never flashes.
    public func settle(_ token: Token) async {
        guard token == self.token else { return }
        cancelTasks()
        forceEscalation = nil
        current?.canForceEscalate = false
        guard let shownAt = spinnerShownAt else { return }
        let elapsed = max(0, clock.nowSeconds() - shownAt)
        let left = Self.spinnerMinimumSeconds - elapsed
        if left > 0 { await clock.sleep(seconds: left) }
        if token == self.token { spinnerShownAt = nil }
    }

    /// Shows the done label briefly, or clears the row when `doneLabel` is nil.
    public func end(_ token: Token, doneLabel: String?) {
        guard token == self.token else { return }
        cancelTasks()
        spinnerShownAt = nil
        forceEscalation = nil
        guard let doneLabel, let id = current?.id else {
            current = nil
            return
        }
        current = ActiveRowAction(id: id, label: doneLabel, startedAt: clock.nowSeconds(), justCompleted: true)
        after(Self.doneDisplaySeconds) { $0.current = nil }
    }

    /// Runs the force action. Returns false when the current action has none.
    @discardableResult
    public func escalate() -> Bool {
        guard let action = forceEscalation else { return false }
        forceEscalation = nil
        current?.canForceEscalate = false
        action()
        return true
    }

    private func after(_ seconds: Double, _ body: @escaping @MainActor (RowActionProgress) -> Void) {
        let token = token
        tasks.append(Task { @MainActor [weak self, clock] in
            await clock.sleep(seconds: seconds)
            guard let self, !Task.isCancelled, self.token == token else { return }
            body(self)
        })
    }

    private func cancelTasks() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
    }
}

/// Decides which controls a row can offer. Every row type uses the same rules.
public struct RowActionPolicy: Equatable, Sendable {
    /// The primary process can receive a pause, resume, or stop signal.
    public let canSignal: Bool
    /// The row can move to Efficiency cores, or back.
    public let canThrottle: Bool
    /// HeatWatch holds at least one process of this row on Efficiency cores.
    public let isThrottled: Bool

    public init(
        control: ContributorControl,
        instancePIDs: [Int32] = [],
        throttledPIDs: Set<Int32> = [],
        selfPID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) {
        let isAllowed = control.isOwnUser && !control.isSystem
        let validPrimary = control.primaryPID.map { $0 > 1 && $0 != selfPID } ?? false
        canSignal = isAllowed && control.primaryBSDBirth != 0 && validPrimary

        var hasActionablePID = validPrimary
        if !hasActionablePID {
            hasActionablePID = control.rootPIDs.contains { $0 > 1 && $0 != selfPID }
                || instancePIDs.contains { $0 > 1 && $0 != selfPID }
        }
        canThrottle = isAllowed && hasActionablePID

        var throttled = false
        if isAllowed && !throttledPIDs.isEmpty {
            if let pid = control.primaryPID, pid > 1, pid != selfPID, throttledPIDs.contains(pid) {
                throttled = true
            } else if control.rootPIDs.contains(where: { $0 > 1 && $0 != selfPID && throttledPIDs.contains($0) }) {
                throttled = true
            } else if instancePIDs.contains(where: { $0 > 1 && $0 != selfPID && throttledPIDs.contains($0) }) {
                throttled = true
            }
        }
        isThrottled = throttled
    }
}
