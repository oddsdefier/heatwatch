import Foundation
import HeatWatchCore

private final class FakeManagedChild: ManagedChildProcess {
    let pid: Int32 = 4321
    var remainingPolls: Int
    var exitStatus: Int32 = 0
    var throttledEvents: [Bool] = []
    var pausedEvents: [Bool] = []
    var terminated = false
    var refusedResumes = 0
    var refusedRestores = 0

    init(polls: Int, exitStatus: Int32 = 0, startThrottled: Bool = false) {
        self.remainingPolls = polls
        self.exitStatus = exitStatus
        if startThrottled {
            self.throttledEvents.append(true)
        }
    }

    var isRunning: Bool { remainingPolls > 0 }
    var exitCode: Int32? { isRunning ? nil : exitStatus }

    func setThrottled(_ enabled: Bool) -> Bool {
        throttledEvents.append(enabled)
        if !enabled, refusedRestores > 0 {
            refusedRestores -= 1
            return false
        }
        return true
    }

    func setPaused(_ paused: Bool) -> Bool {
        pausedEvents.append(paused)
        if !paused, refusedResumes > 0 {
            refusedResumes -= 1
            return false
        }
        return true
    }

    func terminate() {
        terminated = true
        remainingPolls = 0
    }
}

private final class FakeCLIAdapter: CLIAdapter {
    var sensorQueue: [SampleObservation]
    var fullQueue: [SampleObservation]
    var monotonic: Double = 100
    var sleeps: [Double] = []
    var stdoutLines: [String] = []
    var stderrLines: [String] = []
    var spawnedChild: FakeManagedChild?
    var childPollsToRun: Int = 0
    var childExitStatus: Int32 = 0
    var childRefusedResumes = 0
    var childRefusedRestores = 0
    private var sensorIdx = 0
    private var fullIdx = 0

    init(sensors: [SampleObservation], full: [SampleObservation]? = nil) {
        self.sensorQueue = sensors
        self.fullQueue = full ?? sensors
    }

    func sampleSensorsOnly() -> SampleObservation {
        let item = sensorQueue[min(sensorIdx, sensorQueue.count - 1)]
        sensorIdx += 1
        if let child = spawnedChild, child.remainingPolls > 0 {
            child.remainingPolls -= 1
        }
        return item
    }

    func sampleFull() -> SampleObservation {
        let item = fullQueue[min(fullIdx, fullQueue.count - 1)]
        fullIdx += 1
        return item
    }

    func monotonicSeconds() -> Double { monotonic }
    func sleep(seconds: Double) {
        sleeps.append(seconds)
        monotonic += seconds
    }
    func writeStdout(_ line: String) { stdoutLines.append(line) }
    func writeStderr(_ line: String) { stderrLines.append(line) }

    func launchCommand(executable: String, arguments: [String], startThrottled: Bool) -> (any ManagedChildProcess)? {
        let child = FakeManagedChild(polls: childPollsToRun, exitStatus: childExitStatus, startThrottled: startThrottled)
        child.refusedResumes = childRefusedResumes
        child.refusedRestores = childRefusedRestores
        spawnedChild = child
        return child
    }
}

private final class TreeLog: ProcessAdapter, @unchecked Sendable {
    var nodes: [ProcessTreeNode]
    var refused: Set<Int32> = []
    var signals: [Int32: [Int32]] = [:]

    init(_ nodes: [ProcessTreeNode]) { self.nodes = nodes }

    func captureUserTree(targetBundle: String?, bundleIdentifier: String?) async -> [ProcessTreeNode] { nodes }
    func isAlive(pid: Int32, birth: UInt64) -> Bool { nodes.contains { $0.pid == pid && $0.birth == birth } }
    func signal(pid: Int32, birth: UInt64, signal: Int32) -> SignalOutcome {
        guard isAlive(pid: pid, birth: birth) else { return .gone }
        guard !refused.contains(pid) else { return .failed }
        signals[pid, default: []].append(signal)
        return .sent
    }
    func setBackgroundThrottle(pid: Int32, birth: UInt64, enabled: Bool) -> SignalOutcome {
        guard isAlive(pid: pid, birth: birth) else { return .gone }
        return refused.contains(pid) ? .failed : .sent
    }
    func selfPID() -> Int32 { 50 }
    func selfPGID() -> Int32 { 50 }
    func sleep(milliseconds: Int) async {}
}

