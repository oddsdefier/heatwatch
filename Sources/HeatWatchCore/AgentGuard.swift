import Foundation

// MARK: AgentGuard (evaluate, run, report back, record, undo)

/// Owns the opt-in guardrails for one session: it decides, acts, records, and retries what macOS refused.
/// Operations run one at a time, so a restore never overtakes a throttle that is still in progress.
@MainActor
public final class AgentGuard {
    public private(set) var log = GuardActivityLog()
    private let controller: ProcessController
    private var engine = AgentGuardEngine()
    private var tail: Task<Void, Never>?
    private var isShutDown = false

    public init(controller: ProcessController) {
        self.controller = controller
    }

    /// Runs the guard for one accepted sample. Returns alerts for the workers it paused.
    public func respond(
        to observation: SampleObservation,
        settings: AgentGuardSettings
    ) async -> [ThermalAlert] {
        await serialized { [self] in
            guard !isShutDown else { return [] }
            let snapshot = observation.snapshot
            var alerts: [ThermalAlert] = []
            for action in engine.evaluate(observation: observation, settings: settings) {
                let result = await run(action)
                engine.report(action, result: result, at: snapshot.date)
                log.record(action, result: result, snapshot: snapshot, settings: settings)
                if case .pauseDetachedWorker(let pid, let birth, let name) = action,
                   case .process(.changed) = result {
                    alerts.append(ThermalAlert(
                        category: "guard_paused_\(pid)",
                        title: "Detached worker paused",
                        body: "\(name) (PID \(pid)) used CPU for 3+ minutes. Resume it in Settings.",
                        actionKind: .orphan,
                        targetPID: pid,
                        targetBirth: birth,
                        targetName: name
                    ))
                }
            }
            return alerts
        }
    }

    /// Reverses one logged automatic action. Manual throttles stay in place.
    public func undo(eventID: Int) async {
        await serialized { [self] in
            guard let undo = log.events.first(where: { $0.id == eventID })?.undo else { return }
            let outcome: PauseOutcome
            switch undo {
            case .unthrottle(let control):
                outcome = await controller.unthrottleTree(ProcessScope(control), onlyAutomatic: true)
            case .resume(let target):
                outcome = await controller.resumeTree(root: target)
            }
            log.markUndone(id: eventID, at: Date(), result: outcome)
        }
    }

    /// Restarts the heat timers after sleep. Active throttles stay on record.
    public func handleWake() {
        engine.resetTimers()
    }

    /// Lifts every automatic throttle and refuses further work. Call it once before the app quits.
    public func shutdown() async {
        await serialized { [self] in
            isShutDown = true
            await controller.restoreAllThrottled(onlyAutomatic: true)
        }
    }

    private func run(_ action: AgentGuardAction) async -> GuardActionResult {
        switch action {
        case .throttleAgent(_, _, let control):
            return .process(await controller.throttleTree(ProcessScope(control), automatic: true))
        case .restoreAutoThrottledAgents:
            let count = await controller.restoreAllThrottled(onlyAutomatic: true)
            return .restored(count: count, remaining: await controller.automaticThrottleCount)
        case .pauseDetachedWorker(let pid, let birth, _):
            return .process(await controller.pauseTree(root: ProcessTarget(pid: pid, birth: birth)))
        }
    }

    private func serialized<T: Sendable>(_ operation: @escaping @MainActor () async -> T) async -> T {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            return await operation()
        }
        tail = Task { _ = await task.value }
        return await task.value
    }
}

// MARK: Opt-in AI Agent Thermal Guardrail Engine (pure hysteresis state machine)

public struct AgentGuardSettings: Equatable, Sendable {
    public var autoThrottleHotAgents: Bool
    public var autoPauseDetachedAgentWorkers: Bool
    /// Agent or worker names the guard never touches. Matches the displayed name exactly.
    public var exemptNames: Set<String>

    public init(
        autoThrottleHotAgents: Bool = false,
        autoPauseDetachedAgentWorkers: Bool = false,
        exemptNames: Set<String> = []
    ) {
        self.autoThrottleHotAgents = autoThrottleHotAgents
        self.autoPauseDetachedAgentWorkers = autoPauseDetachedAgentWorkers
        self.exemptNames = exemptNames
    }
}

