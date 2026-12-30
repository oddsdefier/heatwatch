import Foundation
import HeatWatchCore

/// Drives AgentGuard through its public interface with a fake process adapter that can refuse calls.
@MainActor
enum AgentGuardChecks {
    static func run() async {
        await checkRefusedThrottleRetries()
        await checkRefusedPauseRetries()
        await checkRefusedRestoreRetries()
        await checkSleepKeepsRestoreDebt()
        await checkTurningOffRestoresOnce()
        await checkFailedUndoCanRepeat()
        await checkManualUndoAndAlreadyExitedAndPIDReuse()
        await checkShutdown()
    }

    private static let on = AgentGuardSettings(autoThrottleHotAgents: true, autoPauseDetachedAgentWorkers: true)
    private static let off = AgentGuardSettings()

    private static func makeAdapter() -> ThrottleFakeAdapter {
        ThrottleFakeAdapter([
            ProcessTreeNode(pid: 200, ppid: 1, pgid: 200, birth: 20),
            ProcessTreeNode(pid: 201, ppid: 200, pgid: 200, birth: 21),
            ProcessTreeNode(pid: 901, ppid: 1, pgid: 901, birth: 91)
        ])
    }

    private static func sample(
        _ offset: TimeInterval, pressure: ThermalPressure = .normal, temp: Double = 50, orphan: Bool = false
    ) -> SampleObservation {
        let orphans = orphan
            ? [ProcessReading(pid: 901, name: "node", app: "node", cpu: 90, burnSeconds: 200, isOrphaned: true)]
            : []
        let snapshot = Snapshot(
            date: Date(timeIntervalSince1970: 1_700_000_000 + offset), chip: "Apple M4", sensors: [],
            cpuTemperature: temp, cpuPeak: temp, gpuTemperature: 45, batteryTemperature: 32,
            fanRPM: nil, fanCount: 0, gpuUsage: 5, charging: false, systemPowerWatts: 12, memoryPressure: .normal,
            cpuCores: 10, performanceCores: 4, efficiencyCores: 6, thermalState: pressure,
            contributors: [], treeContributors: [],
            agents: [AgentContributor(
                id: "claude-code", name: "Claude Code", kind: .codingAgent,
                cpu: 180, averageCPU: 170, processCount: 2, memoryMB: 600, burnSeconds: 90
            )],
            processes: [], orphanedProcesses: orphans, observedProcesses: 10,
            sampleSeconds: 5, evidenceSeconds: 30, explanation: "", notice: nil
        )
        return SampleObservation(snapshot: snapshot, controls: ControlIndex(
            byApp: [:], byTreeApp: [:],
            byAgent: ["claude-code": ContributorControl(primaryPID: 200, primaryBSDBirth: 20, rootPIDs: [200], isOwnUser: true)],
            byPID: [901: ProcessControl(ppid: 1, bsdBirth: 91, isOwnUser: true)]
        ))
    }

    private static func checkRefusedThrottleRetries() async {
        let adapter = makeAdapter()
        let controller = ProcessController(adapter: adapter)
        let sut = AgentGuard(controller: controller)
        adapter.refusedThrottles = [true]
        _ = await sut.respond(to: sample(0, pressure: .high), settings: on)
        precondition(sut.log.events.map(\.outcome) == ["No change. macOS refused."])
        precondition(sut.log.events.first?.title == "Not throttled", "A failed action must not read as a success")
        adapter.refusedThrottles = []
        _ = await sut.respond(to: sample(30, pressure: .high), settings: on)
        precondition(sut.log.events.count == 1, "The guard must wait before it retries")
        adapter.refusedThrottles = [true]
        _ = await sut.respond(to: sample(61, pressure: .high), settings: on)
        precondition(sut.log.events.count == 1, "The same refusal must not fill the log")
        adapter.refusedThrottles = []
        _ = await sut.respond(to: sample(122, pressure: .high), settings: on)
        precondition(sut.log.events.first?.outcome == "Applied to 2 processes.", "A refused throttle must run again")
        precondition(sut.log.events.first?.title == "Throttled")
        let throttled = await controller.throttledPIDs()
        precondition(throttled == [200, 201])
    }

