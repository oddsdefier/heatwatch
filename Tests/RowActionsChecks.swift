import Foundation
import HeatWatchCore

/// Clock that a check moves by hand, so progress timing needs no real wait.
@MainActor
private final class ManualClock {
    nonisolated let adapter = Adapter()

    final class Adapter: HoldTimerAdapter, @unchecked Sendable {
        private let lock = NSLock()
        private var now = 0.0
        private var sleepers: [(due: Double, wake: CheckedContinuation<Void, Never>)] = []

        func nowSeconds() -> Double { lock.withLock { now } }

        func sleep(seconds: Double) async {
            await withCheckedContinuation { wake in
                lock.withLock { sleepers.append((now + seconds, wake)) }
            }
        }

        func advance(to time: Double) {
            let due = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                now = time
                let ready = sleepers.filter { $0.due <= time }.map(\.wake)
                sleepers.removeAll { $0.due <= time }
                return ready
            }
            due.forEach { $0.resume() }
        }
    }

    func advance(to time: Double) async {
        await drain()
        adapter.advance(to: time)
        await drain()
    }

    private func drain() async { for _ in 0..<20 { await Task.yield() } }
}

@MainActor
enum RowActionsChecks {
    static func run() async {
        checkReports()
        checkPolicy()
        checkProcessRows()
        checkSustainedWorkers()
        await checkProgressTimeline()
        await checkOlderActionCannotTouchNewer()
    }

    private static func checkReports() {
        let shifted = ActionReport.adjusted(.throttle, name: "node", outcome: .changed(count: 2))
        precondition(shifted.message == "Shifted node to E-cores." && shifted.offer == .restoreSpeed && shifted.needsRefresh)
        let refused = ActionReport.adjusted(.restoreSpeed, name: "node", outcome: .failed)
        precondition(refused.message == "Could not restore node speed. Try again.")
        precondition(refused.tone == .warning && !refused.needsRefresh && refused.offer == nil)
        precondition(ActionReport.adjusted(.pause, name: "node", outcome: .changed(count: 1)).message == "Paused node.")
        precondition(ActionReport.adjusted(.pause, name: "node", outcome: .changed(count: 2)).message == "Paused node tree.")

        func done(_ kind: RowActionKind, _ stopped: Int, roots: Int = 1) -> String? {
            ActionReport.ended(
                kind, name: "X", outcome: .completed(stoppedCount: stopped, remainingCount: 0), rootCount: roots
            ).doneLabel
        }
        precondition(done(.stop, 0) == "Stopped" && done(.stop, 2) == "Stopped +2")
        precondition(done(.forceStop, 1) == "Killed" && done(.forceStop, 3) == "Killed +2")
        precondition(done(.quit, 0) == "Quit" && done(.quit, 4) == "Quit +4")
        precondition(done(.forceQuit, 2, roots: 2) == "Force quit" && done(.forceQuit, 5, roots: 2) == "Force quit +3")

        let partial = ActionReport.ended(.stop, name: "X", outcome: .completed(stoppedCount: 1, remainingCount: 1))
        precondition(partial.message == "Stopped X. 1 process is still running. Check Activity Monitor.")
        precondition(partial.doneLabel == nil && partial.tone == .warning)
        let respawned = ActionReport.ended(
            .stop, name: "X", outcome: .completed(stoppedCount: 1, remainingCount: 0, respawnedLaunchdLabels: ["a.b"])
        )
        precondition(respawned.message?.hasPrefix("macOS restarted X (a.b).") == true && respawned.doneLabel == nil)
        let open = ActionReport.ended(.forceQuit, name: "X", outcome: .stillOpen)
        precondition(open.message != nil && open.offer == .forceQuit, "A force quit that fails must tell the user")
        let busy = ActionReport.ended(.quit, name: "X", outcome: .busy)
        precondition(!busy.isTransient && busy.offer == .forceQuit && !busy.needsRefresh)
        let cancelled = ActionReport.ended(.stop, name: "X", outcome: .cancelled)
        precondition(cancelled.message == nil && cancelled.doneLabel == nil && !cancelled.needsRefresh)
    }