enum CLIChecks {
    private static func checkSupervisedTree() {
        let log = TreeLog([
            ProcessTreeNode(pid: 50, ppid: 1, pgid: 50, birth: 5),
            ProcessTreeNode(pid: 60, ppid: 50, pgid: 50, birth: 6),
            ProcessTreeNode(pid: 61, ppid: 60, pgid: 50, birth: 7),
            ProcessTreeNode(pid: 70, ppid: 1, pgid: 70, birth: 8)
        ])
        let tree = SupervisedTree(rootPID: 60, adapter: log) { log.nodes }
        precondition(tree.setPaused(true))
        precondition(Set(log.signals.keys) == [60, 61], "Only the command tree can receive signals")

        log.refused = [61]
        precondition(tree.setThrottled(true), "A partial throttle still took effect")
        precondition(!tree.setThrottled(false), "A partial restore must ask for a retry")
        precondition(!tree.setPaused(false), "A partial resume must ask for a retry")
        log.refused = []
        precondition(tree.setThrottled(false) && tree.setPaused(false))

        log.signals = [:]
        // Reparented grandchild 62 survives after parent 61 exits and is still tracked for resume/terminate.
        log.nodes = [
            ProcessTreeNode(pid: 50, ppid: 1, pgid: 50, birth: 5),
            ProcessTreeNode(pid: 60, ppid: 50, pgid: 50, birth: 6),
            ProcessTreeNode(pid: 61, ppid: 60, pgid: 50, birth: 7),
            ProcessTreeNode(pid: 62, ppid: 61, pgid: 50, birth: 9)
        ]
        precondition(tree.setPaused(true))
        // Parent 61 exits and 62 is reparented to PID 1. Resume and terminate must still reach 62.
        log.nodes = [
            ProcessTreeNode(pid: 50, ppid: 1, pgid: 50, birth: 5),
            ProcessTreeNode(pid: 60, ppid: 50, pgid: 50, birth: 6),
            ProcessTreeNode(pid: 62, ppid: 1, pgid: 50, birth: 9)
        ]
        log.signals = [:]
        precondition(tree.setPaused(false))
        precondition(log.signals[62] == [SIGCONT], "Reparented grandchild must be resumed via knownTargets")

        log.signals = [:]
        tree.terminate()
        precondition(log.signals == [60: [SIGCONT, SIGTERM], 62: [SIGCONT, SIGTERM]])
        precondition(!tree.setPaused(true), "A pause after terminate would block the exit")
        precondition(!tree.setThrottled(true), "A throttle after terminate must be blocked")

        // PID reuse safety: if root PID 60 exits and a new process reuses PID 60 with birth 999
        // and spawns child 65 in PGID 60, never signal either.
        let reuseLog = TreeLog([
            ProcessTreeNode(pid: 60, ppid: 50, pgid: 60, birth: 6),
            ProcessTreeNode(pid: 61, ppid: 60, pgid: 60, birth: 7)
        ])
        let reuseTree = SupervisedTree(rootPID: 60, adapter: reuseLog) { reuseLog.nodes }
        precondition(reuseTree.setPaused(true))
        reuseLog.nodes = [
            ProcessTreeNode(pid: 60, ppid: 1, pgid: 60, birth: 999),
            ProcessTreeNode(pid: 65, ppid: 60, pgid: 60, birth: 1000)
        ]
        reuseLog.signals = [:]
        precondition(!reuseTree.setPaused(false) && reuseLog.signals.isEmpty, "Reused root PID and its new children must never be signalled")
        reuseTree.terminate()
        precondition(reuseLog.signals.isEmpty, "Terminate must never signal reused root PID or its new PGID")

        // Recycled child PID reuse safety: exited child 61's PID reused as a new process group leader must never be pulled in.
        let childReuseLog = TreeLog([
            ProcessTreeNode(pid: 60, ppid: 50, pgid: 60, birth: 6),
            ProcessTreeNode(pid: 61, ppid: 60, pgid: 60, birth: 7)
        ])
        let childReuseTree = SupervisedTree(rootPID: 60, adapter: childReuseLog) { childReuseLog.nodes }
        precondition(childReuseTree.setPaused(true))
        // Child 61 exits, and an unrelated process reuses PID 61 as PGID 61 with a new birth.
        childReuseLog.nodes = [
            ProcessTreeNode(pid: 60, ppid: 50, pgid: 60, birth: 6),
            ProcessTreeNode(pid: 61, ppid: 1, pgid: 61, birth: 888),
            ProcessTreeNode(pid: 62, ppid: 61, pgid: 61, birth: 889)
        ]
        childReuseLog.signals = [:]
        childReuseTree.terminate()
        precondition(childReuseLog.signals == [60: [SIGCONT, SIGTERM]],
                     "Recycled child PID and its new PGID must never be signalled: \(childReuseLog.signals)")

        // Surviving leaderless child PGID: child 61 creates group 61, forks worker 63, and exits before 63 is observed.
        let leaderlessLog = TreeLog([
            ProcessTreeNode(pid: 60, ppid: 50, pgid: 60, birth: 6),
            ProcessTreeNode(pid: 61, ppid: 60, pgid: 61, birth: 7)
        ])
        let leaderlessTree = SupervisedTree(rootPID: 60, adapter: leaderlessLog) { leaderlessLog.nodes }
        precondition(leaderlessTree.setPaused(true))
        // Child 61 exited without PID reuse, leaving reparented worker 63 in PGID 61.
        leaderlessLog.nodes = [
            ProcessTreeNode(pid: 60, ppid: 50, pgid: 60, birth: 6),
            ProcessTreeNode(pid: 63, ppid: 1, pgid: 61, birth: 12)
        ]
        leaderlessLog.signals = [:]
        leaderlessTree.terminate()
        precondition(leaderlessLog.signals == [60: [SIGCONT, SIGTERM], 63: [SIGCONT, SIGTERM]],
                     "Leaderless child-led PGID surviving without PID reuse must still be terminated: \(leaderlessLog.signals)")

        // Outside PGID safety: a tracked worker joining an unrelated process group (PGID 70) must never claim PGID 70.
        let outsidePGIDLog = TreeLog([
            ProcessTreeNode(pid: 60, ppid: 50, pgid: 60, birth: 6),
            ProcessTreeNode(pid: 61, ppid: 60, pgid: 60, birth: 7),
            ProcessTreeNode(pid: 70, ppid: 1, pgid: 70, birth: 20),
            ProcessTreeNode(pid: 71, ppid: 70, pgid: 70, birth: 21)
        ])
        let outsidePGIDTree = SupervisedTree(rootPID: 60, adapter: outsidePGIDLog) { outsidePGIDLog.nodes }
        precondition(outsidePGIDTree.setPaused(true))
        // Worker 61 joins unrelated PGID 70. Subsequent operations must only signal 60 and 61, never 70 or 71.
        outsidePGIDLog.nodes = [
            ProcessTreeNode(pid: 60, ppid: 50, pgid: 60, birth: 6),
            ProcessTreeNode(pid: 61, ppid: 60, pgid: 70, birth: 7),
            ProcessTreeNode(pid: 70, ppid: 1, pgid: 70, birth: 20),
            ProcessTreeNode(pid: 71, ppid: 70, pgid: 70, birth: 21)
        ]
        outsidePGIDLog.signals = [:]
        outsidePGIDTree.terminate()
        precondition(outsidePGIDLog.signals == [60: [SIGCONT, SIGTERM], 61: [SIGCONT, SIGTERM]],
                     "Joining an unrelated PGID must never pull external group members into the supervised tree: \(outsidePGIDLog.signals)")
    }

