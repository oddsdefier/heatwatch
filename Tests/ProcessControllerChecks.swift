import Foundation
import Darwin
import HeatWatchCore

/// Deterministic in-memory ProcessAdapter simulating real forks, SIGTERM immunity, supervisor respawns, and overrides.
private final class FakeProcessAdapter: ProcessAdapter, @unchecked Sendable {
    struct Proc {
        var pid: Int32
        var ppid: Int32
        var pgid: Int32
        var birth: UInt64
        var appPath: String?
        var alive: Bool = true
        var stopped: Bool = false
        var ignoresSIGTERM: Bool = false
    }

    private let lock = NSLock()
    private var procs: [Int32: Proc] = [:]
    var respawnsOnKill: [Int32: Proc] = [:]
    var signals: [(pid: Int32, sig: Int32)] = []
    var onPauseFirstScanInject: Proc? = nil
    private var captureCount = 0
    var sleepDelayNanos: UInt64 = 0

    init(_ initial: [Proc]) {
        for p in initial { procs[p.pid] = p }
    }

    func selfPID() -> Int32 { 99999 }
    func selfPGID() -> Int32 { 77777 }

    func captureUserTree(targetBundle: String?) async -> [ProcessTreeNode] {
        captureSync(targetBundle: targetBundle)
    }

    private func captureSync(targetBundle: String?) -> [ProcessTreeNode] {
        lock.withLock {
            captureCount += 1
            if captureCount == 2, let late = onPauseFirstScanInject {
                procs[late.pid] = late
                onPauseFirstScanInject = nil
            }
            return procs.values.filter(\.alive).map { p in
                ProcessTreeNode(
                    pid: p.pid, ppid: p.ppid, pgid: p.pgid, birth: p.birth,
                    applicationPath: targetBundle != nil ? p.appPath : nil
                )
            }
        }
    }

    func isAlive(pid: Int32, birth: UInt64) -> Bool {
        lock.withLock {
            guard let p = procs[pid], p.alive, p.birth == birth else { return false }
            return true
        }
    }

    func signal(pid: Int32, birth: UInt64, signal: Int32) -> SignalOutcome {
        lock.withLock {
            guard var p = procs[pid], p.alive, p.birth == birth else { return .gone }
            signals.append((pid, signal))
            switch signal {
            case SIGSTOP:
                p.stopped = true
                procs[pid] = p
            case SIGCONT:
                p.stopped = false
                procs[pid] = p
            case SIGTERM:
                if !p.ignoresSIGTERM && !p.stopped {
                    p.alive = false
                    procs[pid] = p
                }
            case SIGKILL:
                p.alive = false
                procs[pid] = p
                if let respawn = respawnsOnKill.removeValue(forKey: pid) {
                    procs[respawn.pid] = respawn
                }
            default:
                break
            }
            return .sent
        }
    }

    func sleep(milliseconds: Int) async {
        if sleepDelayNanos > 0 {
            try? await Task.sleep(nanoseconds: sleepDelayNanos)
        } else {
            await Task.yield()
        }
    }

    func alivePIDs() -> Set<Int32> {
        lock.lock()
        defer { lock.unlock() }
        return Set(procs.values.filter(\.alive).map(\.pid))
    }

    func stoppedPIDs() -> Set<Int32> {
        lock.lock()
        defer { lock.unlock() }
        return Set(procs.values.filter { $0.alive && $0.stopped }.map(\.pid))
    }
}

enum ProcessControllerChecks {
    static func run() async {
        checkGraphDiscovery()
        await checkPauseAndResumeWithLateFork()
        await checkGracefulStopWithStubbornChildEscalation()
        await checkForceKillCrushesRespawnAndFreezesFirst()
        await checkForceQuitCancelsInFlightGracefulQuit()
        print("Passed ProcessController graph, pause/resume, graceful escalation, respawn kill, and force-override checks.")
    }

    private static func checkGraphDiscovery() {
        let nodes = [
            ProcessTreeNode(pid: 500, ppid: 1, pgid: 500, birth: 10, applicationPath: "/Applications/IDE.app"),
            ProcessTreeNode(pid: 501, ppid: 500, pgid: 500, birth: 11, applicationPath: "/Applications/IDE.app"),
            ProcessTreeNode(pid: 502, ppid: 501, pgid: 500, birth: 12, applicationPath: nil),
            ProcessTreeNode(pid: 503, ppid: 1, pgid: 503, birth: 13, applicationPath: "/Applications/IDE.app"),
            ProcessTreeNode(pid: 504, ppid: 503, pgid: 504, birth: 14, applicationPath: nil),
            ProcessTreeNode(pid: 505, ppid: 504, pgid: 504, birth: 15, applicationPath: nil),
            ProcessTreeNode(pid: 506, ppid: 1, pgid: 504, birth: 16, applicationPath: nil),
            ProcessTreeNode(pid: 507, ppid: 506, pgid: 507, birth: 17, applicationPath: nil),
            ProcessTreeNode(pid: 600, ppid: 1, pgid: 600, birth: 20, applicationPath: "/Applications/IDE.app"),
            ProcessTreeNode(pid: 601, ppid: 600, pgid: 600, birth: 21, applicationPath: nil),
            ProcessTreeNode(pid: 900, ppid: 1, pgid: 900, birth: 50, applicationPath: nil),
            ProcessTreeNode(pid: 901, ppid: 900, pgid: 900, birth: 51, applicationPath: nil),
            ProcessTreeNode(pid: 902, ppid: 900, pgid: 900, birth: 52, applicationPath: nil),
            ProcessTreeNode(pid: 903, ppid: 901, pgid: 903, birth: 53, applicationPath: nil),
            ProcessTreeNode(pid: 904, ppid: 1, pgid: 903, birth: 54, applicationPath: nil)
        ]

        let allBundle = ProcessController.terminationTargets(
            roots: [500, 600], bundlePath: "/Applications/IDE.app", includeBundleHelpers: true, in: nodes
        )
        precondition(allBundle.map(\.pid) == [501, 502, 503, 504, 505, 506, 507, 601])

        let cliTree = ProcessController.terminationTargets(
            roots: [901], bundlePath: nil, includeBundleHelpers: false,
            in: nodes, includeRoots: true, excludedPGID: 77777
        )
        precondition(cliTree.map(\.pid) == [901, 903, 904], "Must never touch parent shell 900 or sibling 902")
    }