public enum AgentGuardAction: Equatable, Sendable {
    case throttleAgent(agentID: String, name: String, control: ContributorControl)
    case restoreAutoThrottledAgents
    case pauseDetachedWorker(pid: Int32, birth: UInt64, name: String)
}

/// Evaluates opt-in thermal guardrails for AI agents with hysteresis to prevent rapid throttle flapping.
public struct AgentGuardEngine: Sendable {
    public static let hotThrottleDelaySeconds: TimeInterval = 60
    public static let coolRestoreTempC: Double = 65.0
    public static let coolRestoreDelaySeconds: TimeInterval = 30
    public static let orphanAutoPauseBurnSeconds: Double = 180
    public static let orphanPauseCooldownSeconds: TimeInterval = 600
    public static let agentThrottleCPU: Double = 15.0
    /// Wait before the guard repeats an action that macOS refused.
    public static let refusedRetrySeconds: TimeInterval = 60

    private var hotSince: Date?
    private var coolSince: Date?
    private var lastEvaluated: Date?
    public private(set) var autoThrottledAgentIDs: Set<String> = []
    private var pauseBlockedUntil: [Int32: Date] = [:]
    private var throttleBlockedUntil: [String: Date] = [:]
    /// Set while macOS still holds an automatic throttle that a restore could not lift.
    private var restoreRetryAt: Date?

    public init() {}

    /// Clears the heat timers after sleep. Throttle records stay, so a later cool-down still restores them.
    public mutating func resetTimers() {
        hotSince = nil
        coolSince = nil
        lastEvaluated = nil
    }

    /// Feeds back what macOS did, so a refused action stays pending and runs again later.
    public mutating func report(_ action: AgentGuardAction, result: GuardActionResult, at now: Date) {
        let retryAt = now.addingTimeInterval(Self.refusedRetrySeconds)
        switch (action, result) {
        case (_, .process(.changed)):
            break
        case (.throttleAgent(let agentID, _, _), .process):
            autoThrottledAgentIDs.remove(agentID)
            throttleBlockedUntil[agentID] = retryAt
        case (.pauseDetachedWorker(let pid, _, _), .process):
            pauseBlockedUntil[pid] = retryAt
        case (.restoreAutoThrottledAgents, .restored(_, let remaining)):
            restoreRetryAt = remaining > 0 ? retryAt : nil
        default:
            break
        }
    }

    /// True while `until` lies ahead by no more than `limit`. A clock that moved back ends the block.
    private static func isBlocked(until: Date, now: Date, limit: TimeInterval) -> Bool {
        now < until && until.timeIntervalSince(now) <= limit
    }