    static func run() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func obs(cpu: Double?, thermal: ThermalPressure = .normal) -> SampleObservation {
            let editor = Contributor(id: "Editor", name: "Editor", cpu: 45, averageCPU: 45, processCount: 2, memoryMB: 512)
            let snap = Snapshot(
                date: now, chip: "Apple M4", sensors: [], cpuTemperature: cpu, cpuPeak: cpu,
                gpuTemperature: 40, batteryTemperature: 32, fanRPM: 1500, fanCount: 1,
                gpuUsage: 15, charging: false, systemPowerWatts: 11.0, memoryPressure: .normal,
                cpuCores: 10, thermalState: thermal, contributors: [editor], treeContributors: [editor],
                processes: [], orphanedProcesses: [], observedProcesses: 5,
                sampleSeconds: 5, evidenceSeconds: 30, explanation: "OK",
                notice: cpu == nil ? "CPU temperature unavailable." : nil
            )
            return SampleObservation(snapshot: snap)
        }

        // 1. GUI invocation (no subcommand) returns nil.
        precondition(HeatWatchCLI.runIfRequested(arguments: ["HeatWatch"], adapter: FakeCLIAdapter(sensors: [obs(cpu: 45)])) == nil)
        precondition(HeatWatchCLI.runIfRequested(arguments: ["HeatWatch", "--show"], adapter: FakeCLIAdapter(sensors: [obs(cpu: 45)])) == nil)