    private static func checkPauseAndResumeWithLateFork() async {
        let adapter = FakeProcessAdapter([
            .init(pid: 100, ppid: 1, pgid: 100, birth: 10),
            .init(pid: 101, ppid: 100, pgid: 100, birth: 11)
        ])
        // Simulate child 102 forked right before SIGSTOP landed on 100.
        adapter.onPauseFirstScanInject = .init(pid: 102, ppid: 100, pgid: 100, birth: 12)
        let controller = ProcessController(adapter: adapter)

        let paused = await controller.pauseTree(root: ProcessTarget(pid: 100, birth: 10))
        precondition(paused == .changed(count: 3), "Pause rescan must catch late-forked child 102")
        precondition(adapter.stoppedPIDs() == [100, 101, 102])

        let resumed = await controller.resumeTree(root: ProcessTarget(pid: 100, birth: 10))
        precondition(resumed == .changed(count: 3))
        precondition(adapter.stoppedPIDs().isEmpty)
    }

    private static func checkGracefulStopWithStubbornChildEscalation() async {
        let adapter = FakeProcessAdapter([
            .init(pid: 200, ppid: 1, pgid: 200, birth: 20),
            // Child ignores SIGTERM -> must be escalated to SIGKILL after root exits!
            .init(pid: 201, ppid: 200, pgid: 200, birth: 21, ignoresSIGTERM: true),
            // Unrelated process must stay untouched.
            .init(pid: 888, ppid: 1, pgid: 888, birth: 88)
        ])
        let controller = ProcessController(adapter: adapter)
        let outcome = await controller.stopProcessTree(root: ProcessTarget(pid: 200, birth: 20))
        precondition(outcome == .completed(stoppedCount: 1, remainingCount: 0), "Unexpected outcome: \(outcome)")
        precondition(adapter.alivePIDs() == [888], "Stubborn child 201 must be escalated to SIGKILL, leaving 888 alive")
    }

    private static func checkForceKillCrushesRespawnAndFreezesFirst() async {
        let respawned = FakeProcessAdapter.Proc(
            pid: 305, ppid: 1, pgid: 305, birth: 35, appPath: "/Applications/IDE.app"
        )
        let adapter = FakeProcessAdapter([
            .init(pid: 300, ppid: 1, pgid: 300, birth: 30, appPath: "/Applications/IDE.app", ignoresSIGTERM: true),
            .init(pid: 301, ppid: 300, pgid: 300, birth: 31, appPath: "/Applications/IDE.app", ignoresSIGTERM: true)
        ])
        adapter.respawnsOnKill[301] = respawned
        let controller = ProcessController(adapter: adapter)
        let outcome = await controller.forceKillTree(
            roots: [300], bundlePath: "/Applications/IDE.app", includeBundleHelpers: true
        )
        precondition(outcome == .completed(stoppedCount: 3, remainingCount: 0), "Multi-wave kill must crush respawned 305: \(outcome)")
        precondition(adapter.alivePIDs().isEmpty)
        // Verify SIGSTOP was sent before SIGKILL for root 300.
        let firstStop = adapter.signals.firstIndex { $0.pid == 300 && $0.sig == SIGSTOP }
        let firstKill = adapter.signals.firstIndex { $0.pid == 300 && $0.sig == SIGKILL }
        precondition(firstStop != nil && firstKill != nil && firstStop! < firstKill!)
    }

    private static func checkForceQuitCancelsInFlightGracefulQuit() async {
        let adapter = FakeProcessAdapter([
            .init(pid: 400, ppid: 1, pgid: 400, birth: 40, appPath: "/Applications/Stuck.app", ignoresSIGTERM: true),
            .init(pid: 401, ppid: 400, pgid: 400, birth: 41, appPath: "/Applications/Stuck.app", ignoresSIGTERM: true)
        ])
        adapter.sleepDelayNanos = 15_000_000 // 15ms per sleep tick
        let controller = ProcessController(adapter: adapter)

        // Start a graceful Quit that waits on stuck root 400.
        let quitTask = Task {
            await controller.quitAppTree(
                roots: [400],
                bundlePath: "/Applications/Stuck.app",
                includeBundleHelpers: true,
                onBeforeWait: { true },
                activeRootPIDs: { [400] }
            )
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        let busyBeforeForce = await controller.isBusy
        precondition(busyBeforeForce)

        // Force Quit must atomically cancel the graceful Quit and kill the tree without clobbering activeID!
        let forceOutcome = await controller.forceKillTree(
            roots: [400], bundlePath: "/Applications/Stuck.app", includeBundleHelpers: true
        )
        let quitOutcome = await quitTask.value
        precondition(quitOutcome == .cancelled, "Stuck graceful Quit must cancel cleanly on Force override: \(quitOutcome)")
        precondition(forceOutcome == .completed(stoppedCount: 2, remainingCount: 0))
        let busyAfterForce = await controller.isBusy
        precondition(!busyAfterForce, "Controller must be idle after force teardown finishes")
        precondition(adapter.alivePIDs().isEmpty)
    }
}