    private static func checkRefusedPauseRetries() async {
        let adapter = makeAdapter()
        let sut = AgentGuard(controller: ProcessController(adapter: adapter))
        adapter.refusesSignals = true
        let refused = await sut.respond(to: sample(0, orphan: true), settings: on)
        precondition(refused.isEmpty, "A refused pause must not claim success")
        adapter.refusesSignals = false
        let early = await sut.respond(to: sample(30, orphan: true), settings: on)
        precondition(early.isEmpty)
        let retried = await sut.respond(to: sample(61, orphan: true), settings: on)
        precondition(retried.first?.targetPID == 901, "A refused pause must run again after 60 s, not 10 min")
        let cooldown = await sut.respond(to: sample(200, orphan: true), settings: on)
        precondition(cooldown.isEmpty, "A pause that worked keeps the long cooldown")
    }

    private static func checkRefusedRestoreRetries() async {
        let adapter = makeAdapter()
        let controller = ProcessController(adapter: adapter)
        let sut = AgentGuard(controller: controller)
        _ = await sut.respond(to: sample(0, pressure: .high), settings: on)
        adapter.refusedThrottles = [false]
        _ = await sut.respond(to: sample(10), settings: on)
        _ = await sut.respond(to: sample(40), settings: on)
        precondition(sut.log.events[0].outcome == "macOS refused 2 processes. HeatWatch tries again.")
        precondition(sut.log.events[0].title == "Not restored")
        precondition(sut.log.events[1].undo != nil, "A refused restore must keep the throttle undo")
        adapter.refusedThrottles = []
        for offset in stride(from: 50.0, through: 140.0, by: 10) {
            _ = await sut.respond(to: sample(offset), settings: on)
        }
        precondition(sut.log.events[0].outcome == "Restored 2 processes.")
        precondition(sut.log.events.count == 3, "One throttle, one refusal, one restore")
        let left = await controller.throttledPIDs()
        precondition(left.isEmpty)
    }

    private static func checkSleepKeepsRestoreDebt() async {
        let controller = ProcessController(adapter: makeAdapter())
        let sut = AgentGuard(controller: controller)
        _ = await sut.respond(to: sample(0, pressure: .high), settings: on)
        sut.handleWake()
        _ = await sut.respond(to: sample(4000), settings: on)
        _ = await sut.respond(to: sample(4030), settings: on)
        let left = await controller.throttledPIDs()
        precondition(left.isEmpty, "Sleep must not strand an agent on Efficiency cores")
    }

    private static func checkTurningOffRestoresOnce() async {
        let controller = ProcessController(adapter: makeAdapter())
        let sut = AgentGuard(controller: controller)
        _ = await sut.respond(to: sample(0, pressure: .high), settings: on)
        _ = await sut.respond(to: sample(5, pressure: .high), settings: off)
        _ = await sut.respond(to: sample(10, pressure: .high), settings: off)
        precondition(sut.log.events.map(\.kind) == [.restored, .throttled])
        precondition(sut.log.events[0].trigger == "Auto-throttle turned off.")
        let left = await controller.throttledPIDs()
        precondition(left.isEmpty)
    }

    private static func checkFailedUndoCanRepeat() async {
        let adapter = makeAdapter()
        let controller = ProcessController(adapter: adapter)
        let sut = AgentGuard(controller: controller)
        _ = await sut.respond(to: sample(0, pressure: .high), settings: on)
        let id = sut.log.events[0].id
        adapter.refusedThrottles = [false]
        await sut.undo(eventID: id)
        await sut.undo(eventID: id)
        precondition(sut.log.events[0].outcome == "Applied to 2 processes. Undo failed.")
        adapter.refusedThrottles = []
        await sut.undo(eventID: id)
        precondition(sut.log.events[0].outcome == "Applied to 2 processes. Undone by you.")
        precondition(sut.log.events[0].undo == nil)
        let left = await controller.throttledPIDs()
        precondition(left.isEmpty)
    }