        // 2. Budget exit codes across all thermal levels.
        for (cpu, pressure, expected): (Double?, ThermalPressure, Int32) in [
            (45, .normal, 0),
            (84, .normal, 10),
            (60, .high, 20),
            (60, .critical, 30),
            (nil, .normal, 40)
        ] {
            let adapter = FakeCLIAdapter(sensors: [obs(cpu: cpu, thermal: pressure)])
            let rc = HeatWatchCLI.runIfRequested(arguments: ["HeatWatch", "budget"], adapter: adapter)
            precondition(rc == expected, "Expected budget exit \(expected), got \(String(describing: rc))")
            precondition(adapter.stdoutLines.count == 1 && adapter.stdoutLines[0].contains("\"exitCode\":\(expected)"))
        }

        // 3. Strict first-arg dispatch: `status --diagnose` stays in status (rejected as unknown flag, never preempted by --diagnose).
        let diagInStatusAdapter = FakeCLIAdapter(sensors: [obs(cpu: 50)])
        let diagInStatusRC = HeatWatchCLI.runIfRequested(arguments: ["HeatWatch", "status", "--diagnose", "--redacted"], adapter: diagInStatusAdapter)
        precondition(diagInStatusRC == 2 && diagInStatusAdapter.stdoutLines.isEmpty && diagInStatusAdapter.sleeps.isEmpty)

        let statusAdapter = FakeCLIAdapter(sensors: [obs(cpu: 50)])
        let statusRC = HeatWatchCLI.runIfRequested(arguments: ["HeatWatch", "status", "--compact", "--redacted"], adapter: statusAdapter)
        precondition(statusRC == 0 && statusAdapter.stdoutLines.count == 1 && statusAdapter.stdoutLines[0].contains("\"v\":2"))
        precondition(statusAdapter.sleeps == [1.0])

        // 4. Gate --wait cools down on tick 2 and exits 0; timeout exits nonzero using monotonic clock.
        let coolingAdapter = FakeCLIAdapter(sensors: [obs(cpu: 88), obs(cpu: 74)])
        let waitOK = HeatWatchCLI.runIfRequested(
            arguments: ["HeatWatch", "gate", "--max-temp", "80", "--wait", "--interval", "5", "--timeout", "30"],
            adapter: coolingAdapter
        )
        precondition(waitOK == 0 && coolingAdapter.sleeps == [5.0] && coolingAdapter.stderrLines.count == 1)

