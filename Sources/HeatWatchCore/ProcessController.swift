import Foundation
import Darwin
import Hardware

public struct ProcessTreeNode: Equatable, Hashable, Sendable {
    public let pid: Int32
    public let ppid: Int32
    public let pgid: Int32
    public let birth: UInt64
    public let applicationPath: String?

    public init(pid: Int32, ppid: Int32, pgid: Int32 = 0, birth: UInt64, applicationPath: String? = nil) {
        self.pid = pid
        self.ppid = ppid
        self.pgid = pgid
        self.birth = birth
        self.applicationPath = applicationPath
    }
}

public struct ProcessTarget: Equatable, Hashable, Sendable {
    public let pid: Int32
    public let birth: UInt64

    public init(pid: Int32, birth: UInt64) {
        self.pid = pid
        self.birth = birth
    }
}

public enum SignalOutcome: Equatable, Sendable {
    case sent
    case gone
    case failed
}

public enum PauseOutcome: Equatable, Sendable {
    case changed(count: Int)
    case alreadyExited
    case failed
}

public enum TeardownOutcome: Equatable, Sendable {
    case completed(stoppedCount: Int, remainingCount: Int)
    case stillOpen
    case busy
    case cancelled
}

/// Narrow OS adapter seam behind ProcessController. Two adapters: LiveProcessAdapter and FakeProcessAdapter.
public protocol ProcessAdapter: Sendable {
    func captureUserTree(targetBundle: String?) async -> [ProcessTreeNode]
    func isAlive(pid: Int32, birth: UInt64) -> Bool
    func signal(pid: Int32, birth: UInt64, signal: Int32) -> SignalOutcome
    func selfPID() -> Int32
    func selfPGID() -> Int32
    func sleep(milliseconds: Int) async
}

public struct LiveProcessAdapter: ProcessAdapter {
    public init() {}

    public func captureUserTree(targetBundle: String?) async -> [ProcessTreeNode] {
        await Task.detached(priority: .userInitiated) {
            Self.captureSync(targetBundle: targetBundle)
        }.value
    }

    public func isAlive(pid: Int32, birth: UInt64) -> Bool {
        hw_process_alive(pid, birth) == 1
    }

    public func signal(pid: Int32, birth: UInt64, signal: Int32) -> SignalOutcome {
        let result = hw_signal_verified(pid, birth, signal)
        if result == 1 { return .sent }
        if result == 0 { return .gone }
        return .failed
    }

    public func selfPID() -> Int32 {
        ProcessInfo.processInfo.processIdentifier
    }

    public func selfPGID() -> Int32 {
        getpgrp()
    }

    public func sleep(milliseconds: Int) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    private static func captureSync(targetBundle: String?) -> [ProcessTreeNode] {
        var pointer: UnsafeMutablePointer<HWProcessNode>?
        let count = hw_user_process_tree(&pointer)
        guard count >= 0, let pointer else { return [] }
        defer { hw_free_tree(pointer) }
        var buffer = [CChar](repeating: 0, count: 4096)
        return (0..<Int(count)).map { index in
            let entry = pointer[index]
            var appPath: String?
            if let targetBundle {
                let len = hw_process_path(entry.pid, &buffer, UInt32(buffer.count))
                if len > 0 {
                    let path = String(decoding: buffer.prefix(Int(len)).map(UInt8.init(bitPattern:)), as: UTF8.self)
                    if let rawApp = SamplingCatalog.applicationPath(for: path) {
                        appPath = rawApp == targetBundle ? rawApp : canonicalPath(URL(fileURLWithPath: rawApp))
                    }
                }
            }
            return ProcessTreeNode(
                pid: entry.pid,
                ppid: entry.ppid,
                pgid: entry.pgid,
                birth: entry.birth,
                applicationPath: appPath
            )
        }
    }

    public static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }
}

