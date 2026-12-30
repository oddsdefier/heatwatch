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
        var inCompanionContainer: Bool = false
        var launchdLabel: String? = nil
        var bootoutAllowed: Bool = true
        var alive: Bool = true
        var stopped: Bool = false
        var ignoresSIGTERM: Bool = false
    }

    private let lock = NSLock()
    private var procs: [Int32: Proc] = [:]
    var respawnsOnKill: [Int32: Proc] = [:]
    var signals: [(pid: Int32, sig: Int32)] = []
    var bootedOutLabels: [String] = []
    var onPauseFirstScanInject: Proc? = nil
    private var captureCount = 0
    var sleepDelayNanos: UInt64 = 0
    private var onSleepEntered: CheckedContinuation<Void, Never>?
    private var blockSleepContinuation: CheckedContinuation<Void, Never>?
    var blockOnFirstSleep = false
    private var blockedOnce = false

    init(_ initial: [Proc]) {
        for p in initial { procs[p.pid] = p }
    }

    func waitUntilSleepEntered() async {
        await withCheckedContinuation { cont in
            let alreadyBlocked = lock.withLock { () -> Bool in
                if blockSleepContinuation != nil { return true }
                onSleepEntered = cont
                return false
            }
            if alreadyBlocked { cont.resume() }
        }
    }

    func releaseBlockedSleep() {
        let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            let c = blockSleepContinuation
            blockSleepContinuation = nil
            return c
        }
        cont?.resume()
    }

    func selfPID() -> Int32 { 99999 }
    func selfPGID() -> Int32 { 77777 }

    func captureUserTree(targetBundle: String?, bundleIdentifier: String?) async -> [ProcessTreeNode] {
        captureSync(targetBundle: targetBundle, bundleIdentifier: bundleIdentifier)
    }

    private func captureSync(targetBundle: String?, bundleIdentifier: String?) -> [ProcessTreeNode] {
        lock.withLock {
            captureCount += 1
            if captureCount == 2, let late = onPauseFirstScanInject {
                procs[late.pid] = late
                onPauseFirstScanInject = nil
            }
            return procs.values.filter(\.alive).map { p in
                ProcessTreeNode(
                    pid: p.pid, ppid: p.ppid, pgid: p.pgid, birth: p.birth,
                    applicationPath: targetBundle != nil ? p.appPath : nil,
                    inCompanionContainer: bundleIdentifier != nil && p.inCompanionContainer
                )
            }
        }
    }

    func userLaunchdLabelsByPID() async -> [Int32: String] {
        lock.withLock {
            var labels: [Int32: String] = [:]
            for p in procs.values where p.alive {
                if let label = p.launchdLabel {
                    labels[p.pid] = label
                }
            }
            return labels
        }
    }

    func bootoutUserLaunchAgent(label: String) async -> Bool {
        lock.withLock {
            let matching = procs.values.filter { $0.alive && $0.launchdLabel == label }
            guard !matching.isEmpty else { return false }
            guard matching.allSatisfy(\.bootoutAllowed) else { return false }
            bootedOutLabels.append(label)
            for p in matching {
                var dead = p
                dead.alive = false
                procs[p.pid] = dead
                respawnsOnKill.removeValue(forKey: p.pid)
            }
            return true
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
        let shouldBlock = lock.withLock { () -> Bool in
            guard blockOnFirstSleep, !blockedOnce else { return false }
            blockedOnce = true
            return true
        }
        if shouldBlock {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let result = lock.withLock { () -> (cancelled: Bool, waiter: CheckedContinuation<Void, Never>?) in
                        if Task.isCancelled { return (true, nil) }
                        blockSleepContinuation = cont
                        let waiter = onSleepEntered
                        onSleepEntered = nil
                        return (false, waiter)
                    }
                    if result.cancelled {
                        cont.resume()
                    } else {
                        result.waiter?.resume()
                    }
                }
            } onCancel: {
                self.releaseBlockedSleep()
            }
            return
        }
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
        checkCompanionAndLaunchctlParsing()
        await checkPauseAndResumeWithLateFork()
        await checkGracefulStopWithStubbornChildEscalation()
        await checkAccessoryQuitEscalatesToSIGTERMAndSweepsCompanion()
        await checkForceKillCrushesRespawnAndFreezesFirst()
        await checkForceKillBootsOutLaunchAgentAndReportsProtectedLoginItem()
        await checkForceQuitCancelsInFlightGracefulQuit()
        await checkCancelledForceKillDoesNotLeaveFrozen()
        await checkPIDReuseRejectionAndBusySemantics()
        print("Passed ProcessController graph, companion, launchd bootout, accessory SIGTERM, pause/resume, respawn kill, and force-override checks.")
    }

    private static func checkCompanionAndLaunchctlParsing() {
        let home = "/Users/tester"
        precondition(LiveProcessAdapter.isExecutableInCompanionContainer(
            "/Users/tester/Library/Application Support/com.example.app/Server.app/Contents/MacOS/server",
            bundleIdentifier: "com.example.app",
            homeDirectory: home
        ))
        precondition(!LiveProcessAdapter.isExecutableInCompanionContainer(
            "/Users/tester/Library/Application Support/com.other.app/server",
            bundleIdentifier: "com.example.app",
            homeDirectory: home
        ))
        precondition(!LiveProcessAdapter.isExecutableInCompanionContainer(
            "/Users/tester/Library/Application Support/../etc/passwd",
            bundleIdentifier: "../etc",
            homeDirectory: home
        ))

        let sampleList = """
        PID\tStatus\tLabel
        1414\t0\tnet.freemacsoft.AppCleaner-SmartDelete
        1501\t0\t  com.superlogical.rex.server.abc123\u{0020}\u{0020}
        1278\t0\tapplication.io.tailscale.ipn.macsys.123.456
        999\t0\tcom.apple.Finder
        998\t0\tCOM.APPLE.Spotlight
        997\t0\t-leading.dash.agent
        996\t0\tbad\u{0007}control
        -\t0\tcom.example.notrunning
        """
        let parsed = LiveProcessAdapter.parseLaunchctlList(sampleList)
        precondition(parsed[1414] == "net.freemacsoft.AppCleaner-SmartDelete")
        precondition(parsed[1501] == "com.superlogical.rex.server.abc123")
        precondition(parsed[1278] == nil, "application.* launchd wrappers must not be treated as LaunchAgents")
        precondition(parsed[999] == nil && parsed[998] == nil, "com.apple.* jobs must never be targeted (case-insensitive)")
        precondition(parsed[997] == nil && parsed[996] == nil, "Unsafe launchd labels with leading dash or control chars must be rejected")

        let nodes = [
            ProcessTreeNode(pid: 700, ppid: 1, pgid: 700, birth: 70, applicationPath: "/Applications/Rex.app"),
            ProcessTreeNode(pid: 701, ppid: 1, pgid: 701, birth: 71, applicationPath: nil, inCompanionContainer: true),
            ProcessTreeNode(pid: 702, ppid: 701, pgid: 701, birth: 72, applicationPath: nil, inCompanionContainer: false),
            ProcessTreeNode(pid: 703, ppid: 1, pgid: 703, birth: 73, applicationPath: nil, inCompanionContainer: false)
        ]
        let found = ProcessController.terminationTargets(
            roots: [700], bundlePath: "/Applications/Rex.app", includeBundleHelpers: true, in: nodes
        )
        precondition(found.map(\.pid) == [701, 702], "Companion daemon 701 and its child 702 must be included, never unrelated 703")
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
        precondition(outcome == .completed(stoppedCount: 1, remainingCount: 0, respawnedLaunchdLabels: []), "Unexpected outcome: \(outcome)")
        precondition(adapter.alivePIDs() == [888], "Stubborn child 201 must be escalated to SIGKILL, leaving 888 alive")
    }

    private static func checkAccessoryQuitEscalatesToSIGTERMAndSweepsCompanion() async {
        // Windowless/accessory app root 610 ignores AppKit terminate() but exits cleanly on SIGTERM;
        // detached companion daemon 611 in Application Support/<bundleID> is backed by a user LaunchAgent.
        let adapter = FakeProcessAdapter([
            .init(pid: 610, ppid: 1, pgid: 610, birth: 60, appPath: "/Applications/Accessory.app"),
            .init(pid: 611, ppid: 1, pgid: 611, birth: 61, appPath: nil, inCompanionContainer: true,
                  launchdLabel: "com.example.accessory.agent", bootoutAllowed: true)
        ])
        let controller = ProcessController(adapter: adapter)
        let outcome = await controller.quitAppTree(
            roots: [610],
            bundlePath: "/Applications/Accessory.app",
            bundleIdentifier: "com.example.accessory",
            includeBundleHelpers: true,
            shouldEscalateRootsToSIGTERM: { _ in true },
            onBeforeWait: { true },
            activeRootPIDs: { adapter.alivePIDs().contains(610) ? [610] : [] }
        )
        precondition(outcome == .completed(stoppedCount: 1, remainingCount: 0, respawnedLaunchdLabels: []),
                     "Windowless/accessory Quit must escalate to SIGTERM and sweep companion LaunchAgent: \(outcome)")
        precondition(adapter.alivePIDs().isEmpty)
        precondition(adapter.bootedOutLabels == ["com.example.accessory.agent"])

        // Root with visible window (shouldEscalateRootsToSIGTERM == false) must NOT get SIGTERM;
        // instead onStillOpenAfterGrace fires and Quit reports .stillOpen.
        let adapter2 = FakeProcessAdapter([
            .init(pid: 620, ppid: 1, pgid: 620, birth: 62, appPath: "/Applications/Editor.app")
        ])
        final class Flag: @unchecked Sendable { var nudged = false }
        let flag = Flag()
        let controller2 = ProcessController(adapter: adapter2)
        let outcome2 = await controller2.quitAppTree(
            roots: [620],
            bundlePath: "/Applications/Editor.app",
            includeBundleHelpers: true,
            shouldEscalateRootsToSIGTERM: { _ in false },
            onBeforeWait: { true },
            onStillOpenAfterGrace: { flag.nudged = true },
            activeRootPIDs: { adapter2.alivePIDs().contains(620) ? [620] : [] }
        )
        precondition(outcome2 == .stillOpen, "Visible-window app holding open must return .stillOpen: \(outcome2)")
        precondition(flag.nudged, "onStillOpenAfterGrace must activate the visible app for any save prompt")
        precondition(!adapter2.signals.contains { $0.pid == 620 && $0.sig == SIGTERM },
                     "Visible-window app must not be killed with SIGTERM during normal Quit")
    }

    private static func checkForceKillBootsOutLaunchAgentAndReportsProtectedLoginItem() async {
        // Case 1: Bootout-able LaunchAgent must be unloaded so it does NOT respawn.
        let respawnIfNotBootedOut = FakeProcessAdapter.Proc(
            pid: 752, ppid: 1, pgid: 752, birth: 75, inCompanionContainer: true,
            launchdLabel: "com.example.daemon"
        )
        let adapter1 = FakeProcessAdapter([
            .init(pid: 750, ppid: 1, pgid: 750, birth: 70, appPath: "/Applications/Rex.app"),
            .init(pid: 751, ppid: 1, pgid: 751, birth: 71, inCompanionContainer: true,
                  launchdLabel: "com.example.daemon", bootoutAllowed: true)
        ])
        adapter1.respawnsOnKill[751] = respawnIfNotBootedOut
        let controller1 = ProcessController(adapter: adapter1)
        let outcome1 = await controller1.forceKillTree(
            roots: [750], bundlePath: "/Applications/Rex.app",
            bundleIdentifier: "com.example.rex", includeBundleHelpers: true
        )
        precondition(outcome1 == .completed(stoppedCount: 2, remainingCount: 0, respawnedLaunchdLabels: []),
                     "Booted-out LaunchAgent must stay dead: \(outcome1)")
        precondition(adapter1.alivePIDs().isEmpty)
        precondition(adapter1.bootedOutLabels == ["com.example.daemon"])

        // Case 2: Protected macOS Login Item (bootout denied) respawns -> must surface label honestly.
        let loginRespawn = FakeProcessAdapter.Proc(
            pid: 762, ppid: 1, pgid: 762, birth: 82, appPath: "/Applications/HelperApp.app",
            launchdLabel: "net.example.LoginItem", bootoutAllowed: false
        )
        let adapter2 = FakeProcessAdapter([
            .init(pid: 761, ppid: 1, pgid: 761, birth: 81, appPath: "/Applications/HelperApp.app",
                  launchdLabel: "net.example.LoginItem", bootoutAllowed: false)
        ])
        adapter2.respawnsOnKill[761] = loginRespawn
        let controller2 = ProcessController(adapter: adapter2)
        let outcome2 = await controller2.forceKillTree(
            roots: [761], bundlePath: "/Applications/HelperApp.app", includeBundleHelpers: true
        )
        // Wave 0 kills 761 and spawns 762. Wave 1 kills 762 cleanly with no further respawn.
        precondition(outcome2 == .completed(stoppedCount: 2, remainingCount: 0, respawnedLaunchdLabels: []),
                     "Single respawn should finish cleanly on wave 1: \(outcome2)")

        let loginRespawn2 = FakeProcessAdapter.Proc(
            pid: 763, ppid: 1, pgid: 763, birth: 83, appPath: "/Applications/HelperApp.app",
            launchdLabel: "net.example.LoginItem", bootoutAllowed: false
        )
        let loginRespawn3 = FakeProcessAdapter.Proc(
            pid: 764, ppid: 1, pgid: 764, birth: 84, appPath: "/Applications/HelperApp.app",
            launchdLabel: "net.example.LoginItem", bootoutAllowed: false
        )
        let adapter3 = FakeProcessAdapter([
            .init(pid: 761, ppid: 1, pgid: 761, birth: 81, appPath: "/Applications/HelperApp.app",
                  launchdLabel: "net.example.LoginItem", bootoutAllowed: false)
        ])
        adapter3.respawnsOnKill[761] = loginRespawn
        adapter3.respawnsOnKill[762] = loginRespawn2
        adapter3.respawnsOnKill[763] = loginRespawn3
        let controller3 = ProcessController(adapter: adapter3)
        let outcome3 = await controller3.forceKillTree(
            roots: [761], bundlePath: "/Applications/HelperApp.app", includeBundleHelpers: true
        )
        precondition(outcome3 == .completed(stoppedCount: 3, remainingCount: 1, respawnedLaunchdLabels: ["net.example.LoginItem"]),
                     "Protected Login Item respawn must be reported honestly: \(outcome3)")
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
        adapter.blockOnFirstSleep = true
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
        await adapter.waitUntilSleepEntered()
        let busyBeforeForce = await controller.isBusy
        precondition(busyBeforeForce)

        // A second graceful action while busy must return .busy without interrupting the active one.
        let secondGraceful = await controller.stopProcessTree(root: ProcessTarget(pid: 400, birth: 40))
        precondition(secondGraceful == .busy, "Second graceful action while busy must return .busy: \(secondGraceful)")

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

    private static func checkCancelledForceKillDoesNotLeaveFrozen() async {
        // Superseding a forceKillTree while wave 0 is inside onForceTerminateRoots (after SIGSTOP)
        // must still finish SIGKILL on the already-frozen targets rather than leaving them suspended.
        let adapter = FakeProcessAdapter([
            .init(pid: 600, ppid: 1, pgid: 600, birth: 60),
            .init(pid: 601, ppid: 600, pgid: 600, birth: 61),
            .init(pid: 610, ppid: 1, pgid: 610, birth: 70)
        ])
        let controller = ProcessController(adapter: adapter)
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()

        let firstForce = Task {
            await controller.forceKillTree(
                roots: [600],
                bundlePath: nil,
                includeBundleHelpers: false,
                onForceTerminateRoots: {
                    entered.continuation.yield()
                    entered.continuation.finish()
                    for await _ in release.stream { break }
                }
            )
        }
        for await _ in entered.stream { break }

        // Start a superseding Force Quit on an unrelated tree (PID 610), cancelling the first one.
        let secondForce = Task {
            await controller.forceKillTree(roots: [610], bundlePath: nil, includeBundleHelpers: false)
        }
        await Task.yield()
        release.continuation.yield()
        release.continuation.finish()

        let firstOutcome = await firstForce.value
        let secondOutcome = await secondForce.value
        precondition(firstOutcome == .cancelled, "Superseded forceKillTree must report .cancelled: \(firstOutcome)")
        precondition(secondOutcome == .completed(stoppedCount: 1, remainingCount: 0),
                     "Superseding forceKillTree must still complete: \(secondOutcome)")
        precondition(adapter.alivePIDs().isEmpty,
                     "Cancelled forceKillTree must never leave already-SIGSTOPped processes alive/frozen: \(adapter.alivePIDs())")
    }

    private static func checkPIDReuseRejectionAndBusySemantics() async {
        // PID 500 was reused with birth 999 and spawned child 501. Stale birth 50 must not expand or signal.
        let adapter = FakeProcessAdapter([
            .init(pid: 500, ppid: 1, pgid: 500, birth: 999),
            .init(pid: 501, ppid: 500, pgid: 500, birth: 1000)
        ])
        let controller = ProcessController(adapter: adapter)
        let staleRoot = ProcessTarget(pid: 500, birth: 50)

        let paused = await controller.pauseTree(root: staleRoot)
        precondition(paused == .alreadyExited, "Stale birth pauseTree must return .alreadyExited: \(paused)")
        let resumed = await controller.resumeTree(root: staleRoot)
        precondition(resumed == .alreadyExited, "Stale birth resumeTree must return .alreadyExited: \(resumed)")
        let stopped = await controller.stopProcessTree(root: staleRoot)
        precondition(stopped == .completed(stoppedCount: 0, remainingCount: 0), "Stale birth stopProcessTree must return zero-work completion: \(stopped)")
        let forceKilled = await controller.forceKillTree(
            roots: [500], explicitTargets: [staleRoot], bundlePath: nil, includeBundleHelpers: false
        )
        precondition(forceKilled == .completed(stoppedCount: 0, remainingCount: 0), "Stale birth forceKillTree must return zero-work completion: \(forceKilled)")
        precondition(adapter.signals.isEmpty && adapter.alivePIDs() == [500, 501],
                     "Reused PID and its children must never receive signals on birth mismatch")
    }
}