        let timeoutAdapter = FakeCLIAdapter(sensors: [obs(cpu: 88)])
        let waitTimeout = HeatWatchCLI.runIfRequested(
            arguments: ["HeatWatch", "gate", "--max-temp", "80", "--wait", "--interval", "5", "--timeout", "10"],
            adapter: timeoutAdapter
        )
        precondition(waitTimeout == 10 && timeoutAdapter.sleeps == [5.0, 5.0])

        // 5. Uniform strict numeric validation and unknown/conflicting flag rejection with exit code 2.
        for badArgs in [
            ["HeatWatch", "gate", "--max-temp", "abc"],
            ["HeatWatch", "gate", "--max-temp", "150"],
            ["HeatWatch", "gate", "--timeout", "1"],
            ["HeatWatch", "gate", "--interval", "1"],
            ["HeatWatch", "gate", "--unknown"],
            ["HeatWatch", "budget", "--bogus"],
            ["HeatWatch", "agents", "--bogus"],
            ["HeatWatch", "status", "--top", "99"],
            ["HeatWatch", "status", "--top", "nope"],
            ["HeatWatch", "status", "--full", "--redacted"],
            ["HeatWatch", "status", "--top", "5", "--top", "5"],
            ["HeatWatch", "status", "--redact"],
            ["HeatWatch", "status", "--full", "--compact"],
            ["HeatWatch", "--diagnose", "--samples", "0"],
            ["HeatWatch", "--diagnose", "--samples", "999"],
            ["HeatWatch", "--diagnose", "--unknown"]
        ] {
            let adapter = FakeCLIAdapter(sensors: [obs(cpu: 50)])
            let rc = HeatWatchCLI.runIfRequested(arguments: badArgs, adapter: adapter)
            precondition(rc == 2 && !adapter.stderrLines.isEmpty, "Expected exit 2 for \(badArgs), got \(String(describing: rc))")
        }

        // --help prints usage and returns exit 0.
        let helpAdapter = FakeCLIAdapter(sensors: [obs(cpu: 50)])
        precondition(HeatWatchCLI.runIfRequested(arguments: ["HeatWatch", "--help"], adapter: helpAdapter) == 0)
        precondition(helpAdapter.stdoutLines.first?.contains("inspect") == true)

        // 6. --diagnose emits N snapshots spaced 5s apart.
        let diagAdapter = FakeCLIAdapter(sensors: [obs(cpu: 52), obs(cpu: 53)])
        let diagRC = HeatWatchCLI.runIfRequested(arguments: ["HeatWatch", "--diagnose", "--samples", "2"], adapter: diagAdapter)
        precondition(diagRC == 0 && diagAdapter.stdoutLines.count == 2 && diagAdapter.sleeps == [5.0])

        // 7. `agents` prints AI agent JSON report and respects thermal budget exit code.
        let agent = AgentContributor(
            id: "claude-code", name: "Claude Code", kind: .codingAgent,
            cpu: 140, averageCPU: 130, processCount: 4, workerNames: ["swift-frontend"], memoryMB: 750
        )
        let agentSnap = Snapshot(
            date: now, chip: "Apple M4", sensors: [], cpuTemperature: 84, cpuPeak: 88,
            gpuTemperature: 45, batteryTemperature: 33, fanRPM: 2400, fanCount: 1,
            gpuUsage: 15, charging: false, systemPowerWatts: 24.0, memoryPressure: .normal,
            cpuCores: 10, performanceCores: 4, efficiencyCores: 6, thermalState: .normal,
            contributors: [], treeContributors: [], agents: [agent],
            processes: [], orphanedProcesses: [], observedProcesses: 6,
            sampleSeconds: 5, evidenceSeconds: 30, explanation: "Hot", notice: nil
        )
        let agentsAdapter = FakeCLIAdapter(sensors: [SampleObservation(snapshot: agentSnap)])
        let agentsRC = HeatWatchCLI.runIfRequested(arguments: ["HeatWatch", "agents"], adapter: agentsAdapter)
        precondition(agentsRC == 10 && agentsAdapter.stdoutLines.count == 1)
        precondition(agentsAdapter.stdoutLines[0].contains("Claude Code") && agentsAdapter.stdoutLines[0].contains("\"recommendedWorkers\""))