    private static func checkManualUndoAndAlreadyExitedAndPIDReuse() async {
        // 1. Manual undo enforces the 60s cooldown on the sample clock, then allows re-throttle if heat persists.
        let adapter = makeAdapter()
        let controller = ProcessController(adapter: adapter)
        let sut = AgentGuard(controller: controller)
        _ = await sut.respond(to: sample(0, pressure: .high), settings: on)
        let throttleID = sut.log.events[0].id
        await sut.undo(eventID: throttleID)
        precondition(sut.log.events[0].undo == nil)
        // Inside the 60s cooldown window, manual undo must hold even under synthetic/in-flight sample clocks.
        _ = await sut.respond(to: sample(10, pressure: .high), settings: on)
        let duringCooldown = await controller.throttledPIDs()
        precondition(duringCooldown.isEmpty, "Manual undo cooldown must prevent immediate re-throttle")
        // After 60s, persistent heat can re-throttle if not exempted.
        _ = await sut.respond(to: sample(70, pressure: .high), settings: on)
        let rethrottled = await controller.throttledPIDs()
        precondition(rethrottled == [200, 201], "Manual undo must resync engine tracking after cooldown")

        // 1b. Invalid 0°C sensor reading must be treated as unavailable, never cool enough to restore.
        _ = await sut.respond(to: sample(80, pressure: .normal, temp: 0), settings: on)
        _ = await sut.respond(to: sample(120, pressure: .normal, temp: 0), settings: on)
        let stillThrottledOnZero = await controller.throttledPIDs()
        precondition(stillThrottledOnZero == [200, 201], "0°C failure reading must never auto-restore throttles")

        // 2. Exited orphan (.alreadyExited) does not incur a refusal penalty or failed log entry.
        let emptyAdapter = ThrottleFakeAdapter([])
        let emptySut = AgentGuard(controller: ProcessController(adapter: emptyAdapter))
        _ = await emptySut.respond(to: sample(0, orphan: true), settings: on)
        precondition(
            emptySut.log.events.count == 1
                && !emptySut.log.events[0].failed
                && emptySut.log.events[0].undo == nil
                && emptySut.log.events[0].outcome.contains("already exited"),
            "Already-exited target must record a clean non-failed entry: \(emptySut.log.events)"
        )

        // 3. Pause block keys by (pid, birth): a refused PID 901 birth 91 must not block PID 901 birth 92.
        let reuseAdapter = ThrottleFakeAdapter([ProcessTreeNode(pid: 901, ppid: 1, pgid: 901, birth: 91)])
        reuseAdapter.refusesSignals = true
        let reuseSut = AgentGuard(controller: ProcessController(adapter: reuseAdapter))
        _ = await reuseSut.respond(to: sample(0, orphan: true), settings: on)
        // PID 901 is reused with birth 92 and signals are now allowed.
        reuseAdapter.nodes[901] = ProcessTreeNode(pid: 901, ppid: 1, pgid: 901, birth: 92)
        reuseAdapter.refusesSignals = false
        let baseObs = sample(10, orphan: true)
        let reusedObs = SampleObservation(
            snapshot: baseObs.snapshot,
            controls: ControlIndex(
                byApp: [:], byTreeApp: [:], byAgent: [:],
                byPID: [901: ProcessControl(ppid: 1, bsdBirth: 92, isOwnUser: true)]
            )
        )
        let alerts = await reuseSut.respond(to: reusedObs, settings: on)
        precondition(alerts.first?.targetPID == 901 && alerts.first?.targetBirth == 92,
                     "New process reusing PID 901 with new birth must not inherit prior refusal backoff")
    }

    private static func checkShutdown() async {
        let controller = ProcessController(adapter: makeAdapter())
        let sut = AgentGuard(controller: controller)
        async let throttle = sut.respond(to: sample(0, pressure: .high), settings: on)
        await Task.yield()
        await sut.shutdown()
        _ = await throttle
        let countBeforeUndo = sut.log.events.count
        if let id = sut.log.events.first?.id {
            await sut.undo(eventID: id)
        }
        precondition(sut.log.events.count == countBeforeUndo, "Undo after shutdown must be a no-op")
        _ = await sut.respond(to: sample(5, pressure: .high), settings: on)
        let left = await controller.throttledPIDs()
        precondition(left.isEmpty, "Shutdown must lift every automatic throttle and block new ones")
    }
}
