import Foundation

// MARK: Pausable presentation timer (standalone locality, injectable clock/sleep seam)

public enum TimerHold: Hashable, Sendable {
    case hover
    case panelHidden
}

public protocol HoldTimerAdapter: Sendable {
    func nowSeconds() -> Double
    func sleep(seconds: Double) async
}

public struct LiveHoldTimerAdapter: HoldTimerAdapter {
    public init() {}
    public func nowSeconds() -> Double { MonotonicClock.nowSeconds() }
    public func sleep(seconds: Double) async {
        guard seconds.isFinite && seconds > 0 else { return }
        try? await Task.sleep(for: .seconds(min(86_400, seconds)))
    }
}

/// Presentation timer that pauses on overlapping holds (hover, hidden panel) and resumes from remaining time.
@MainActor
public final class HoldTimer {
    private let adapter: any HoldTimerAdapter
    private var holds: Set<TimerHold> = []
    private var remainingSeconds: Double = 0
    private var startedAtMonotonic: Double?
    private var task: Task<Void, Never>?
    private var onExpire: (() -> Void)?
    private var active = false

    public init(adapter: any HoldTimerAdapter = LiveHoldTimerAdapter()) {
        self.adapter = adapter
    }

    public var isRunning: Bool { active && holds.isEmpty }
    public var remaining: Double {
        guard active else { return 0 }
        if let start = startedAtMonotonic {
            return max(0, remainingSeconds - max(0, adapter.nowSeconds() - start))
        }
        return remainingSeconds
    }

    public func start(durationSeconds: Double, initialHolds: Set<TimerHold> = [], onExpire: @escaping () -> Void) {
        cancel()
        self.remainingSeconds = durationSeconds.isFinite ? min(86_400, max(0.05, durationSeconds)) : 0.05
        self.holds = initialHolds
        self.onExpire = onExpire
        self.active = true
        if holds.isEmpty {
            schedule()
        }
    }

    public func hold(_ reason: TimerHold) {
        guard holds.insert(reason).inserted else { return }
        if active && holds.count == 1 {
            pause()
        }
    }

    public func release(_ reason: TimerHold) {
        guard holds.remove(reason) != nil else { return }
        if active && holds.isEmpty {
            schedule()
        }
    }

    public func cancel() {
        task?.cancel()
        task = nil
        startedAtMonotonic = nil
        onExpire = nil
        active = false
        remainingSeconds = 0
    }

    private func pause() {
        task?.cancel()
        task = nil
        if let start = startedAtMonotonic {
            let elapsed = adapter.nowSeconds() - start
            remainingSeconds = max(0.05, remainingSeconds - max(0, elapsed))
            startedAtMonotonic = nil
        }
    }

    private func schedule() {
        task?.cancel()
        guard active else { return }
        let wait = remainingSeconds
        startedAtMonotonic = adapter.nowSeconds()
        let timerAdapter = adapter
        task = Task { @MainActor [weak self] in
            await timerAdapter.sleep(seconds: wait)
            guard let self, !Task.isCancelled, self.active, self.holds.isEmpty else { return }
            let callback = self.onExpire
            self.cancel()
            callback?()
        }
    }
}

// MARK: Pure thermal alert engine (zero Bundle.main or UNUserNotificationCenter coupling)

public enum ThermalAlertActionKind: String, Equatable, Sendable {
    case pressure
    case sustainedHot
    case orphan
    case agentHot
}

public struct ThermalAlert: Equatable, Sendable {
    public let category: String
    public let title: String
    public let body: String
    public let actionKind: ThermalAlertActionKind
    public let targetPID: Int32?
    public let targetBirth: UInt64
    public let targetName: String?

    public init(
        category: String,
        title: String,
        body: String,
        actionKind: ThermalAlertActionKind = .pressure,
        targetPID: Int32? = nil,
        targetBirth: UInt64 = 0,
        targetName: String? = nil
    ) {
        self.category = category
        self.title = title
        self.body = body
        self.actionKind = actionKind
        self.targetPID = targetPID
        self.targetBirth = targetBirth
        self.targetName = targetName
    }
}