        // 8. `run` validates missing command, unknown/duplicate flags, & inverted thresholds with exit code 2.
        for badRun in [
            ["HeatWatch", "run"],
            ["HeatWatch", "run", "--"],
            ["HeatWatch", "run", "--agent"],
            ["HeatWatch", "run", "--agent", "--e-cores", "--", "echo", "hi"],
            ["HeatWatch", "run", "--bogus", "--", "echo", "hi"],
            ["HeatWatch", "run", "--throttle-temp", "90", "--max-temp", "80", "--", "echo", "hi"],
            ["HeatWatch", "run", "--max-temp", "10", "--", "echo", "hi"]
        ] {
            let badAdapter = FakeCLIAdapter(sensors: [obs(cpu: 50)])
            let rc = HeatWatchCLI.runIfRequested(arguments: badRun, adapter: badAdapter)
            precondition(rc == 2, "Expected exit 2 for \(badRun), got \(String(describing: rc))")
        }

        // 8b. `run` without outer `--` must not hijack a child command's own `--`.
        let childDashAdapter = FakeCLIAdapter(sensors: [obs(cpu: 50)])
        childDashAdapter.childPollsToRun = 1
        let childDashRC = HeatWatchCLI.runIfRequested(
            arguments: ["HeatWatch", "run", "echo", "--", "--flag"],
            adapter: childDashAdapter
        )
        precondition(childDashRC == 0 && childDashAdapter.spawnedChild != nil)

        // 9. `run` dynamically shifts to E-cores, pauses at max-temp, resumes on hysteresis cooldown, and restores full speed.
        let runAdapter = FakeCLIAdapter(sensors: [
            obs(cpu: 60), // cool
            obs(cpu: 80), // >= 78 -> E-cores
            obs(cpu: 90), // >= 88 -> pause
            obs(cpu: 79), // <= 80 -> resume on E-cores
            obs(cpu: 70)  // <= 72 -> restore full speed
        ])
        runAdapter.childPollsToRun = 5
        runAdapter.childExitStatus = 7
        let runRC = HeatWatchCLI.runIfRequested(
            arguments: ["HeatWatch", "run", "--throttle-temp", "78", "--max-temp", "88", "--interval", "2", "--", "make", "-j8"],
            adapter: runAdapter
        )
        precondition(runRC == 7, "Expected child exit code 7, got \(String(describing: runRC))")
        precondition(runAdapter.spawnedChild?.pausedEvents == [true, false], "Expected pause then resume")
        precondition(runAdapter.spawnedChild?.throttledEvents.first == true && runAdapter.spawnedChild?.throttledEvents.last == false)

        // 9b. `run` retries a refused resume and a refused restore.
        let refusedAdapter = FakeCLIAdapter(sensors: [obs(cpu: 90), obs(cpu: 70), obs(cpu: 70), obs(cpu: 60), obs(cpu: 60)])
        refusedAdapter.childPollsToRun = 5
        refusedAdapter.childRefusedResumes = 1
        refusedAdapter.childRefusedRestores = 1
        _ = HeatWatchCLI.runIfRequested(
            arguments: ["HeatWatch", "run", "--throttle-temp", "78", "--max-temp", "88", "--interval", "2", "--", "make"],
            adapter: refusedAdapter
        )
        precondition(
            refusedAdapter.spawnedChild?.pausedEvents == [true, false, false],
            "A refused resume must run again, or the command stays paused"
        )
        precondition(refusedAdapter.stderrLines.filter { $0.contains("resumed make") }.count == 1)
        precondition(refusedAdapter.stderrLines.filter { $0.contains("could not resume make") }.count == 1)
        precondition(refusedAdapter.spawnedChild?.throttledEvents.filter { !$0 }.count == 2, "A refused restore must run again")
        precondition(refusedAdapter.stderrLines.filter { $0.contains("restored make") }.count == 1)

