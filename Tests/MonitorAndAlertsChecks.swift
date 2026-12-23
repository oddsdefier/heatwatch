import Foundation
import HeatWatchCore

private final class FakeHoldTimerAdapter: HoldTimerAdapter, @unchecked Sendable {
    private let lock = NSLock()
    var now: Double = 100.0
    var scheduledSleeps: [Double] = []
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func nowSeconds() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return now
    }

    func sleep(seconds: Double) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            scheduledSleeps.append(seconds)
            continuations.append(continuation)
            lock.unlock()
        }
    }

    var sleepCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return scheduledSleeps.count
    }

    func advance(by delta: Double) {
        lock.lock()
        now += delta
        lock.unlock()
    }

    func fireNextSleep() {
        lock.lock()
        let next = continuations.isEmpty ? nil : continuations.removeFirst()
        lock.unlock()
        next?.resume()
    }

    func drainAllSleeps() {
        lock.lock()
        let all = continuations
        continuations.removeAll()
        lock.unlock()
        for c in all { c.resume() }
    }
}

enum MonitorAndAlertsChecks {
    static func run() async {
        checkMonitorCore()
        checkThermalAlertEngine()
        await checkHoldTimer()
        print("Passed MonitorCore, ThermalAlertEngine, and HoldTimer checks.")
    }

    private static func makeObservation(
        date: Date,
        cpu: Double? = 45,
        thermal: ThermalPressure = .normal,
        evidenceSeconds: Double = 30,
        orphans: [ProcessReading] = [],
        memoryPressure: MemoryPressure = .normal,
        memory: MemoryStats = .unavailable
    ) -> SampleObservation {
        let editor = Contributor(id: "Editor", name: "Editor", cpu: 40, averageCPU: 40, processCount: 2)
        let snap = Snapshot(
            date: date, chip: "Apple M4", sensors: [], cpuTemperature: cpu, cpuPeak: cpu,
            gpuTemperature: 40, batteryTemperature: 32, fanRPM: 0, fanCount: 1,
            gpuUsage: 10, charging: false, systemPowerWatts: 10, memoryPressure: memoryPressure,
            memory: memory, cpuCores: 10, thermalState: thermal, contributors: [editor], treeContributors: [editor],
            processes: orphans, orphanedProcesses: orphans, observedProcesses: 10,
            sampleSeconds: 5, evidenceSeconds: evidenceSeconds, explanation: "OK", notice: nil
        )
        let controls = ControlIndex(
            byApp: ["Editor": ContributorControl(applicationPaths: ["/Applications/Editor.app"], isOwnUser: true)],
            byTreeApp: ["Editor": ContributorControl(applicationPaths: ["/Applications/Editor.app"], isOwnUser: true)],
            byPID: [:]
        )
        return SampleObservation(snapshot: snap, controls: controls)
    }

    private static func checkMonitorCore() {
        var core = MonitorCore()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. In-flight coalescing.
        let gen0 = core.beginRefresh()
        precondition(gen0 == 0 && core.inFlight)
        precondition(core.beginRefresh() == nil && core.pendingRefresh, "Second refresh while in-flight must coalesce")

        // First completion publishes initial UI even when panel is closed, and requests resample for coalesced refresh.
        let first = core.completeSample(
            makeObservation(date: t0, cpu: 44), forGeneration: 0,
            profile: .smart, alertsEnabled: false, unit: .celsius
        )
        precondition(first.accepted && first.shouldPublishUI && first.shouldResample && first.nextInterval == 10)

        // 2. Subsequent hidden-panel sample defers SwiftUI publishing.
        let gen1 = core.beginRefresh()!
        let second = core.completeSample(
            makeObservation(date: t0.addingTimeInterval(10), cpu: 45), forGeneration: gen1,
            profile: .smart, alertsEnabled: false, unit: .celsius
        )
        precondition(second.accepted && !second.shouldPublishUI && !second.shouldResample)

        // Opening panel flushes latest data and switches Smart interval to 5s.
        precondition(core.setPanelVisible(true))
        precondition(core.desiredInterval(profile: .smart) == 5)

        // 3. Minor backward NTP step (-3s) preserves history; large step (-10s) clears it.
        let gen2 = core.beginRefresh()!
        _ = core.completeSample(
            makeObservation(date: t0.addingTimeInterval(7), cpu: 46), forGeneration: gen2,
            profile: .smart, alertsEnabled: false, unit: .celsius
        )
        precondition(core.latestHistory.count == 3, "Minor -3s NTP step must not wipe history")
        let gen3 = core.beginRefresh()!
        _ = core.completeSample(
            makeObservation(
                date: t0.addingTimeInterval(-5), cpu: 46, thermal: .warm,
                memoryPressure: .warning, memory: MemoryStats(swapUsedBytes: 4_800_000_000)
            ), forGeneration: gen3,
            profile: .smart, alertsEnabled: false, unit: .celsius
        )
        precondition(core.latestHistory.count == 1, "Large backward clock jump must reset history")
        precondition(core.latestHistory[0].likelyContributors.first?.name == "Editor"
                     && core.latestHistory[0].likelyContributors.first?.cpu == 40
                     && core.latestHistory[0].powerWatts == 10,
                     "HistoryPoint must capture instantaneous likely contributors and watts for spike inspection")
        precondition(core.latestHistory[0].thermalState == .warm
                     && core.latestHistory[0].memoryPressure == .warning
                     && core.latestHistory[0].swapUsedBytes == 4_800_000_000,
                     "HistoryPoint must capture heat and memory events so contributors link to them")

        // 4. Sleep/wake generation fence drops stale pre-sleep result and triggers fresh sample.
        let preSleepGen = core.beginRefresh()!
        core.handleWillSleep()
        precondition(core.beginRefresh() == nil, "Must not refresh while sleeping")
        core.handleDidWake()
        precondition(core.latestObservation == nil && core.latestHistory.isEmpty)
        let stale = core.completeSample(
            makeObservation(date: t0.addingTimeInterval(20), cpu: 88), forGeneration: preSleepGen,
            profile: .smart, alertsEnabled: false, unit: .celsius
        )
        precondition(!stale.accepted && stale.shouldResample && core.latestObservation == nil)
    }