    public mutating func evaluate(
        observation: SampleObservation,
        settings: AgentGuardSettings
    ) -> [AgentGuardAction] {
        let snapshot = observation.snapshot
        let now = snapshot.date
        if let prev = lastEvaluated, now < prev || now.timeIntervalSince(prev) > 60 {
            hotSince = nil
            coolSince = nil
        }
        lastEvaluated = now
        let restoreIsDue = restoreRetryAt.map {
            !Self.isBlocked(until: $0, now: now, limit: Self.refusedRetrySeconds)
        } ?? !autoThrottledAgentIDs.isEmpty

        var actions: [AgentGuardAction] = []

        if !settings.autoThrottleHotAgents {
            hotSince = nil
            coolSince = nil
            if restoreIsDue {
                autoThrottledAgentIDs.removeAll()
                actions.append(.restoreAutoThrottledAgents)
            }
        } else {
            let status = ThermalAssessment.status(for: snapshot)
            let isPressureElevated = status == .warning || status == .critical
            let isHot = status == .hot
            let shouldThrottleNow: Bool
            if isPressureElevated {
                coolSince = nil
                if hotSince == nil { hotSince = now }
                shouldThrottleNow = true
            } else if isHot {
                coolSince = nil
                if hotSince == nil || now < hotSince! { hotSince = now }
                shouldThrottleNow = now.timeIntervalSince(hotSince!) >= Self.hotThrottleDelaySeconds
            } else {
                hotSince = nil
                shouldThrottleNow = false
            }

            if shouldThrottleNow {
                throttleBlockedUntil = throttleBlockedUntil.filter {
                    Self.isBlocked(until: $0.value, now: now, limit: Self.refusedRetrySeconds)
                }
                for agent in snapshot.agents
                where agent.effectiveCPU >= Self.agentThrottleCPU && !settings.exemptNames.contains(agent.name) {
                    let ctrl = observation.controls.agentControl(for: agent.id)
                    guard ctrl.isOwnUser, !ctrl.isSystem, !ctrl.isStopped else { continue }
                    guard !ctrl.rootPIDs.isEmpty || ctrl.primaryPID != nil else { continue }
                    if throttleBlockedUntil[agent.id] == nil, autoThrottledAgentIDs.insert(agent.id).inserted {
                        actions.append(.throttleAgent(agentID: agent.id, name: agent.name, control: ctrl))
                    }
                }
            } else if restoreIsDue {
                let isCoolEnough = snapshot.thermalState == .normal
                    && (snapshot.cpuTemperature.map { $0 < Self.coolRestoreTempC } ?? false)
                if isCoolEnough {
                    if coolSince == nil || now < coolSince! { coolSince = now }
                    if now.timeIntervalSince(coolSince!) >= Self.coolRestoreDelaySeconds {
                        autoThrottledAgentIDs.removeAll()
                        coolSince = nil
                        actions.append(.restoreAutoThrottledAgents)
                    }
                } else {
                    coolSince = nil
                }
            }
        }

        if settings.autoPauseDetachedAgentWorkers {
            pauseBlockedUntil = pauseBlockedUntil.filter {
                Self.isBlocked(until: $0.value, now: now, limit: Self.orphanPauseCooldownSeconds)
            }
            for orphan in snapshot.orphanedProcesses
            where orphan.burnSeconds >= Self.orphanAutoPauseBurnSeconds && !settings.exemptNames.contains(orphan.name) {
                let pCtrl = observation.controls.processControl(for: orphan.pid)
                guard pCtrl.isOwnUser, !pCtrl.isSystem, !pCtrl.isStopped, pCtrl.bsdBirth != 0 else { continue }
                if pauseBlockedUntil[orphan.pid] == nil {
                    pauseBlockedUntil[orphan.pid] = now.addingTimeInterval(Self.orphanPauseCooldownSeconds)
                    actions.append(.pauseDetachedWorker(pid: orphan.pid, birth: pCtrl.bsdBirth, name: orphan.name))
                }
            }
        }

        return actions
    }
}

// MARK: Guardrail activity log (session-only, never exported)

/// What the UI can run to reverse one automatic guard action.
public enum GuardUndo: Equatable, Sendable {
    case unthrottle(ContributorControl)
    case resume(ProcessTarget)
}

/// One automatic guard action: why it fired, what it touched, and how it ended.
public struct GuardEvent: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable {
        case throttled = "Throttled"
        case restored = "Restored"
        case paused = "Paused"
    }

    public let id: Int
    public let date: Date
    public let kind: Kind
    public let target: String
    public let pid: Int32?
    public let trigger: String
    public internal(set) var outcome: String
    public internal(set) var undo: GuardUndo?
    public internal(set) var undoneAt: Date?
    /// True when macOS refused the whole action.
    public let failed: Bool

    /// Names the real result, so a failed action does not read as a success.
    public var title: String {
        failed ? "Not \(kind.rawValue.lowercased())" : kind.rawValue
    }
}

/// Result of running one guard action.
public enum GuardActionResult: Equatable, Sendable {
    case process(PauseOutcome)
    /// `remaining` counts processes that macOS still holds on Efficiency cores.
    case restored(count: Int, remaining: Int = 0)
}

/// Bounded, newest-first log of automatic guard actions. `AgentGuard` owns one per session.
public struct GuardActivityLog: Equatable, Sendable {
    public static let capacity = 40
    public private(set) var events: [GuardEvent] = []
    private var nextID = 1

    public init() {}