/// Evaluates sustained heat, macOS pressure, and long-running detached orphans with cooldown deduplication.
public struct ThermalAlertEngine: Sendable {
    public let cooldownSeconds: TimeInterval
    private var hotSince: Date?
    private var lastEvaluated: Date?
    private var lastAlertDate: [String: Date] = [:]

    public init(cooldownSeconds: TimeInterval = 600) {
        self.cooldownSeconds = cooldownSeconds
    }

    public var trackedAlertCount: Int { lastAlertDate.count }

    public mutating func reset() {
        hotSince = nil
        lastEvaluated = nil
    }

    public mutating func evaluate(
        observation: SampleObservation,
        enabled: Bool,
        unit: TemperatureUnit
    ) -> [ThermalAlert] {
        guard enabled else {
            reset()
            return []
        }
        let snapshot = observation.snapshot
        let status = ThermalAssessment.status(for: snapshot)
        let now = snapshot.date
        if !lastAlertDate.isEmpty {
            lastAlertDate = lastAlertDate.filter { now.timeIntervalSince($0.value) < cooldownSeconds && now >= $0.value }
        }
        if let prev = lastEvaluated, now < prev || now.timeIntervalSince(prev) > 60 {
            hotSince = nil
        }
        lastEvaluated = now

        var emitted: [ThermalAlert] = []
        if status == .critical || status == .warning {
            hotSince = nil
            let temp = snapshot.cpuTemperature.map { unit.format($0, decimals: 0, includeUnit: true) } ?? "unavailable"
            let hotTarget = topActionableTarget(observation)
            if let alert = makeAlert(
                category: status == .critical ? "pressure_critical" : "pressure",
                title: status == .critical ? "Critical heat pressure" : "Elevated heat pressure",
                body: "CPU \(temp). \(topHint(observation))",
                now: now,
                actionKind: .pressure,
                targetPID: hotTarget?.pid,
                targetBirth: hotTarget?.birth ?? 0,
                targetName: hotTarget?.name
            ) {
                emitted.append(alert)
            }
            return emitted
        }

        if status == .hot {
            if hotSince == nil || now < hotSince! { hotSince = now }
            if let start = hotSince, now.timeIntervalSince(start) >= 120 {
                let temp = snapshot.cpuTemperature.map { unit.format($0, decimals: 0, includeUnit: true) } ?? ""
                let hotTarget = topActionableTarget(observation)
                if let alert = makeAlert(
                    category: "sustained_hot",
                    title: "CPU still hot",
                    body: "\(temp) after 2+ minutes. \(topHint(observation))",
                    now: now,
                    actionKind: hotTarget?.isAgent == true ? .agentHot : .sustainedHot,
                    targetPID: hotTarget?.pid,
                    targetBirth: hotTarget?.birth ?? 0,
                    targetName: hotTarget?.name
                ) {
                    emitted.append(alert)
                }
            }
        } else {
            hotSince = nil
        }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        for orphan in snapshot.orphanedProcesses where orphan.burnSeconds.isFinite && orphan.burnSeconds >= 300 {
            let pCtrl = observation.controls.processControl(for: orphan.pid)
            guard !pCtrl.isStopped else { continue }
            let mins = max(1, ThermalAssessment.safeInt(orphan.burnSeconds / 60) ?? Int.max)
            let cpuPct = orphan.cpu.isFinite ? Int(max(0, min(100_000, orphan.cpu)).rounded()) : 0
            let actionable = pCtrl.isOwnUser && !pCtrl.isSystem
                && pCtrl.bsdBirth != 0 && orphan.pid > 1 && orphan.pid != selfPID
            if let alert = makeAlert(
                category: "orphan_\(orphan.pid)",
                title: "Detached process using CPU",
                body: "\(orphan.name) (PID \(orphan.pid)): \(cpuPct)% CPU, busy ~\(mins)m.",
                now: now,
                actionKind: .orphan,
                targetPID: actionable ? orphan.pid : nil,
                targetBirth: actionable ? pCtrl.bsdBirth : 0,
                targetName: orphan.name
            ) {
                emitted.append(alert)
                break
            }
        }

        return emitted
    }