    private static func checkThermalAlertEngine() {
        var engine = ThermalAlertEngine(cooldownSeconds: 600)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Disabled produces zero alerts.
        precondition(engine.evaluate(observation: makeObservation(date: t0, cpu: 95, thermal: .critical),
                                     enabled: false, unit: .celsius).isEmpty)

        // Sustained hot requires >= 120s continuously hot.
        precondition(engine.evaluate(observation: makeObservation(date: t0, cpu: 85),
                                     enabled: true, unit: .celsius).isEmpty)
        precondition(engine.evaluate(observation: makeObservation(date: t0.addingTimeInterval(60), cpu: 85),
                                     enabled: true, unit: .celsius).isEmpty)
        let hotAlerts = engine.evaluate(observation: makeObservation(date: t0.addingTimeInterval(120), cpu: 86),
                                        enabled: true, unit: .celsius)
        precondition(hotAlerts.count == 1 && hotAlerts[0].category == "sustained_hot")

        // Cooldown deduplicates repeated hot alerts within 600s.
        precondition(engine.evaluate(observation: makeObservation(date: t0.addingTimeInterval(150), cpu: 88),
                                     enabled: true, unit: .celsius).isEmpty)

        // Elevated pressure fires immediately with Fahrenheit formatting when requested.
        let pressureAlerts = engine.evaluate(observation: makeObservation(date: t0.addingTimeInterval(160), cpu: 50, thermal: .high),
                                             enabled: true, unit: .fahrenheit)
        precondition(pressureAlerts.count == 1 && pressureAlerts[0].category == "pressure" && pressureAlerts[0].body.contains("122°F"))

        // Detached orphan burning >= 300s triggers alert, and expired keys prune after 600s.
        let orphan = ProcessReading(pid: 4321, name: "node", app: "node", cpu: 90, burnSeconds: 320, isOrphaned: true)
        let orphanAlerts = engine.evaluate(observation: makeObservation(date: t0.addingTimeInterval(900), cpu: 55, orphans: [orphan]),
                                           enabled: true, unit: .celsius)
        precondition(orphanAlerts.count == 1 && orphanAlerts[0].category == "orphan_4321")
        precondition(engine.trackedAlertCount == 1, "Expired pressure/hot cooldown keys must prune after 600s")
    }

    /// A new task starts at an unknown time, so wait for its effect. The next check reports a timeout.
    @MainActor
    private static func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    @MainActor
    private static func checkHoldTimer() async {
        let adapter = FakeHoldTimerAdapter()
        let timer = HoldTimer(adapter: adapter)
        var expired = 0

        timer.start(durationSeconds: 4.0) { expired += 1 }
        await waitUntil { adapter.sleepCount == 1 }
        precondition(timer.isRunning && adapter.scheduledSleeps == [4.0])

        // Advance 1.5s, then overlap .hover and .panelHidden holds -> elapsed must be subtracted ONCE (2.5s left).
        adapter.advance(by: 1.5)
        timer.hold(.hover)
        precondition(!timer.isRunning && abs(timer.remaining - 2.5) < 0.001)
        adapter.advance(by: 5.0)
        timer.hold(.panelHidden)
        precondition(abs(timer.remaining - 2.5) < 0.001, "Overlapping second hold must not subtract elapsed time twice")

        // Releasing only one hold stays paused.
        timer.release(.hover)
        precondition(!timer.isRunning && adapter.scheduledSleeps.count == 1)

        // Releasing final hold resumes with exact 2.5s remaining (not restarting at 4.0s).
        timer.release(.panelHidden)
        await waitUntil { adapter.sleepCount == 2 }
        precondition(timer.isRunning && adapter.scheduledSleeps.count == 2 && abs(adapter.scheduledSleeps[1] - 2.5) < 0.001)

        // First cancelled sleep does NOT expire; second resumed sleep fires expiration.
        adapter.fireNextSleep()
        await Task.yield()
        precondition(expired == 0)
        adapter.fireNextSleep()
        await waitUntil { expired == 1 }
        precondition(expired == 1 && !timer.isRunning)
        adapter.drainAllSleeps()
    }
}