    /// Records an executed action. The trigger text comes from the snapshot that fired it.
    /// A repeat of the same failure adds no event, so retries cannot flood the log.
    public mutating func record(
        _ action: AgentGuardAction,
        result: GuardActionResult,
        snapshot: Snapshot,
        settings: AgentGuardSettings
    ) {
        let kind: GuardEvent.Kind
        let target: String
        let pid: Int32?
        let trigger: String
        var undo: GuardUndo?
        switch action {
        case .throttleAgent(let agentID, let name, let control):
            kind = .throttled
            target = name
            pid = control.primaryPID
            trigger = Self.throttleTrigger(agentID: agentID, snapshot: snapshot)
            undo = .unthrottle(control)
        case .restoreAutoThrottledAgents:
            kind = .restored
            target = "All auto-throttled agents"
            pid = nil
            trigger = settings.autoThrottleHotAgents
                ? "Cooled below \(Int(AgentGuardEngine.coolRestoreTempC))°C for \(Int(AgentGuardEngine.coolRestoreDelaySeconds))s with normal heat pressure."
                : "Auto-throttle turned off."
            // A full restore makes earlier throttle undos moot.
            if case .restored(_, 0) = result {
                for index in events.indices where events[index].kind == .throttled && events[index].undoneAt == nil {
                    events[index].undo = nil
                }
            }
        case .pauseDetachedWorker(let workerPID, let birth, let name):
            kind = .paused
            target = name
            pid = workerPID
            let burn = snapshot.orphanedProcesses.first { $0.pid == workerPID }?.burnSeconds
            trigger = "Detached. Used \(Int(burn ?? AgentGuardEngine.orphanAutoPauseBurnSeconds))s of CPU (limit \(Int(AgentGuardEngine.orphanAutoPauseBurnSeconds))s)."
            undo = .resume(ProcessTarget(pid: workerPID, birth: birth))
        }
        let outcome: String
        var refused = false
        switch result {
        case .process(.changed(let count)):
            outcome = "Applied to \(count) process\(count == 1 ? "" : "es")."
        case .process(.alreadyExited):
            outcome = "Process already exited."
            undo = nil
        case .process(.failed):
            outcome = "No change. macOS refused."
            undo = nil
            refused = true
        case .restored(let count, let remaining):
            let restored = count > 0 ? "Restored \(count) process\(count == 1 ? "" : "es")." : nil
            let kept = remaining > 0
                ? "macOS refused \(remaining) process\(remaining == 1 ? "" : "es"). HeatWatch tries again."
                : nil
            let parts = [restored, kept].compactMap { $0 }
            outcome = parts.isEmpty ? "Nothing left to restore." : parts.joined(separator: " ")
            refused = count == 0 && remaining > 0
        }
        if refused,
           let last = events.first(where: { $0.kind == kind && $0.target == target && $0.pid == pid }),
           last.outcome == outcome {
            return
        }
        events.insert(
            GuardEvent(
                id: nextID, date: snapshot.date, kind: kind, target: target, pid: pid,
                trigger: trigger, outcome: outcome, undo: undo, undoneAt: nil, failed: refused
            ),
            at: 0
        )
        nextID += 1
        if events.count > Self.capacity { events.removeLast(events.count - Self.capacity) }
    }

    /// Marks an event as reversed by the user. Returns false if it had no pending undo.
    /// A failed undo stays pending, so the user can try again.
    @discardableResult
    public mutating func markUndone(id: Int, at date: Date, result: PauseOutcome) -> Bool {
        guard let index = events.firstIndex(where: { $0.id == id }), events[index].undo != nil else { return false }
        let failure = " Undo failed."
        if events[index].outcome.hasSuffix(failure) { events[index].outcome.removeLast(failure.count) }
        if result != .failed { events[index].undo = nil }
        switch result {
        case .changed:
            events[index].undoneAt = date
            events[index].outcome += " Undone by you."
        case .alreadyExited:
            events[index].outcome += " Undo skipped. Process already exited."
        case .failed:
            events[index].outcome += failure
        }
        return true
    }

    private static func throttleTrigger(agentID: String, snapshot: Snapshot) -> String {
        let agentCPU = snapshot.agents.first { $0.id == agentID }.map(\.effectiveCPU)
        let load = agentCPU.map { String(format: "Agent CPU %.0f%% of one core", $0) } ?? "Agent CPU above limit"
        let heat: String
        switch ThermalAssessment.status(for: snapshot) {
        case .warning, .critical:
            heat = "Heat pressure \(snapshot.thermalState.rawValue.lowercased())"
        default:
            let temp = snapshot.cpuTemperature.map { String(format: "%.0f°C", $0) } ?? "temperature unavailable"
            heat = "CPU hot for \(Int(AgentGuardEngine.hotThrottleDelaySeconds))s+ (\(temp))"
        }
        return "\(heat). \(load); limit \(Int(AgentGuardEngine.agentThrottleCPU))%."
    }
}