    private static func checkPolicy() {
        func policy(_ control: ContributorControl, instances: [Int32] = [], throttled: Set<Int32> = []) -> RowActionPolicy {
            RowActionPolicy(control: control, instancePIDs: instances, throttledPIDs: throttled, selfPID: 99)
        }
        let tool = ContributorControl(primaryPID: 10, primaryBSDBirth: 1, rootPIDs: [10, 11], isOwnUser: true)
        precondition(policy(tool).canSignal && policy(tool).canThrottle && !policy(tool).isThrottled)
        precondition(policy(tool, throttled: [11]).isThrottled, "A throttled second root must offer restore")
        precondition(policy(tool, instances: [12], throttled: [12]).isThrottled, "A throttled instance must offer restore")

        let system = ContributorControl(isSystem: true, primaryPID: 10, primaryBSDBirth: 1, isOwnUser: true)
        precondition(!policy(system, instances: [10]).canThrottle && !policy(system).canSignal)
        let otherUser = ContributorControl(primaryPID: 10, primaryBSDBirth: 1, isOwnUser: false)
        precondition(!policy(otherUser).canThrottle && !policy(otherUser).canSignal)
        let ownRow = ContributorControl(primaryPID: 99, primaryBSDBirth: 1, isOwnUser: true)
        precondition(!policy(ownRow).canThrottle && !policy(ownRow).canSignal, "HeatWatch must not act on itself")
        let unverified = ContributorControl(primaryPID: 10, primaryBSDBirth: 0, isOwnUser: true)
        precondition(!policy(unverified).canSignal, "A signal needs a verified birth time")
        precondition(!policy(ContributorControl(isOwnUser: true)).canThrottle)
    }

    private static func checkProcessRows() {
        let processes = [
            ProcessReading(pid: 10, name: "node", app: "Code", cpu: 200, treeApp: "Terminal"),
            ProcessReading(pid: 11, name: "Code Helper", app: "Code", cpu: 22),
            ProcessReading(pid: 12, name: "worker", app: "worker", cpu: 5, isOrphaned: true),
            ProcessReading(pid: 13, name: "paused", app: "paused", cpu: 30),
            ProcessReading(pid: 14, name: "mds", app: "Spotlight", cpu: 90)
        ]
        let snapshot = Snapshot(
            date: Date(timeIntervalSince1970: 1_700_000_000), chip: "Apple M4", sensors: [],
            cpuTemperature: 50, cpuPeak: 50, gpuTemperature: 45, batteryTemperature: 32,
            fanRPM: nil, fanCount: 0, gpuUsage: 5, charging: false, systemPowerWatts: 12, memoryPressure: .normal,
            cpuCores: 10, performanceCores: 4, efficiencyCores: 6, thermalState: .normal,
            contributors: [], treeContributors: [], agents: [],
            processes: processes, orphanedProcesses: [], observedProcesses: 5,
            sampleSeconds: 5, evidenceSeconds: 30, explanation: "", notice: nil
        )
        let own = ProcessControl(ppid: 1, bsdBirth: 1, isOwnUser: true)
        let observation = SampleObservation(snapshot: snapshot, controls: ControlIndex(
            byApp: ["Spotlight": ContributorControl(isSystem: true)], byTreeApp: [:], byAgent: [:],
            byPID: [10: own, 11: own, 12: own, 13: ProcessControl(ppid: 1, bsdBirth: 1, isOwnUser: true, isStopped: true), 14: own]
        ))
        let rows = ThermalAssessment.projectProcesses(from: observation, normalizeByChip: true, throttledPIDs: [10])
        precondition(rows.map(\.id) == ["pid:10", "pid:11", "pid:12", "pid:13", "pid:14"])
        precondition(rows.map(\.subtitle) == ["Terminal", nil, "detached", "paused", "Spotlight"])
        precondition(rows.map(\.isEmphasized) == [true, true, true, false, false])
        precondition(rows.map(\.policy.canSignal) == [true, true, true, true, false], "A system app owns its helper")
        precondition(rows.map(\.policy.isThrottled) == [true, false, false, false, false])
        precondition(rows[0].displayedCPU == 20 && rows[0].barFraction == 1 && rows[3].isDimmed && rows[4].control.isSystem)
        precondition(rows[0].tooltip.hasPrefix("PID 10 · Terminal · CPU 200.0%"))
    }

