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
        try? await Task.sleep(for: .seconds(seconds))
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
        self.remainingSeconds = max(0.05, durationSeconds)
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

public struct ThermalAlert: Equatable, Sendable {
    public let category: String
    public let title: String
    public let body: String

    public init(category: String, title: String, body: String) {
        self.category = category
        self.title = title
        self.body = body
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
        if let prev = lastEvaluated, now < prev || now.timeIntervalSince(prev) > 60 {
            hotSince = nil
        }
        lastEvaluated = now

        var emitted: [ThermalAlert] = []
        if status == .critical || status == .warning {
            let temp = snapshot.cpuTemperature.map { unit.format($0, decimals: 0, includeUnit: true) } ?? "unavailable"
            if let alert = makeAlert(
                category: "pressure",
                title: status == .critical ? "Critical Heat Pressure" : "Elevated Heat Pressure",
                body: "macOS reports \(snapshot.thermalState.rawValue.lowercased()) heat pressure (CPU \(temp)). \(topHint(observation))",
                now: now
            ) {
                emitted.append(alert)
            }
            return emitted
        }

        if status == .hot {
            if hotSince == nil || now < hotSince! { hotSince = now }
            if let start = hotSince, now.timeIntervalSince(start) >= 120 {
                let temp = snapshot.cpuTemperature.map { unit.format($0, decimals: 0, includeUnit: true) } ?? ""
                if let alert = makeAlert(
                    category: "sustained_hot",
                    title: "Sustained High CPU Temperature",
                    body: "CPU has stayed hot (\(temp)) for over 2 minutes. \(topHint(observation))",
                    now: now
                ) {
                    emitted.append(alert)
                }
            }
        } else {
            hotSince = nil
        }

        if let orphan = snapshot.orphanedProcesses.first, orphan.burnSeconds >= 300 {
            let mins = max(1, Int((orphan.burnSeconds / 60).rounded()))
            if let alert = makeAlert(
                category: "orphan_\(orphan.pid)",
                title: "Background Process Burning CPU",
                body: "\(orphan.name) (PID \(orphan.pid)) has used \(Int(orphan.cpu.rounded()))% CPU for ~\(mins)m while detached.",
                now: now
            ) {
                emitted.append(alert)
            }
        }

        return emitted
    }

    private func topHint(_ observation: SampleObservation) -> String {
        let snapshot = observation.snapshot
        let useTrees = !snapshot.treeContributors.isEmpty
        let list = ThermalAssessment.preferredContributors(in: snapshot)
        guard let top = list.first(where: {
            !observation.controls.contributorControl(for: $0.id, treeMode: useTrees).isSystem && $0.averageCPU >= 20
        }) else {
            return "Open HeatWatch to inspect."
        }
        return "Likely contributor: \(top.name) (\(Int(top.averageCPU.rounded()))% avg)."
    }

    private mutating func makeAlert(category: String, title: String, body: String, now: Date) -> ThermalAlert? {
        lastAlertDate = lastAlertDate.filter { now.timeIntervalSince($0.value) < cooldownSeconds && now >= $0.value }
        if let last = lastAlertDate[category], now.timeIntervalSince(last) < cooldownSeconds {
            return nil
        }
        lastAlertDate[category] = now
        return ThermalAlert(category: category, title: title, body: body)
    }
}

// MARK: Deep MonitorCore state machine (sleep/wake fencing, coalescing, history, hidden-UI deferral)

public struct SampleCompletionResult: Equatable, Sendable {
    public let accepted: Bool
    public let shouldResample: Bool
    public let shouldPublishUI: Bool
    public let alerts: [ThermalAlert]
    public let nextInterval: TimeInterval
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
        latestHistory.append(HistoryPoint(date: snapshot.date, cpu: snapshot.cpuTemperature, gpu: snapshot.gpuTemperature))
        latestHistory.removeAll { snapshot.date.timeIntervalSince($0.date) > 3600 }
        if latestHistory.count > 721 {
            latestHistory.removeFirst(latestHistory.count - 721)
        }

        let alerts = alertEngine.evaluate(observation: observation, enabled: alertsEnabled, unit: unit)
        let shouldPublish = panelVisible || !hasPublishedInitial
        if shouldPublish { hasPublishedInitial = true }

        let shouldResample = pendingRefresh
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
            warmingUp = snap.evidenceSeconds < 14.5
        } else {
            status = .unavailable
            warmingUp = true
        }
        return profile.interval(panelVisible: panelVisible, status: status, warmingUp: warmingUp)
    }
}