        checkSupervisedTree()

        // 10. `inspect` surfaces subsystem breakdown & redacts PIDs when requested.
        let inspectMissing = FakeCLIAdapter(sensors: [obs(cpu: 50)])
        precondition(HeatWatchCLI.runIfRequested(arguments: ["HeatWatch", "inspect"], adapter: inspectMissing) == 2)
        precondition(HeatWatchCLI.runIfRequested(arguments: ["HeatWatch", "inspect", "Editor", "--bogus"], adapter: FakeCLIAdapter(sensors: [obs(cpu: 50)])) == 2)

        let braveContributor = Contributor(
            id: "Brave Browser", name: "Brave Browser", cpu: 110, averageCPU: 105,
            processCount: 4, memoryMB: 2800, gpuPercent: 42, wakeupsPerSec: 900
        )
        let braveWorkload = ContributorWorkload(
            subsystems: [
                WorkloadSubsystem(role: .gpuCompositor, processCount: 1, cpu: 40, gpuPercent: 42, memoryMB: 500, wakeupsPerSec: 500),
                WorkloadSubsystem(role: .renderer, processCount: 2, cpu: 65, gpuPercent: 0, memoryMB: 2100, wakeupsPerSec: 400)
            ],
            topHelpers: [
                WorkloadHelperSample(pid: 801, name: "Brave Browser Helper (GPU)", role: .gpuCompositor, cpu: 40, gpuPercent: 42, memoryMB: 500, wakeupsPerSec: 500, hasGPUClient: true)
            ]
        )
        let braveSnap = Snapshot(
            date: now, chip: "Apple M4", sensors: [], cpuTemperature: 76, cpuPeak: 80,
            gpuTemperature: 64, batteryTemperature: 35, fanRPM: 2200, fanCount: 1,
            gpuUsage: 55, charging: false, systemPowerWatts: 22.0, memoryPressure: .normal,
            cpuCores: 10, thermalState: .normal,
            contributors: [braveContributor], treeContributors: [braveContributor],
            workloads: ["Brave Browser": braveWorkload],
            processes: [], orphanedProcesses: [], observedProcesses: 8,
            sampleSeconds: 5, evidenceSeconds: 30, explanation: "Warm", notice: nil
        )
        let inspectFull = FakeCLIAdapter(sensors: [SampleObservation(snapshot: braveSnap)])
        let inspectFullRC = HeatWatchCLI.runIfRequested(arguments: ["HeatWatch", "inspect", "Brave"], adapter: inspectFull)
        precondition(inspectFullRC == 0 && inspectFull.stdoutLines.count == 1)
        precondition(inspectFull.stdoutLines[0].contains("\"name\":\"Brave Browser\"") && inspectFull.stdoutLines[0].contains("801"),
                     "Unredacted inspect must include hot helper PID 801")

        let inspectRedacted = FakeCLIAdapter(sensors: [SampleObservation(snapshot: braveSnap)])
        let inspectRedactedRC = HeatWatchCLI.runIfRequested(arguments: ["HeatWatch", "inspect", "Brave", "--redacted"], adapter: inspectRedacted)
        precondition(inspectRedactedRC == 0 && inspectRedacted.stdoutLines.count == 1)
        precondition(inspectRedacted.stdoutLines[0].contains("\"name\":\"Brave Browser\"") && !inspectRedacted.stdoutLines[0].contains("801"),
                     "Redacted inspect must strip helper PID 801: \(inspectRedacted.stdoutLines[0])")

        print("Passed HeatWatchCLI dispatch, budget/status/agents/inspect/gate/run/diagnose, and strict flag checks.")
    }
}