    private static func checkSustainedWorkers() {
        func workers(_ pressure: ThermalPressure, cores: Int, performance: Int) -> Int {
            ThermalAssessment.sustainedWorkers(for: Snapshot(
                date: Date(timeIntervalSince1970: 1_700_000_000), chip: "Apple M4", sensors: [],
                cpuTemperature: 50, cpuPeak: 50, gpuTemperature: 45, batteryTemperature: 32,
                fanRPM: nil, fanCount: 0, gpuUsage: 5, charging: false, systemPowerWatts: 12, memoryPressure: .normal,
                cpuCores: cores, performanceCores: performance, efficiencyCores: max(0, cores - performance),
                thermalState: pressure, contributors: [], treeContributors: [],
                processes: [], orphanedProcesses: [], observedProcesses: 0,
                sampleSeconds: 5, evidenceSeconds: 30, explanation: "", notice: nil
            ))
        }
        precondition(workers(.critical, cores: 10, performance: 4) == 1, "Job flags reject 0")
        precondition(workers(.normal, cores: 10, performance: 4) == 4)
        precondition(workers(.normal, cores: 0, performance: 0) >= 1, "Unknown cores need a safe count")
    }

    private static func checkProgressTimeline() async {
        let clock = ManualClock()
        let progress = RowActionProgress(clock: clock.adapter)
        var forced = 0
        let token = progress.begin(rowID: "a", label: "Stopping…") { forced += 1 }
        await clock.advance(to: 0.10)
        precondition(progress.current?.showSpinner == false, "A fast action must not flash a spinner")
        await clock.advance(to: 0.15)
        precondition(progress.current?.showSpinner == true && progress.current?.canForceEscalate == false)
        await clock.advance(to: 1.8)
        precondition(progress.current?.canForceEscalate == true)
        precondition(progress.escalate() && forced == 1)
        await progress.settle(token)
        progress.end(token, doneLabel: "Stopped")
        precondition(progress.current?.label == "Stopped" && progress.current?.justCompleted == true)
        precondition(!progress.escalate(), "A finished action has nothing to force")
        await clock.advance(to: 2.5)
        precondition(progress.current == nil)

        // The spinner stays for its minimum time.
        let short = progress.begin(rowID: "a", label: "Stopping…")
        await clock.advance(to: 2.65)
        var settled = false
        let wait = Task { @MainActor in
            await progress.settle(short)
            settled = true
        }
        await clock.advance(to: 2.80)
        precondition(!settled)
        await clock.advance(to: 2.96)
        await wait.value
        precondition(settled)
        progress.end(short, doneLabel: nil)
        precondition(progress.current == nil)
    }

    private static func checkOlderActionCannotTouchNewer() async {
        let clock = ManualClock()
        let progress = RowActionProgress(clock: clock.adapter)
        let old = progress.begin(rowID: "a", label: "Stopping…")
        _ = progress.begin(rowID: "a", label: "Force stopping…")
        await progress.settle(old)
        progress.end(old, doneLabel: "Stopped")
        await clock.advance(to: 1)
        precondition(progress.current?.label == "Force stopping…" && progress.current?.showSpinner == true)
    }
}
