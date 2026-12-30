import Foundation
import Darwin

/// Controls the process tree of one supervised command.
/// The run loop and the signal handler use it from different threads, so one lock orders every operation.
public final class SupervisedTree: @unchecked Sendable {
    private enum PGIDOwner {
        case pendingRoot
        case leader(UInt64)
        case leaderless
    }

    private let rootPID: Int32
    private let adapter: any ProcessAdapter
    private let capture: @Sendable () -> [ProcessTreeNode]
    private let lock = NSLock()
    private var rootTarget: ProcessTarget?
    private var ownedPGIDLeaders: [Int32: PGIDOwner]
    private var knownTargets: Set<ProcessTarget> = []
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
        ownedPGIDLeaders = [rootPID: .pendingRoot]
        lock.withLock { captureRoot(in: capture()) }
    }

    /// Returns true when the change took effect. A restore with a refused process returns false.
    public func setThrottled(_ enabled: Bool) -> Bool {
        lock.withLock {
            if enabled && isTerminating { return false }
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
            let targets = currentTargets()
            let ordered: [ProcessTarget]
            if paused, let root = rootTarget {
                ordered = targets.sorted { ($0 == root ? 0 : 1) < ($1 == root ? 0 : 1) }
            } else {
                ordered = targets
            }
            var outcomes = ordered.map {
                adapter.signal(pid: $0.pid, birth: $0.birth, signal: paused ? SIGSTOP : SIGCONT)
            }
            if paused {
                let firstPass = Set(ordered)
                let late = currentTargets().filter { !firstPass.contains($0) }
                for target in late {
                    outcomes.append(adapter.signal(pid: target.pid, birth: target.birth, signal: SIGSTOP))
                }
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
        let target = ProcessTarget(pid: match.pid, birth: match.birth)
        rootTarget = target
        knownTargets.insert(target)
        if rootPID > 1 && rootPID != adapter.selfPGID() {
            ownedPGIDLeaders[rootPID] = .leader(target.birth)
        }
    }

    private func currentTargets() -> [ProcessTarget] {
        let rawNodes = capture()
        captureRoot(in: rawNodes)

        let selfPID = adapter.selfPID()
        let selfPGID = adapter.selfPGID()
        let rootAlive: Bool
        let filteredNodes: [ProcessTreeNode]
        if let rootTarget {
            rootAlive = adapter.isAlive(pid: rootTarget.pid, birth: rootTarget.birth)
            filteredNodes = rawNodes.filter { !($0.pid == rootPID && $0.birth != rootTarget.birth) }
        } else {
            rootAlive = true
            filteredNodes = rawNodes
        }

        // Track raw PID births before filtering so a recycled root PID invalidates its PGID too.
        var rawBirthByPID: [Int32: UInt64] = [:]
        rawBirthByPID.reserveCapacity(rawNodes.count)
        for node in rawNodes where node.pid > 1 && node.pid != selfPID {
            rawBirthByPID[node.pid] = node.birth
        }

        knownTargets = knownTargets.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
        var membersByPGID: [Int32: [ProcessTreeNode]] = [:]
        var liveNodesByTarget: [ProcessTarget: ProcessTreeNode] = [:]
        liveNodesByTarget.reserveCapacity(filteredNodes.count)
        for node in filteredNodes where node.pid > 1 && node.pid != selfPID {
            liveNodesByTarget[ProcessTarget(pid: node.pid, birth: node.birth)] = node
            if node.pgid > 1 && node.pgid != selfPGID {
                membersByPGID[node.pgid, default: []].append(node)
            }
        }
        for target in knownTargets {
            if let node = liveNodesByTarget[target], node.pgid > 1, node.pgid != selfPGID,
               ownedPGIDLeaders[node.pgid] == nil {
                ownedPGIDLeaders[node.pgid] = rawBirthByPID[node.pgid].map(PGIDOwner.leader) ?? .leaderless
            }
        }

        // Retain a tracked PGID while its leader is alive (matching birth) or while it remains a
        // non-empty leaderless group without PID reuse; drop empty or recycled groups immediately.
        ownedPGIDLeaders = ownedPGIDLeaders.filter { pgid, owner in
            guard pgid > 1 && pgid != selfPGID else { return false }
            switch owner {
            case .pendingRoot:
                return rootTarget == nil
            case .leader(let leaderBirth):
                if let liveBirth = rawBirthByPID[pgid] {
                    return liveBirth == leaderBirth
                }
                if adapter.isAlive(pid: pgid, birth: leaderBirth) {
                    return true
                }
                return !(membersByPGID[pgid]?.isEmpty ?? true)
            case .leaderless:
                if rawBirthByPID[pgid] != nil {
                    return false
                }
                return !(membersByPGID[pgid]?.isEmpty ?? true)
            }
        }

        var targets = Set(ProcessController.terminationTargets(
            roots: rootAlive ? [rootPID] : [],
            bundlePath: nil,
            includeBundleHelpers: false,
            in: filteredNodes,
            includeRoots: true,
            excludedPID: selfPID,
            excludedPGID: selfPGID,
            extraOwnedPGIDs: Set(ownedPGIDLeaders.keys)
        ))
        if let rootTarget, rootAlive {
            targets.insert(rootTarget)
        }
        targets.formUnion(knownTargets)
        knownTargets.formUnion(targets)
        for target in targets where target.pid > 1 && target.pid != selfPGID {
            ownedPGIDLeaders[target.pid] = .leader(target.birth)
        }
        return Array(targets)
    }
}
