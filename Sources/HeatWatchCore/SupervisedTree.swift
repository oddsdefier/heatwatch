import Foundation
import Darwin

/// Controls the process tree of one supervised command.
/// The run loop and the signal handler use it from different threads, so one lock orders every operation.
public final class SupervisedTree: @unchecked Sendable {
    private let rootPID: Int32
    private let adapter: any ProcessAdapter
    private let capture: @Sendable () -> [ProcessTreeNode]
    private let lock = NSLock()
    private var rootTarget: ProcessTarget?
    private var ownedPGIDs: Set<Int32>
    private var isTerminating = false

    /// `capture` reads the current process tree of this user. The run loop is synchronous, so the read is too.
    public init(
        rootPID: Int32,
        adapter: any ProcessAdapter,
        capture: @escaping @Sendable () -> [ProcessTreeNode]
    ) {
        self.rootPID = rootPID
        self.adapter = adapter
        self.capture = capture
        ownedPGIDs = [rootPID]
        lock.withLock { captureRoot(in: capture()) }
    }

    /// Returns true when the change took effect. A restore with a refused process returns false.
    public func setThrottled(_ enabled: Bool) -> Bool {
        lock.withLock {
            let outcomes = currentTargets().map {
                adapter.setBackgroundThrottle(pid: $0.pid, birth: $0.birth, enabled: enabled)
            }
            return tookEffect(outcomes, needsAll: !enabled)
        }
    }

    /// Returns true when the change took effect. A resume with a refused process returns false.
    /// A pause after `terminate()` does nothing, because a stopped process cannot exit.
    public func setPaused(_ paused: Bool) -> Bool {
        lock.withLock {
            if paused && isTerminating { return false }
            let outcomes = currentTargets().map {
                adapter.signal(pid: $0.pid, birth: $0.birth, signal: paused ? SIGSTOP : SIGCONT)
            }
            return tookEffect(outcomes, needsAll: !paused)
        }
    }

    public func terminate() {
        lock.withLock {
            isTerminating = true
            for target in currentTargets() {
                _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGCONT)
                _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGTERM)
            }
        }
    }

    private func tookEffect(_ outcomes: [SignalOutcome], needsAll: Bool) -> Bool {
        outcomes.contains(.sent) && !(needsAll && outcomes.contains(.failed))
    }

    private func captureRoot(in nodes: [ProcessTreeNode]) {
        guard rootTarget == nil, let match = nodes.first(where: { $0.pid == rootPID }) else { return }
        rootTarget = ProcessTarget(pid: match.pid, birth: match.birth)
    }

    private func currentTargets() -> [ProcessTarget] {
        let nodes = capture()
        captureRoot(in: nodes)
        var targets = Set(ProcessController.terminationTargets(
            roots: [rootPID],
            bundlePath: nil,
            includeBundleHelpers: false,
            in: nodes,
            includeRoots: true,
            excludedPGID: adapter.selfPGID(),
            extraOwnedPGIDs: ownedPGIDs
        ))
        if let rootTarget, adapter.isAlive(pid: rootTarget.pid, birth: rootTarget.birth) {
            targets.insert(rootTarget)
        }
        ownedPGIDs.formUnion(targets.map(\.pid))
        return Array(targets)
    }
}