    private func topActionableTarget(_ observation: SampleObservation) -> (pid: Int32, birth: UInt64, name: String, isAgent: Bool)? {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let snapshot = observation.snapshot
        if let agent = snapshot.agents.first(where: { $0.effectiveCPU >= ThermalAssessment.notableCPU }) {
            let ctrl = observation.controls.agentControl(for: agent.id)
            if let pid = ctrl.primaryPID, pid > 1, pid != selfPID,
               ctrl.isOwnUser, !ctrl.isSystem, !ctrl.isStopped, ctrl.primaryBSDBirth != 0 {
                return (pid, ctrl.primaryBSDBirth, agent.name, true)
            }
        }
        for (top, ctrl) in observation.controlledContributors {
            if let pid = ctrl.primaryPID, pid > 1, pid != selfPID,
               ctrl.primaryBSDBirth != 0, ctrl.isOwnUser, !ctrl.isSystem, !ctrl.isStopped,
               top.averageCPU >= ThermalAssessment.notableCPU {
                return (pid, ctrl.primaryBSDBirth, top.name, false)
            }
        }
        return nil
    }

    private func topHint(_ observation: SampleObservation) -> String {
        guard let top = observation.controlledContributors.first(where: {
            !$0.control.isSystem && $0.contributor.averageCPU.isFinite
                && $0.contributor.averageCPU >= ThermalAssessment.notableCPU
        })?.contributor else {
            return "Open HeatWatch for details."
        }
        let avgPct = ThermalAssessment.safeInt(top.averageCPU) ?? Int.max
        return "Likely contributor: \(top.name) (\(avgPct)% avg)."
    }

    private mutating func makeAlert(
        category: String,
        title: String,
        body: String,
        now: Date,
        actionKind: ThermalAlertActionKind = .pressure,
        targetPID: Int32? = nil,
        targetBirth: UInt64 = 0,
        targetName: String? = nil
    ) -> ThermalAlert? {
        lastAlertDate = lastAlertDate.filter { now.timeIntervalSince($0.value) < cooldownSeconds && now >= $0.value }
        if let last = lastAlertDate[category], now.timeIntervalSince(last) < cooldownSeconds {
            return nil
        }
        lastAlertDate[category] = now
        return ThermalAlert(
            category: category,
            title: title,
            body: body,
            actionKind: actionKind,
            targetPID: targetPID,
            targetBirth: targetBirth,
            targetName: targetName
        )
    }
}

// MARK: Deep MonitorCore state machine (sleep/wake fencing, coalescing, history, hidden-UI deferral)

public struct SampleCompletionResult: Equatable, Sendable {
    public let accepted: Bool
    public let shouldResample: Bool
    public let shouldPublishUI: Bool
    public let alerts: [ThermalAlert]
    public let nextInterval: TimeInterval

    public init(
        accepted: Bool,
        shouldResample: Bool,
        shouldPublishUI: Bool,
        alerts: [ThermalAlert],
        nextInterval: TimeInterval
    ) {
        self.accepted = accepted
        self.shouldResample = shouldResample
        self.shouldPublishUI = shouldPublishUI
        self.alerts = alerts
        self.nextInterval = nextInterval
    }
}

/// Pure stateful monitoring core owning sleep/wake generation fencing, in-flight coalescing,
/// 60-minute history retention, hidden-panel render deferral, and alert evaluation.
public struct MonitorCore: Sendable {
    public private(set) var latestObservation: SampleObservation?
    public private(set) var latestHistory: [HistoryPoint] = []
    public private(set) var hasPublishedInitial = false
    public private(set) var panelVisible = false
    public private(set) var sleeping = false
    public private(set) var inFlight = false
    public private(set) var pendingRefresh = false
    public private(set) var generation = 0
    public private(set) var alertEngine = ThermalAlertEngine()

    public init() {}

    /// Returns the generation to sample if a sample should start now, or nil if sleeping or coalesced.
    public mutating func beginRefresh() -> Int? {
        guard !sleeping else { return nil }
        guard !inFlight else {
            pendingRefresh = true
            return nil
        }
        inFlight = true
        pendingRefresh = false
        return generation
    }