/// Deep process-tree teardown module owning graph discovery, pause/resume, graceful stop,
/// multi-wave freeze-rescan-kill, and single-flight cancellation/force-override.
public actor ProcessController {
    private let adapter: any ProcessAdapter
    private var activeTask: Task<TeardownOutcome, Never>?
    private var activeID: UUID?

    public init(adapter: any ProcessAdapter = LiveProcessAdapter()) {
        self.adapter = adapter
    }

    public var isBusy: Bool { activeTask != nil }

    public nonisolated func canSignal(pid: Int32, birth: UInt64, isOwnUser: Bool, isSystem: Bool) -> Bool {
        pid > 1 && birth != 0 && isOwnUser && !isSystem && pid != adapter.selfPID()
    }

    public func previewDescendants(
        roots: Set<Int32>,
        bundlePath: String?,
        includeBundleHelpers: Bool
    ) async -> [ProcessTarget] {
        let nodes = await adapter.captureUserTree(targetBundle: includeBundleHelpers ? bundlePath : nil)
        return Self.terminationTargets(
            roots: roots,
            bundlePath: bundlePath,
            includeBundleHelpers: includeBundleHelpers,
            in: nodes,
            includeRoots: false,
            excludedPGID: adapter.selfPGID(),
            extraOwnedPGIDs: roots
        )
    }

    /// Freezes the target process and all verified same-user descendants (rescanning once for late forks).
    public func pauseTree(root: ProcessTarget) async -> PauseOutcome {
        let selfPGID = adapter.selfPGID()
        var tracked = Set([root])
        var ownedPGIDs: Set<Int32> = [root.pid]
        let firstNodes = await adapter.captureUserTree(targetBundle: nil)
        tracked.formUnion(Self.terminationTargets(
            roots: [root.pid], bundlePath: nil, includeBundleHelpers: false,
            in: firstNodes, includeRoots: true, excludedPGID: selfPGID, extraOwnedPGIDs: ownedPGIDs
        ))
        ownedPGIDs.formUnion(tracked.map(\.pid))

        var pausedCount = 0
        for target in tracked {
            if adapter.signal(pid: target.pid, birth: target.birth, signal: SIGSTOP) == .sent {
                pausedCount += 1
            }
        }
        let secondNodes = await adapter.captureUserTree(targetBundle: nil)
        let lateTargets = Self.terminationTargets(
            roots: [root.pid], bundlePath: nil, includeBundleHelpers: false,
            in: secondNodes, includeRoots: true, excludedPGID: selfPGID, extraOwnedPGIDs: ownedPGIDs
        )
        for target in lateTargets where !tracked.contains(target) {
            if adapter.signal(pid: target.pid, birth: target.birth, signal: SIGSTOP) == .sent {
                pausedCount += 1
            }
        }
        if pausedCount > 0 { return .changed(count: pausedCount) }
        return adapter.isAlive(pid: root.pid, birth: root.birth) ? .failed : .alreadyExited
    }

    /// Resumes the target process and all verified same-user descendants.
    public func resumeTree(root: ProcessTarget) async -> PauseOutcome {
        let selfPGID = adapter.selfPGID()
        let nodes = await adapter.captureUserTree(targetBundle: nil)
        var targets = Set(Self.terminationTargets(
            roots: [root.pid], bundlePath: nil, includeBundleHelpers: false,
            in: nodes, includeRoots: true, excludedPGID: selfPGID, extraOwnedPGIDs: [root.pid]
        ))
        targets.insert(root)
        var resumedCount = 0
        for target in targets {
            if adapter.signal(pid: target.pid, birth: target.birth, signal: SIGCONT) == .sent {
                resumedCount += 1
            }
        }
        if resumedCount > 0 { return .changed(count: resumedCount) }
        return adapter.isAlive(pid: root.pid, birth: root.birth) ? .failed : .alreadyExited
    }

    /// Graceful SIGCONT+SIGTERM stop across a CLI process tree, escalating leftover children after root exits.
    public func stopProcessTree(root: ProcessTarget) async -> TeardownOutcome {
        guard activeTask == nil else { return .busy }
        return await runSingleFlight(cancelExisting: false) { [self] in
            let selfPGID = adapter.selfPGID()
            let initialNodes = await adapter.captureUserTree(targetBundle: nil)
            var tracked = Set(Self.terminationTargets(
                roots: [root.pid], bundlePath: nil, includeBundleHelpers: false,
                in: initialNodes, includeRoots: true, excludedPGID: selfPGID, extraOwnedPGIDs: [root.pid]
            ))
            tracked.insert(root)
            var ownedPGIDs = Set(tracked.map(\.pid))

            for target in tracked {
                _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGCONT)
                _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGTERM)
            }

            for tick in 0..<18 {
                if Task.isCancelled { return .cancelled }
                let rootAlive = adapter.isAlive(pid: root.pid, birth: root.birth)
                let anyAlive = tracked.contains { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
                if !rootAlive && !anyAlive { break }
                if tick % 3 == 2 {
                    let freshNodes = await adapter.captureUserTree(targetBundle: nil)
                    if Task.isCancelled { return .cancelled }
                    let fresh = Self.terminationTargets(
                        roots: rootAlive ? [root.pid] : [],
                        bundlePath: nil,
                        includeBundleHelpers: false,
                        in: freshNodes,
                        includeRoots: true,
                        excludedPGID: selfPGID,
                        extraOwnedPGIDs: ownedPGIDs
                    )
                    for item in fresh where tracked.insert(item).inserted {
                        ownedPGIDs.insert(item.pid)
                        _ = adapter.signal(pid: item.pid, birth: item.birth, signal: SIGCONT)
                        _ = adapter.signal(pid: item.pid, birth: item.birth, signal: SIGTERM)
                    }
                }
                await adapter.sleep(milliseconds: 150)
            }

            if Task.isCancelled { return .cancelled }
            if adapter.isAlive(pid: root.pid, birth: root.birth) {
                return .stillOpen
            }

            let childrenOnly = tracked.filter { $0 != root }
            let sweep = await gracefulThenForceSweep(
                initialTargets: childrenOnly,
                bundlePath: nil,
                includeBundleHelpers: false,
                ownedPGIDs: ownedPGIDs,
                graceMilliseconds: 300
            )
            if Task.isCancelled { return .cancelled }
            return .completed(
                stoppedCount: max(childrenOnly.count, sweep.stopped),
                remainingCount: sweep.remaining
            )
        }
    }

    /// Graceful app Quit: lets the caller's AppKit terminate() close roots, then sweeps leftover helpers and children.
    public func quitAppTree(
        roots: Set<Int32>,
        bundlePath: String,
        includeBundleHelpers: Bool,
        onBeforeWait: @escaping @Sendable () async -> Bool,
        activeRootPIDs: @escaping @Sendable () async -> Set<Int32>
    ) async -> TeardownOutcome {
        guard activeTask == nil else { return .busy }
        return await runSingleFlight(cancelExisting: false) { [self] in
            let selfPGID = adapter.selfPGID()
            let initialNodes = await adapter.captureUserTree(targetBundle: includeBundleHelpers ? bundlePath : nil)
            let rootTargets = initialNodes
                .filter { roots.contains($0.pid) }
                .map { ProcessTarget(pid: $0.pid, birth: $0.birth) }
            var tracked = Set(Self.terminationTargets(
                roots: roots,
                bundlePath: bundlePath,
                includeBundleHelpers: includeBundleHelpers,
                in: initialNodes,
                includeRoots: false,
                excludedPGID: selfPGID,
                extraOwnedPGIDs: roots
            ))
            var ownedPGIDs = roots.union(tracked.map(\.pid))

            for target in rootTargets {
                _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGCONT)
            }
            guard await onBeforeWait() else { return .stillOpen }

            for tick in 0..<75 {
                if Task.isCancelled { return .cancelled }
                let stillLiveRoots = await activeRootPIDs()
                let kernelDead = !rootTargets.isEmpty && rootTargets.allSatisfy { !adapter.isAlive(pid: $0.pid, birth: $0.birth) }
                if stillLiveRoots.isEmpty || kernelDead { break }
                if tick % 3 == 2 {
                    let freshNodes = await adapter.captureUserTree(targetBundle: includeBundleHelpers ? bundlePath : nil)
                    if Task.isCancelled { return .cancelled }
                    let fresh = Self.terminationTargets(
                        roots: stillLiveRoots,
                        bundlePath: bundlePath,
                        includeBundleHelpers: includeBundleHelpers,
                        in: freshNodes,
                        includeRoots: false,
                        excludedPGID: selfPGID,
                        extraOwnedPGIDs: ownedPGIDs
                    )
                    tracked.formUnion(fresh)
                    ownedPGIDs.formUnion(fresh.map(\.pid))
                }
                await adapter.sleep(milliseconds: 200)
            }

            if Task.isCancelled { return .cancelled }
            let remainingAppRoots = await activeRootPIDs()
            let stillOpen = remainingAppRoots.contains { pid in
                if let target = rootTargets.first(where: { $0.pid == pid }) {
                    return adapter.isAlive(pid: target.pid, birth: target.birth)
                }
                return true
            }
            if stillOpen { return .stillOpen }

            let sweep = await gracefulThenForceSweep(
                initialTargets: tracked,
                bundlePath: bundlePath,
                includeBundleHelpers: includeBundleHelpers,
                ownedPGIDs: ownedPGIDs,
                graceMilliseconds: 600
            )
            if Task.isCancelled { return .cancelled }
            return .completed(stoppedCount: sweep.stopped, remainingCount: sweep.remaining)
        }
    }

    /// Force teardown: atomically cancels any in-flight graceful operation and runs freeze -> rescan -> SIGKILL waves.
    public func forceKillTree(
        roots: Set<Int32>,
        explicitTargets: Set<ProcessTarget> = [],
        bundlePath: String?,
        includeBundleHelpers: Bool,
        onForceTerminateRoots: (@Sendable () async -> Void)? = nil
    ) async -> TeardownOutcome {
        await runSingleFlight(cancelExisting: true) { [self] in
            let selfPGID = adapter.selfPGID()
            let initialNodes = await adapter.captureUserTree(targetBundle: includeBundleHelpers ? bundlePath : nil)
            var tracked = Set(Self.terminationTargets(
                roots: roots,
                bundlePath: bundlePath,
                includeBundleHelpers: includeBundleHelpers,
                in: initialNodes,
                includeRoots: true,
                excludedPGID: selfPGID,
                extraOwnedPGIDs: roots
            ))
            tracked.formUnion(explicitTargets)
            let ownedPGIDs = roots.union(tracked.map(\.pid))
            let result = await runForceKillWaves(
                initialTargets: tracked,
                roots: roots,
                bundlePath: bundlePath,
                includeBundleHelpers: includeBundleHelpers,
                ownedPGIDs: ownedPGIDs,
                onForceTerminateRoots: onForceTerminateRoots
            )
            if Task.isCancelled { return .cancelled }
            return .completed(stoppedCount: result.killed.count, remainingCount: result.remaining)
        }
    }

    // MARK: Single-Flight Coordination

    private func runSingleFlight(
        cancelExisting: Bool,
        _ work: @escaping @Sendable () async -> TeardownOutcome
    ) async -> TeardownOutcome {
        if cancelExisting {
            activeTask?.cancel()
            activeTask = nil
            activeID = nil
        } else if activeTask != nil {
            return .busy
        }
        let id = UUID()
        let task = Task { await work() }
        activeID = id
        activeTask = task
        let outcome = await task.value
        if activeID == id {
            activeTask = nil
            activeID = nil
        }
        return outcome
    }

    // MARK: Multi-Wave Sweeps

    private func scanTargets(
        roots: Set<Int32>,
        bundlePath: String?,
        includeBundleHelpers: Bool,
        ownedPGIDs: Set<Int32>
    ) async -> [ProcessTarget] {
        let nodes = await adapter.captureUserTree(targetBundle: includeBundleHelpers ? bundlePath : nil)
        return Self.terminationTargets(
            roots: roots,
            bundlePath: bundlePath,
            includeBundleHelpers: includeBundleHelpers,
            in: nodes,
            includeRoots: true,
            excludedPGID: adapter.selfPGID(),
            extraOwnedPGIDs: ownedPGIDs
        )
    }

    private func gracefulThenForceSweep(
        initialTargets: Set<ProcessTarget>,
        bundlePath: String?,
        includeBundleHelpers: Bool,
        ownedPGIDs initialPGIDs: Set<Int32>,
        graceMilliseconds: Int
    ) async -> (stopped: Int, remaining: Int) {
        var tracked = initialTargets
        var ownedPGIDs = initialPGIDs

        let initialFresh = await scanTargets(roots: [], bundlePath: bundlePath, includeBundleHelpers: includeBundleHelpers, ownedPGIDs: ownedPGIDs)
        tracked.formUnion(initialFresh)
        ownedPGIDs.formUnion(initialFresh.map(\.pid))

        var survivors = tracked.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
        if !survivors.isEmpty && graceMilliseconds > 0 {
            let steps = max(1, graceMilliseconds / 150)
            for _ in 0..<steps where !survivors.isEmpty {
                if Task.isCancelled { return (0, survivors.count) }
                await adapter.sleep(milliseconds: 150)
                let fresh = await scanTargets(roots: [], bundlePath: bundlePath, includeBundleHelpers: includeBundleHelpers, ownedPGIDs: ownedPGIDs)
                tracked.formUnion(fresh)
                ownedPGIDs.formUnion(fresh.map(\.pid))
                survivors = tracked.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
            }
        }
        guard !survivors.isEmpty else { return (0, 0) }

        var signaled = Set<ProcessTarget>()
        for target in survivors {
            _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGCONT)
            if adapter.signal(pid: target.pid, birth: target.birth, signal: SIGTERM) == .sent {
                signaled.insert(target)
            }
        }
        for _ in 0..<10 {
            if Task.isCancelled { return (signaled.count, survivors.count) }
            await adapter.sleep(milliseconds: 150)
            let fresh = await scanTargets(roots: [], bundlePath: bundlePath, includeBundleHelpers: includeBundleHelpers, ownedPGIDs: ownedPGIDs)
            tracked.formUnion(fresh)
            ownedPGIDs.formUnion(fresh.map(\.pid))
            survivors = tracked.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
            if survivors.isEmpty { break }
        }

        if !survivors.isEmpty {
            let forced = await runForceKillWaves(
                initialTargets: survivors,
                roots: [],
                bundlePath: bundlePath,
                includeBundleHelpers: includeBundleHelpers,
                ownedPGIDs: ownedPGIDs,
                onForceTerminateRoots: nil
            )
            return (signaled.union(forced.killed).count, forced.remaining)
        }

        await adapter.sleep(milliseconds: 150)
        let lateFresh = await scanTargets(roots: [], bundlePath: bundlePath, includeBundleHelpers: includeBundleHelpers, ownedPGIDs: ownedPGIDs)
        tracked.formUnion(lateFresh)
        ownedPGIDs.formUnion(lateFresh.map(\.pid))
        let late = tracked.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
        if !late.isEmpty {
            let forced = await runForceKillWaves(
                initialTargets: late,
                roots: [],
                bundlePath: bundlePath,
                includeBundleHelpers: includeBundleHelpers,
                ownedPGIDs: ownedPGIDs,
                onForceTerminateRoots: nil
            )
            return (signaled.union(forced.killed).count, forced.remaining)
        }
        return (signaled.count, 0)
    }

    private func runForceKillWaves(
        initialTargets: Set<ProcessTarget>,
        roots: Set<Int32>,
        bundlePath: String?,
        includeBundleHelpers: Bool,
        ownedPGIDs initialPGIDs: Set<Int32>,
        onForceTerminateRoots: (@Sendable () async -> Void)?
    ) async -> (killed: Set<ProcessTarget>, remaining: Int) {
        var tracked = initialTargets
        var ownedPGIDs = initialPGIDs
        var killed = Set<ProcessTarget>()

        for wave in 0..<3 {
            if Task.isCancelled { break }
            if wave > 0 {
                await adapter.sleep(milliseconds: 150)
            }
            let waveFresh = await scanTargets(roots: roots, bundlePath: bundlePath, includeBundleHelpers: includeBundleHelpers, ownedPGIDs: ownedPGIDs)
            tracked.formUnion(waveFresh)
            ownedPGIDs.formUnion(waveFresh.map(\.pid))
            let alive = tracked.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
            if alive.isEmpty && wave > 0 { break }
            for target in alive {
                _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGSTOP)
            }
            let postStopFresh = await scanTargets(roots: roots, bundlePath: bundlePath, includeBundleHelpers: includeBundleHelpers, ownedPGIDs: ownedPGIDs)
            tracked.formUnion(postStopFresh)
            ownedPGIDs.formUnion(postStopFresh.map(\.pid))
            let frozenAndLate = tracked.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
            for target in frozenAndLate where !alive.contains(target) {
                _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGSTOP)
            }
            if wave == 0, let onForceTerminateRoots {
                await onForceTerminateRoots()
            }
            for target in frozenAndLate {
                if adapter.signal(pid: target.pid, birth: target.birth, signal: SIGKILL) == .sent {
                    killed.insert(target)
                }
            }
        }

        for _ in 0..<4 {
            if Task.isCancelled { break }
            if !tracked.contains(where: { adapter.isAlive(pid: $0.pid, birth: $0.birth) }) { break }
            await adapter.sleep(milliseconds: 100)
        }
        let finalFresh = await scanTargets(roots: roots, bundlePath: bundlePath, includeBundleHelpers: includeBundleHelpers, ownedPGIDs: ownedPGIDs)
        tracked.formUnion(finalFresh)
        let remaining = tracked.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }.count
        return (killed, remaining)
    }

    // MARK: Fixed-Point Process-Tree Discovery

    public static func terminationTargets(
        roots: Set<Int32>,
        bundlePath: String?,
        includeBundleHelpers: Bool,
        in nodes: [ProcessTreeNode],
        includeRoots: Bool = false,
        excludedPGID: Int32 = 0,
        extraOwnedPGIDs: Set<Int32> = []
    ) -> [ProcessTarget] {
        var childrenByParent: [Int32: [ProcessTreeNode]] = [:]
        var membersByPGID: [Int32: [ProcessTreeNode]] = [:]
        var byPID: [Int32: ProcessTreeNode] = [:]
        for node in nodes where node.pid > 1 {
            byPID[node.pid] = node
            if node.ppid != node.pid {
                childrenByParent[node.ppid, default: []].append(node)
            }
            if node.pgid > 1 && node.pgid != excludedPGID {
                membersByPGID[node.pgid, default: []].append(node)
            }
        }

        var visited = Set<Int32>()
        var ownedPGIDs = Set<Int32>()
        var queue: [Int32] = []

        for pid in roots where pid > 1 {
            queue.append(pid)
        }
        if includeBundleHelpers, let bundlePath {
            for node in nodes where node.pid > 1 && node.applicationPath == bundlePath {
                queue.append(node.pid)
            }
        }
        for pgid in extraOwnedPGIDs where pgid > 1 && pgid != excludedPGID {
            ownedPGIDs.insert(pgid)
            for member in membersByPGID[pgid] ?? [] {
                queue.append(member.pid)
            }
        }

        while let current = queue.popLast() {
            guard current > 1, visited.insert(current).inserted else { continue }
            for child in childrenByParent[current] ?? [] where !visited.contains(child.pid) {
                queue.append(child.pid)
            }
            if current != excludedPGID && ownedPGIDs.insert(current).inserted {
                for member in membersByPGID[current] ?? [] where !visited.contains(member.pid) {
                    queue.append(member.pid)
                }
            }
        }

        var targets: [ProcessTarget] = []
        targets.reserveCapacity(visited.count)
        for pid in visited where includeRoots || !roots.contains(pid) {
            if let node = byPID[pid] {
                targets.append(ProcessTarget(pid: node.pid, birth: node.birth))
            }
        }
        return targets.sorted { $0.pid < $1.pid }
    }
}