    public mutating func completeSample(
        _ observation: SampleObservation,
        forGeneration expectedGeneration: Int,
        profile: SamplingProfile,
        alertsEnabled: Bool,
        unit: TemperatureUnit
    ) -> SampleCompletionResult {
        inFlight = false
        guard !sleeping else {
            return SampleCompletionResult(
                accepted: false, shouldResample: false, shouldPublishUI: false,
                alerts: [], nextInterval: desiredInterval(profile: profile)
            )
        }
        guard generation == expectedGeneration else {
            pendingRefresh = false
            return SampleCompletionResult(
                accepted: false, shouldResample: true, shouldPublishUI: false,
                alerts: [], nextInterval: desiredInterval(profile: profile)
            )
        }

        let snapshot = observation.snapshot
        if let last = latestHistory.last {
            let delta = snapshot.date.timeIntervalSince(last.date)
            if delta > 90 || delta < -5 {
                latestHistory.removeAll()
            }
        }
        latestObservation = observation
        let point = HistoryPoint(
            date: snapshot.date,
            cpu: snapshot.cpuTemperature,
            gpu: snapshot.gpuTemperature,
            powerWatts: snapshot.systemPowerWatts,
            likelyContributors: Self.historyContributors(from: observation),
            thermalState: snapshot.thermalState,
            memoryPressure: snapshot.memoryPressure,
            swapUsedBytes: snapshot.memory.swapUsedBytes
        )
        if let last = latestHistory.last, last.date == snapshot.date {
            latestHistory[latestHistory.count - 1] = point
        } else {
            latestHistory.append(point)
        }
        latestHistory.removeAll { snapshot.date.timeIntervalSince($0.date) > 3600 }
        if latestHistory.count > 1801 {
            latestHistory.removeFirst(latestHistory.count - 1801)
        }

        let alerts = alertEngine.evaluate(observation: observation, enabled: alertsEnabled, unit: unit)
        let shouldPublish = panelVisible || !hasPublishedInitial
        if shouldPublish { hasPublishedInitial = true }

        let shouldResample = pendingRefresh
        pendingRefresh = false
        return SampleCompletionResult(
            accepted: true,
            shouldResample: shouldResample,
            shouldPublishUI: shouldPublish,
            alerts: alerts,
            nextInterval: desiredInterval(profile: profile)
        )
    }

    /// Returns true if the caller should flush `latestObservation`/`latestHistory` to UI and trigger a refresh.
    public mutating func setPanelVisible(_ visible: Bool) -> Bool {
        guard panelVisible != visible else { return false }
        panelVisible = visible
        if visible && latestObservation != nil {
            hasPublishedInitial = true
        }
        return visible
    }

    public mutating func handleWillSleep() {
        sleeping = true
        pendingRefresh = false
        generation += 1
        alertEngine.reset()
    }

    public mutating func handleDidWake() {
        sleeping = false
        pendingRefresh = false
        generation += 1
        latestObservation = nil
        latestHistory.removeAll()
        hasPublishedInitial = false
        alertEngine.reset()
    }

    public func desiredInterval(profile: SamplingProfile) -> TimeInterval {
        let status: HeatStatus
        let warmingUp: Bool
        if let snap = latestObservation?.snapshot {
            status = ThermalAssessment.status(for: snap)
            warmingUp = snap.isWarmingUp
        } else {
            status = .unavailable
            warmingUp = true
        }
        return profile.interval(panelVisible: panelVisible, status: status, warmingUp: warmingUp)
    }

    /// Captures up to three instantaneous likely contributors for chart spike inspection (UI-only).
    private static func historyContributors(from observation: SampleObservation) -> [HistoryContributor] {
        let active = observation.controlledContributors
            .filter { $0.contributor.cpu >= 5.0 }
            .sorted { $0.contributor.cpu > $1.contributor.cpu }
        let activeUser = active.filter { !$0.control.isSystem }
        return (activeUser.isEmpty ? active : activeUser).prefix(3).map {
            HistoryContributor(name: $0.contributor.name, cpu: $0.contributor.cpu)
        }
    }
}
