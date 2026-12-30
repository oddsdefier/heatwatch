import Foundation
import Darwin
import Hardware

public struct ProcessTreeNode: Equatable, Hashable, Sendable {
    public let pid: Int32
    public let ppid: Int32
    public let pgid: Int32
    public let birth: UInt64
    public let applicationPath: String?
    public let inCompanionContainer: Bool

    public init(
        pid: Int32,
        ppid: Int32,
        pgid: Int32 = 0,
        birth: UInt64,
        applicationPath: String? = nil,
        inCompanionContainer: Bool = false
    ) {
        self.pid = pid
        self.ppid = ppid
        self.pgid = pgid
        self.birth = birth
        self.applicationPath = applicationPath
        self.inCompanionContainer = inCompanionContainer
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
    case completed(stoppedCount: Int, remainingCount: Int, respawnedLaunchdLabels: [String] = [])
    case stillOpen
    case busy
    case cancelled
}

/// Narrow OS adapter seam behind ProcessController. Two adapters: LiveProcessAdapter and FakeProcessAdapter.
public protocol ProcessAdapter: Sendable {
    func captureUserTree(targetBundle: String?, bundleIdentifier: String?) async -> [ProcessTreeNode]
    func isAlive(pid: Int32, birth: UInt64) -> Bool
    func signal(pid: Int32, birth: UInt64, signal: Int32) -> SignalOutcome
    func setBackgroundThrottle(pid: Int32, birth: UInt64, enabled: Bool) -> SignalOutcome
    func userLaunchdLabelsByPID() async -> [Int32: String]
    func bootoutUserLaunchAgent(label: String) async -> Bool
    func selfPID() -> Int32
    func selfPGID() -> Int32
    func sleep(milliseconds: Int) async
}

public extension ProcessAdapter {
    func captureUserTree(targetBundle: String?) async -> [ProcessTreeNode] {
        await captureUserTree(targetBundle: targetBundle, bundleIdentifier: nil)
    }

    func userLaunchdLabelsByPID() async -> [Int32: String] { [:] }
    func bootoutUserLaunchAgent(label: String) async -> Bool { false }
    func setBackgroundThrottle(pid: Int32, birth: UInt64, enabled: Bool) -> SignalOutcome { .failed }
}

public struct LiveProcessAdapter: ProcessAdapter {
    public init() {}

    public func captureUserTree(targetBundle: String?, bundleIdentifier: String? = nil) async -> [ProcessTreeNode] {
        await Task.detached(priority: .userInitiated) {
            Self.captureSync(targetBundle: targetBundle, bundleIdentifier: bundleIdentifier)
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

    public func setBackgroundThrottle(pid: Int32, birth: UInt64, enabled: Bool) -> SignalOutcome {
        let result = hw_set_background_verified(pid, birth, enabled ? 1 : 0)
        if result == 1 { return .sent }
        if result == 0 { return .gone }
        return .failed
    }

    /// Reads only PID and job label from `launchctl list` (never reads command arguments or plists).
    public func userLaunchdLabelsByPID() async -> [Int32: String] {
        await Task.detached(priority: .userInitiated) {
            guard let output = Self.runLaunchctl(arguments: ["list"], timeoutSeconds: 1.5) else {
                return [:]
            }
            return Self.parseLaunchctlList(output)
        }.value
    }

    /// Cleanly unloads a same-user non-Apple LaunchAgent in `gui/<uid>` without root.
    public func bootoutUserLaunchAgent(label: String) async -> Bool {
        guard Self.isSafeUserLaunchdLabel(label) else { return false }
        let uid = getuid()
        return await Task.detached(priority: .userInitiated) {
            Self.runLaunchctlExitCode(arguments: ["bootout", "gui/\(uid)/\(label)"], timeoutSeconds: 2.0) == 0
        }.value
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

    /// Synchronous tree read for callers that have no async context.
    static func captureSync(targetBundle: String?, bundleIdentifier: String?) -> [ProcessTreeNode] {
        var pointer: UnsafeMutablePointer<HWProcessNode>?
        let count = hw_user_process_tree(&pointer)
        guard count >= 0, let pointer else { return [] }
        defer { hw_free_tree(pointer) }
        var buffer = [CChar](repeating: 0, count: 4096)
        let needsPaths = targetBundle != nil || bundleIdentifier != nil
        let homeDir = NSHomeDirectory()
        return (0..<Int(count)).map { index in
            let entry = pointer[index]
            var appPath: String?
            var inCompanion = false
            if needsPaths {
                let len = hw_process_path(entry.pid, &buffer, UInt32(buffer.count))
                if len > 0 {
                    let path = String(decoding: buffer.prefix(Int(len)).map(UInt8.init(bitPattern:)), as: UTF8.self)
                    if let targetBundle, let rawApp = SamplingCatalog.applicationPath(for: path) {
                        appPath = rawApp == targetBundle ? rawApp : canonicalPath(URL(fileURLWithPath: rawApp))
                    }
                    if let bundleIdentifier,
                       Self.isExecutableInCompanionContainer(path, bundleIdentifier: bundleIdentifier, homeDirectory: homeDir) {
                        inCompanion = true
                    }
                }
            }
            return ProcessTreeNode(
                pid: entry.pid,
                ppid: entry.ppid,
                pgid: entry.pgid,
                birth: entry.birth,
                applicationPath: appPath,
                inCompanionContainer: inCompanion
            )
        }
    }

    public static func isExecutableInCompanionContainer(
        _ executablePath: String,
        bundleIdentifier: String,
        homeDirectory: String
    ) -> Bool {
        guard !bundleIdentifier.isEmpty,
              bundleIdentifier.contains("."),
              !bundleIdentifier.contains("/"),
              !bundleIdentifier.contains(".."),
              !homeDirectory.isEmpty else { return false }
        let home = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
        let appSupport = "\(home)/Library/Application Support/\(bundleIdentifier)/"
        if executablePath.hasPrefix(appSupport) { return true }
        let caches = "\(home)/Library/Caches/\(bundleIdentifier)/"
        return executablePath.hasPrefix(caches)
    }

    public static func isSafeUserLaunchdLabel(_ label: String) -> Bool {
        let lower = label.lowercased()
        guard !label.isEmpty,
              !label.hasPrefix("-"),
              !lower.hasPrefix("com.apple."),
              !lower.hasPrefix("application."),
              !label.contains("/"),
              !label.contains(".."),
              !label.contains(where: \.isWhitespace),
              !label.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return false }
        return true
    }

    public static func parseLaunchctlList(_ output: String) -> [Int32: String] {
        var result: [Int32: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard parts.count == 3, let pid = Int32(parts[0]), pid > 1 else { continue }
            let label = String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)
            if isSafeUserLaunchdLabel(label) {
                result[pid] = label
            }
        }
        return result
    }

    private static func runLaunchctl(arguments: [String], timeoutSeconds: Double) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = arguments
        task.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            return nil
        }
        try? pipe.fileHandleForWriting.close()
        let fd = pipe.fileHandleForReading.fileDescriptor
        defer { try? pipe.fileHandleForReading.close() }
        let currentFlags = fcntl(fd, F_GETFL, 0)
        guard currentFlags >= 0, fcntl(fd, F_SETFL, currentFlags | O_NONBLOCK) >= 0 else {
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
            task.waitUntilExit()
            return nil
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let deadline = MonotonicClock.nowSeconds() + timeoutSeconds
        var reachedEnd = false
        while true {
            let now = MonotonicClock.nowSeconds()
            if now >= deadline { break }
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer.prefix(count))
                if data.count > 524_288 { break }
            } else if count == 0 {
                reachedEnd = true
                break
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN {
                let remainingMs = max(1, min(20, Int(((deadline - now) * 1000).rounded(.up))))
                var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                _ = poll(&event, 1, Int32(remainingMs))
            } else { break }
        }
        if reachedEnd {
            while task.isRunning && MonotonicClock.nowSeconds() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        guard reachedEnd, !task.isRunning else {
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
            task.waitUntilExit()
            return nil
        }
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func runLaunchctlExitCode(arguments: [String], timeoutSeconds: Double) -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = arguments
        task.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            return -1
        }
        let deadline = MonotonicClock.nowSeconds() + timeoutSeconds
        while task.isRunning && MonotonicClock.nowSeconds() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if task.isRunning {
            kill(task.processIdentifier, SIGKILL)
            task.waitUntilExit()
            return -1
        }
        task.waitUntilExit()
        return task.terminationStatus
    }

    public static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }
}

/// The process tree one action touches: roots, the verified main process, and the app bundle.
public struct ProcessScope: Equatable, Sendable {
    public let roots: Set<Int32>
    public let explicitTargets: Set<ProcessTarget>
    public let bundlePath: String?
    public let bundleIdentifier: String?

    /// Helpers belong to the scope only when it names an app bundle.
    public var includesBundleHelpers: Bool { bundlePath != nil }

    public init(_ control: ContributorControl) {
        let primary = control.primaryPID.map { ProcessTarget(pid: $0, birth: control.primaryBSDBirth) }
        var resolvedRoots = Set(control.rootPIDs)
        if let primary { resolvedRoots.insert(primary.pid) }
        self.init(
            roots: resolvedRoots,
            primary: primary,
            applicationPath: control.primaryApplicationPath
        )
    }

    public init(root: ProcessTarget, applicationPath: String? = nil) {
        self.init(roots: [root.pid], primary: root, applicationPath: applicationPath)
    }

    private init(roots: Set<Int32>, primary: ProcessTarget?, applicationPath: String?) {
        self.roots = roots
        // A zero birth stamp cannot prove identity, so the scope skips that target.
        explicitTargets = Set([primary].compactMap { $0 }.filter { $0.birth != 0 })
        let nonEmptyPath = applicationPath.flatMap { $0.isEmpty ? nil : $0 }
        bundlePath = nonEmptyPath.map { LiveProcessAdapter.canonicalPath(URL(fileURLWithPath: $0)) }
        bundleIdentifier = bundlePath.flatMap { Bundle(url: URL(fileURLWithPath: $0))?.bundleIdentifier }
    }
}

/// Deep process-tree teardown module owning graph discovery, pause/resume, graceful stop,
/// multi-wave freeze-rescan-kill, and single-flight cancellation/force-override.
public actor ProcessController {
    private let adapter: any ProcessAdapter
    private var activeTask: Task<TeardownOutcome, Never>?
    private var activeID: UUID?
    private var manuallyThrottled: Set<ProcessTarget> = []
    private var autoThrottled: Set<ProcessTarget> = []

    public init(adapter: any ProcessAdapter = LiveProcessAdapter()) {
        self.adapter = adapter
    }

    public var isBusy: Bool { activeID != nil }

    /// Returns live PIDs currently shifted to Efficiency cores by HeatWatch (manual or automatic).
    public func throttledPIDs() -> Set<Int32> {
        pruneDeadThrottled()
        var pids = Set<Int32>()
        for target in manuallyThrottled { pids.insert(target.pid) }
        for target in autoThrottled { pids.insert(target.pid) }
        return pids
    }

    public func isPIDThrottled(_ pid: Int32) -> Bool {
        pruneDeadThrottled()
        return manuallyThrottled.contains { $0.pid == pid } || autoThrottled.contains { $0.pid == pid }
    }

    private func pruneDeadThrottled() {
        manuallyThrottled = manuallyThrottled.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
        autoThrottled = autoThrottled.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
    }

    private nonisolated func verifyExpansionInputs(
        roots: Set<Int32>,
        ownedPGIDs: Set<Int32>,
        explicitTargets: Set<ProcessTarget>,
        nodes: [ProcessTreeNode],
        pruneDeadPGIDs: Bool = true
    ) -> (roots: Set<Int32>, ownedPGIDs: Set<Int32>, nodes: [ProcessTreeNode], verifiedExplicit: Set<ProcessTarget>) {
        var validRoots = roots
        var validPGIDs = ownedPGIDs
        var recycledPIDs = Set<Int32>()
        var verifiedExplicit = Set<ProcessTarget>()
        let selfPID = adapter.selfPID()
        var birthByPID: [Int32: UInt64] = [:]
        for node in nodes { birthByPID[node.pid] = node.birth }

        for target in explicitTargets {
            guard target.pid > 1, target.pid != selfPID, target.birth != 0 else {
                validRoots.remove(target.pid)
                validPGIDs.remove(target.pid)
                continue
            }
            if let liveBirth = birthByPID[target.pid], liveBirth != target.birth {
                recycledPIDs.insert(target.pid)
                validRoots.remove(target.pid)
                validPGIDs.remove(target.pid)
                continue
            }
            if adapter.isAlive(pid: target.pid, birth: target.birth) {
                verifiedExplicit.insert(target)
            } else {
                validRoots.remove(target.pid)
                if pruneDeadPGIDs { validPGIDs.remove(target.pid) }
            }
        }
        let filteredNodes = recycledPIDs.isEmpty ? nodes : nodes.filter { !recycledPIDs.contains($0.pid) }
        return (validRoots, validPGIDs, filteredNodes, verifiedExplicit)
    }

    public func previewDescendants(
        roots: Set<Int32>,
        bundlePath: String?,
        bundleIdentifier: String? = nil,
        includeBundleHelpers: Bool
    ) async -> [ProcessTarget] {
        let nodes = await adapter.captureUserTree(
            targetBundle: includeBundleHelpers ? bundlePath : nil,
            bundleIdentifier: includeBundleHelpers ? bundleIdentifier : nil
        )
        return Self.terminationTargets(
            roots: roots,
            bundlePath: bundlePath,
            includeBundleHelpers: includeBundleHelpers,
            in: nodes,
            includeRoots: false,
            excludedPID: adapter.selfPID(),
            excludedPGID: adapter.selfPGID(),
            extraOwnedPGIDs: roots
        )
    }

    /// Freezes the target process and all verified same-user descendants (rescanning once for late forks).
    public func pauseTree(root: ProcessTarget) async -> PauseOutcome {
        let selfPID = adapter.selfPID()
        guard root.birth != 0, root.pid > 1, root.pid != selfPID,
              adapter.isAlive(pid: root.pid, birth: root.birth) else {
            return .alreadyExited
        }
        let selfPGID = adapter.selfPGID()
        let firstNodes = await adapter.captureUserTree(targetBundle: nil)
        let first = verifyExpansionInputs(
            roots: [root.pid], ownedPGIDs: [root.pid], explicitTargets: [root], nodes: firstNodes
        )
        var tracked = first.verifiedExplicit
        tracked.formUnion(Self.terminationTargets(
            roots: first.roots, bundlePath: nil, includeBundleHelpers: false,
            in: first.nodes, includeRoots: true, excludedPID: selfPID,
            excludedPGID: selfPGID, extraOwnedPGIDs: first.ownedPGIDs
        ))
        let ownedPGIDs = first.ownedPGIDs.union(tracked.map(\.pid))

        // Freeze the root first so it cannot fork more workers while children are being paused.
        let ordered = tracked.sorted { ($0 == root ? 0 : 1) < ($1 == root ? 0 : 1) }
        var pausedCount = 0
        for target in ordered {
            if adapter.signal(pid: target.pid, birth: target.birth, signal: SIGSTOP) == .sent {
                pausedCount += 1
            }
        }
        let secondNodes = await adapter.captureUserTree(targetBundle: nil)
        let second = verifyExpansionInputs(
            roots: [root.pid], ownedPGIDs: ownedPGIDs, explicitTargets: [root], nodes: secondNodes
        )
        let lateTargets = Self.terminationTargets(
            roots: second.roots, bundlePath: nil, includeBundleHelpers: false,
            in: second.nodes, includeRoots: true, excludedPID: selfPID,
            excludedPGID: selfPGID, extraOwnedPGIDs: second.ownedPGIDs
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
        let selfPID = adapter.selfPID()
        guard root.birth != 0, root.pid > 1, root.pid != selfPID,
              adapter.isAlive(pid: root.pid, birth: root.birth) else {
            return .alreadyExited
        }
        let selfPGID = adapter.selfPGID()
        let nodes = await adapter.captureUserTree(targetBundle: nil)
        let verified = verifyExpansionInputs(
            roots: [root.pid], ownedPGIDs: [root.pid], explicitTargets: [root], nodes: nodes
        )
        var targets = Set(Self.terminationTargets(
            roots: verified.roots, bundlePath: nil, includeBundleHelpers: false,
            in: verified.nodes, includeRoots: true, excludedPID: selfPID,
            excludedPGID: selfPGID, extraOwnedPGIDs: verified.ownedPGIDs
        ))
        targets.formUnion(verified.verifiedExplicit)
        var resumedCount = 0
        for target in targets {
            if adapter.signal(pid: target.pid, birth: target.birth, signal: SIGCONT) == .sent {
                resumedCount += 1
            }
        }
        if resumedCount > 0 { return .changed(count: resumedCount) }
        return adapter.isAlive(pid: root.pid, birth: root.birth) ? .failed : .alreadyExited
    }

    /// Shifts a process tree and its bundle helpers onto Efficiency cores + background I/O (PRIO_DARWIN_BG).
    public func throttleTree(_ scope: ProcessScope, automatic: Bool = false) async -> PauseOutcome {
        var tracked = await captureTargets(in: scope, ownedPGIDs: scope.roots).union(scope.explicitTargets)
        var applied = shiftToEfficiencyCores(tracked, automatic: automatic)

        // Rescan once to catch child workers spawned right as we throttled.
        let ownedPGIDs = scope.roots.union(tracked.map(\.pid))
        let late = await captureTargets(in: scope, ownedPGIDs: ownedPGIDs).subtracting(tracked)
        applied += shiftToEfficiencyCores(late, automatic: automatic)
        tracked.formUnion(late)

        pruneDeadThrottled()
        return outcome(changed: applied, targets: tracked)
    }

    /// Restores normal scheduling priority for a previously throttled process tree.
    public func unthrottleTree(_ scope: ProcessScope, onlyAutomatic: Bool = false) async -> PauseOutcome {
        let targets = await captureTargets(in: scope, ownedPGIDs: scope.roots).union(scope.explicitTargets)
        let restored = restoreSpeed(targets, onlyAutomatic: onlyAutomatic)
        pruneDeadThrottled()
        return outcome(changed: restored, targets: targets)
    }

    /// Restores all tracked throttled targets (either auto-throttled only, or all on clean exit).
    /// A target that macOS refuses stays tracked, so a later call can retry it.
    @discardableResult
    public func restoreAllThrottled(onlyAutomatic: Bool = false) async -> Int {
        pruneDeadThrottled()
        return restoreSpeed(
            onlyAutomatic ? autoThrottled : manuallyThrottled.union(autoThrottled),
            onlyAutomatic: onlyAutomatic
        )
    }

    /// Count of live processes that an automatic throttle still holds on Efficiency cores.
    public var automaticThrottleCount: Int {
        pruneDeadThrottled()
        return autoThrottled.count
    }

    private func captureTargets(in scope: ProcessScope, ownedPGIDs: Set<Int32>) async -> Set<ProcessTarget> {
        let nodes = await adapter.captureUserTree(
            targetBundle: scope.bundlePath,
            bundleIdentifier: scope.bundleIdentifier
        )
        let verified = verifyExpansionInputs(
            roots: scope.roots, ownedPGIDs: ownedPGIDs, explicitTargets: scope.explicitTargets, nodes: nodes
        )
        var targets = Set(Self.terminationTargets(
            roots: verified.roots,
            bundlePath: scope.bundlePath,
            includeBundleHelpers: scope.includesBundleHelpers,
            in: verified.nodes,
            includeRoots: true,
            excludedPID: adapter.selfPID(),
            excludedPGID: adapter.selfPGID(),
            extraOwnedPGIDs: verified.ownedPGIDs
        ))
        targets.formUnion(verified.verifiedExplicit)
        return targets
    }

    private func shiftToEfficiencyCores(_ targets: Set<ProcessTarget>, automatic: Bool) -> Int {
        var applied = 0
        for target in targets
        where adapter.setBackgroundThrottle(pid: target.pid, birth: target.birth, enabled: true) == .sent {
            applied += 1
            if !automatic {
                autoThrottled.remove(target)
                manuallyThrottled.insert(target)
            } else if !manuallyThrottled.contains(target) {
                autoThrottled.insert(target)
            }
        }
        return applied
    }

    private func restoreSpeed(_ targets: Set<ProcessTarget>, onlyAutomatic: Bool) -> Int {
        var restored = 0
        for target in targets where !(onlyAutomatic && manuallyThrottled.contains(target)) {
            switch adapter.setBackgroundThrottle(pid: target.pid, birth: target.birth, enabled: false) {
            case .sent: restored += 1
            case .gone: break
            case .failed: continue
            }
            autoThrottled.remove(target)
            manuallyThrottled.remove(target)
        }
        return restored
    }

    private func outcome(changed count: Int, targets: Set<ProcessTarget>) -> PauseOutcome {
        if count > 0 { return .changed(count: count) }
        return targets.contains { adapter.isAlive(pid: $0.pid, birth: $0.birth) } ? .failed : .alreadyExited
    }

    /// Graceful SIGCONT+SIGTERM stop across a CLI or helper-only process tree, escalating leftover children after root exits.
    public func stopProcessTree(
        root: ProcessTarget,
        bundlePath: String? = nil,
        bundleIdentifier: String? = nil,
        includeBundleHelpers: Bool = false
    ) async -> TeardownOutcome {
        guard activeID == nil else { return .busy }
        return await runSingleFlight(cancelExisting: false) { [self] in
            let selfPID = adapter.selfPID()
            let selfPGID = adapter.selfPGID()
            let initialNodes = await adapter.captureUserTree(
                targetBundle: includeBundleHelpers ? bundlePath : nil,
                bundleIdentifier: includeBundleHelpers ? bundleIdentifier : nil
            )
            if Task.isCancelled { return .cancelled }
            let verified = verifyExpansionInputs(
                roots: [root.pid], ownedPGIDs: [root.pid], explicitTargets: [root], nodes: initialNodes
            )
            var tracked = Set(Self.terminationTargets(
                roots: verified.roots,
                bundlePath: bundlePath,
                includeBundleHelpers: includeBundleHelpers,
                in: verified.nodes,
                includeRoots: true,
                excludedPID: selfPID,
                excludedPGID: selfPGID,
                extraOwnedPGIDs: verified.ownedPGIDs
            ))
            tracked.formUnion(verified.verifiedExplicit)
            var ownedPGIDs = verified.ownedPGIDs.union(tracked.map(\.pid))
            let launchdState = await bootoutLaunchAgents(for: tracked)
            if Task.isCancelled { return .cancelled }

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
                    let freshNodes = await adapter.captureUserTree(
                        targetBundle: includeBundleHelpers ? bundlePath : nil,
                        bundleIdentifier: includeBundleHelpers ? bundleIdentifier : nil
                    )
                    if Task.isCancelled { return .cancelled }
                    let step = verifyExpansionInputs(
                        roots: rootAlive ? [root.pid] : [],
                        ownedPGIDs: ownedPGIDs,
                        explicitTargets: [root],
                        nodes: freshNodes
                    )
                    let fresh = Self.terminationTargets(
                        roots: step.roots,
                        bundlePath: bundlePath,
                        includeBundleHelpers: includeBundleHelpers,
                        in: step.nodes,
                        includeRoots: true,
                        excludedPID: selfPID,
                        excludedPGID: selfPGID,
                        extraOwnedPGIDs: step.ownedPGIDs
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
            let diedBeforeSweep = childrenOnly.filter { !adapter.isAlive(pid: $0.pid, birth: $0.birth) }.count
            let sweep = await gracefulThenForceSweep(
                initialTargets: childrenOnly,
                bundlePath: bundlePath,
                bundleIdentifier: bundleIdentifier,
                includeBundleHelpers: includeBundleHelpers,
                ownedPGIDs: ownedPGIDs,
                graceMilliseconds: 300,
                protectedLaunchdLabels: launchdState.failedLabels
            )
            if Task.isCancelled { return .cancelled }
            return .completed(
                stoppedCount: diedBeforeSweep + sweep.stopped,
                remainingCount: sweep.remaining,
                respawnedLaunchdLabels: sweep.respawnedLabels
            )
        }
    }

    /// Graceful app Quit: unloads any user LaunchAgent backing the root, tries AppKit terminate(),
    /// escalates windowless/accessory/background roots to SIGTERM if they linger, then sweeps leftover
    /// helpers, nested `.app` helpers, bundle XPCs, and companion background daemons.
    public func quitAppTree(
        roots: Set<Int32>,
        bundlePath: String,
        bundleIdentifier: String? = nil,
        includeBundleHelpers: Bool,
        shouldEscalateRootsToSIGTERM: (@Sendable (Set<Int32>) async -> Bool)? = nil,
        onBeforeWait: @escaping @Sendable () async -> Bool,
        onStillOpenAfterGrace: (@Sendable () async -> Void)? = nil,
        activeRootPIDs: @escaping @Sendable () async -> Set<Int32>
    ) async -> TeardownOutcome {
        guard activeID == nil else { return .busy }
        return await runSingleFlight(cancelExisting: false) { [self] in
            let selfPID = adapter.selfPID()
            let selfPGID = adapter.selfPGID()
            let initialNodes = await adapter.captureUserTree(
                targetBundle: includeBundleHelpers ? bundlePath : nil,
                bundleIdentifier: includeBundleHelpers ? bundleIdentifier : nil
            )
            if Task.isCancelled { return .cancelled }
            let rootTargets = initialNodes
                .filter { roots.contains($0.pid) }
                .map { ProcessTarget(pid: $0.pid, birth: $0.birth) }
            var tracked = Set(Self.terminationTargets(
                roots: roots,
                bundlePath: bundlePath,
                includeBundleHelpers: includeBundleHelpers,
                in: initialNodes,
                includeRoots: false,
                excludedPID: selfPID,
                excludedPGID: selfPGID,
                extraOwnedPGIDs: roots
            ))
            var ownedPGIDs = roots.union(tracked.map(\.pid))
            let rootLaunchd = await bootoutLaunchAgents(for: Set(rootTargets))
            if Task.isCancelled { return .cancelled }

            for target in rootTargets where adapter.isAlive(pid: target.pid, birth: target.birth) {
                _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGCONT)
            }
            let accepted = await onBeforeWait()
            if Task.isCancelled { return .cancelled }
            if !accepted {
                for target in rootTargets where adapter.isAlive(pid: target.pid, birth: target.birth) {
                    _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGTERM)
                }
            }

            var escalatedRoots = !accepted
            var nudgedRegularApp = false

            for tick in 0..<40 {
                if Task.isCancelled { return .cancelled }
                let stillLiveRoots = await activeRootPIDs()
                if Task.isCancelled { return .cancelled }
                let kernelDead = !stillLiveRoots.isEmpty && stillLiveRoots.allSatisfy { pid in
                    if let target = rootTargets.first(where: { $0.pid == pid }) {
                        return !adapter.isAlive(pid: target.pid, birth: target.birth)
                    }
                    return false
                }
                if stillLiveRoots.isEmpty || kernelDead { break }

                if tick == 9 {
                    let canSIGTERM = await shouldEscalateRootsToSIGTERM?(stillLiveRoots) ?? false
                    if Task.isCancelled { return .cancelled }
                    if canSIGTERM && !escalatedRoots {
                        escalatedRoots = true
                        for target in rootTargets where adapter.isAlive(pid: target.pid, birth: target.birth) {
                            _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGCONT)
                            _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGTERM)
                        }
                    } else if !nudgedRegularApp {
                        nudgedRegularApp = true
                        await onStillOpenAfterGrace?()
                        if Task.isCancelled { return .cancelled }
                    }
                }

                if tick % 3 == 2 {
                    let freshNodes = await adapter.captureUserTree(
                        targetBundle: includeBundleHelpers ? bundlePath : nil,
                        bundleIdentifier: includeBundleHelpers ? bundleIdentifier : nil
                    )
                    if Task.isCancelled { return .cancelled }
                    let fresh = Self.terminationTargets(
                        roots: stillLiveRoots,
                        bundlePath: bundlePath,
                        includeBundleHelpers: includeBundleHelpers,
                        in: freshNodes,
                        includeRoots: false,
                        excludedPID: selfPID,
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
            if Task.isCancelled { return .cancelled }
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
                bundleIdentifier: bundleIdentifier,
                includeBundleHelpers: includeBundleHelpers,
                ownedPGIDs: ownedPGIDs,
                graceMilliseconds: 500,
                protectedLaunchdLabels: rootLaunchd.failedLabels
            )
            if Task.isCancelled { return .cancelled }
            return .completed(
                stoppedCount: sweep.stopped,
                remainingCount: sweep.remaining,
                respawnedLaunchdLabels: sweep.respawnedLabels
            )
        }
    }

    /// Force teardown: atomically cancels any in-flight graceful operation, unloads same-user LaunchAgents
    /// backing targeted PIDs, and runs freeze -> rescan -> SIGKILL waves with respawn detection.
    public func forceKillTree(
        roots: Set<Int32>,
        explicitTargets: Set<ProcessTarget> = [],
        bundlePath: String?,
        bundleIdentifier: String? = nil,
        includeBundleHelpers: Bool,
        onForceTerminateRoots: (@Sendable () async -> Void)? = nil
    ) async -> TeardownOutcome {
        await runSingleFlight(cancelExisting: true) { [self] in
            let selfPID = adapter.selfPID()
            let selfPGID = adapter.selfPGID()
            let initialNodes = await adapter.captureUserTree(
                targetBundle: includeBundleHelpers ? bundlePath : nil,
                bundleIdentifier: includeBundleHelpers ? bundleIdentifier : nil
            )
            if Task.isCancelled { return .cancelled }
            let verified = verifyExpansionInputs(
                roots: roots, ownedPGIDs: roots, explicitTargets: explicitTargets, nodes: initialNodes
            )
            var tracked = Set(Self.terminationTargets(
                roots: verified.roots,
                bundlePath: bundlePath,
                includeBundleHelpers: includeBundleHelpers,
                in: verified.nodes,
                includeRoots: true,
                excludedPID: selfPID,
                excludedPGID: selfPGID,
                extraOwnedPGIDs: verified.ownedPGIDs
            ))
            tracked.formUnion(verified.verifiedExplicit)
            let ownedPGIDs = verified.ownedPGIDs.union(tracked.map(\.pid))
            let result = await runForceKillWaves(
                initialTargets: tracked,
                roots: verified.roots,
                explicitTargets: explicitTargets,
                bundlePath: bundlePath,
                bundleIdentifier: bundleIdentifier,
                includeBundleHelpers: includeBundleHelpers,
                ownedPGIDs: ownedPGIDs,
                protectedLaunchdLabels: [],
                onForceTerminateRoots: onForceTerminateRoots
            )
            if Task.isCancelled { return .cancelled }
            return .completed(
                stoppedCount: result.killed.count,
                remainingCount: result.remaining,
                respawnedLaunchdLabels: result.respawnedLabels
            )
        }
    }

    // MARK: Single-Flight Coordination

    private func runSingleFlight(
        cancelExisting: Bool,
        _ work: @escaping @Sendable () async -> TeardownOutcome
    ) async -> TeardownOutcome {
        let previous: Task<TeardownOutcome, Never>?
        if cancelExisting {
            previous = activeTask
            previous?.cancel()
        } else if activeID != nil {
            return .busy
        } else {
            previous = nil
        }
        let id = UUID()
        activeID = id
        if let previous {
            _ = await previous.value
        }
        guard activeID == id, !Task.isCancelled else {
            if activeID == id {
                activeTask = nil
                activeID = nil
            }
            return .cancelled
        }
        let task = Task { await work() }
        activeTask = task
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if activeID == id {
            activeTask = nil
            activeID = nil
        }
        return outcome
    }

    // MARK: Multi-Wave Sweeps & LaunchAgent Handling

    private func bootoutLaunchAgents(
        for targets: Set<ProcessTarget>,
        alreadyAttempted: Set<String> = []
    ) async -> (attempted: Set<String>, failedLabels: Set<String>, bootedOutPIDs: Set<Int32>) {
        guard !targets.isEmpty else { return (alreadyAttempted, [], []) }
        let labelsByPID = await adapter.userLaunchdLabelsByPID()
        guard !labelsByPID.isEmpty else { return (alreadyAttempted, [], []) }

        let selfPID = adapter.selfPID()
        var attempted = alreadyAttempted
        var failed = Set<String>()
        var bootedOutPIDs = Set<Int32>()

        var targetsByLabel: [String: [ProcessTarget]] = [:]
        for target in targets where target.pid != selfPID && adapter.isAlive(pid: target.pid, birth: target.birth) {
            if let label = labelsByPID[target.pid] {
                targetsByLabel[label, default: []].append(target)
            }
        }
        for (label, labelTargets) in targetsByLabel.sorted(by: { $0.key < $1.key }) {
            guard !attempted.contains(label) else { continue }
            guard labelTargets.contains(where: { adapter.isAlive(pid: $0.pid, birth: $0.birth) }) else { continue }
            attempted.insert(label)
            if await adapter.bootoutUserLaunchAgent(label: label) {
                bootedOutPIDs.formUnion(labelTargets.map(\.pid))
            } else {
                failed.insert(label)
            }
        }
        return (attempted, failed, bootedOutPIDs)
    }

    private func scanTargets(
        roots: Set<Int32>,
        explicitTargets: Set<ProcessTarget> = [],
        bundlePath: String?,
        bundleIdentifier: String?,
        includeBundleHelpers: Bool,
        ownedPGIDs: Set<Int32>,
        pruneDeadPGIDs: Bool = true
    ) async -> [ProcessTarget] {
        let nodes = await adapter.captureUserTree(
            targetBundle: includeBundleHelpers ? bundlePath : nil,
            bundleIdentifier: includeBundleHelpers ? bundleIdentifier : nil
        )
        let verified = verifyExpansionInputs(
            roots: roots,
            ownedPGIDs: ownedPGIDs,
            explicitTargets: explicitTargets,
            nodes: nodes,
            pruneDeadPGIDs: pruneDeadPGIDs
        )
        return Self.terminationTargets(
            roots: verified.roots,
            bundlePath: bundlePath,
            includeBundleHelpers: includeBundleHelpers,
            in: verified.nodes,
            includeRoots: true,
            excludedPID: adapter.selfPID(),
            excludedPGID: adapter.selfPGID(),
            extraOwnedPGIDs: verified.ownedPGIDs
        )
    }

    private func gracefulThenForceSweep(
        initialTargets: Set<ProcessTarget>,
        bundlePath: String?,
        bundleIdentifier: String?,
        includeBundleHelpers: Bool,
        ownedPGIDs initialPGIDs: Set<Int32>,
        graceMilliseconds: Int,
        protectedLaunchdLabels: Set<String>
    ) async -> (stopped: Int, remaining: Int, respawnedLabels: [String]) {
        var tracked = initialTargets
        var ownedPGIDs = initialPGIDs
        var protectedLabels = protectedLaunchdLabels
        var attemptedLabels = protectedLaunchdLabels

        let initialFresh = await scanTargets(
            roots: [],
            bundlePath: bundlePath,
            bundleIdentifier: bundleIdentifier,
            includeBundleHelpers: includeBundleHelpers,
            ownedPGIDs: ownedPGIDs
        )
        if Task.isCancelled { return (0, 0, []) }
        tracked.formUnion(initialFresh)
        ownedPGIDs.formUnion(initialFresh.map(\.pid))

        var survivors = tracked.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
        if !survivors.isEmpty && graceMilliseconds > 0 {
            let steps = max(1, graceMilliseconds / 150)
            for _ in 0..<steps where !survivors.isEmpty {
                if Task.isCancelled { return (0, survivors.count, []) }
                await adapter.sleep(milliseconds: 150)
                if Task.isCancelled { return (0, survivors.count, []) }
                let fresh = await scanTargets(
                    roots: [],
                    bundlePath: bundlePath,
                    bundleIdentifier: bundleIdentifier,
                    includeBundleHelpers: includeBundleHelpers,
                    ownedPGIDs: ownedPGIDs
                )
                tracked.formUnion(fresh)
                ownedPGIDs.formUnion(fresh.map(\.pid))
                survivors = tracked.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
            }
        }
        if survivors.isEmpty {
            if !protectedLabels.isEmpty && !Task.isCancelled {
                await adapter.sleep(milliseconds: 350)
                if Task.isCancelled { return (0, 0, []) }
                let lateFresh = await scanTargets(
                    roots: [],
                    bundlePath: bundlePath,
                    bundleIdentifier: bundleIdentifier,
                    includeBundleHelpers: includeBundleHelpers,
                    ownedPGIDs: ownedPGIDs
                )
                tracked.formUnion(lateFresh)
                let respawned = tracked.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
                if !respawned.isEmpty {
                    let finalLabels = await adapter.userLaunchdLabelsByPID()
                    let labels = Set(respawned.compactMap { finalLabels[$0.pid] }).sorted()
                    return (0, respawned.count, labels)
                }
            }
            return (0, 0, [])
        }

        // Unload any same-user LaunchAgent backing surviving background helpers/daemons before signaling.
        let bootout = await bootoutLaunchAgents(for: survivors, alreadyAttempted: attemptedLabels)
        if Task.isCancelled { return (0, survivors.count, []) }
        attemptedLabels = bootout.attempted
        protectedLabels.formUnion(bootout.failedLabels)

        var signaled = Set<ProcessTarget>()
        for target in survivors where bootout.bootedOutPIDs.contains(target.pid) {
            signaled.insert(target)
        }
        for target in survivors {
            _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGCONT)
            if adapter.signal(pid: target.pid, birth: target.birth, signal: SIGTERM) == .sent {
                signaled.insert(target)
            }
        }
        for _ in 0..<10 {
            if Task.isCancelled { return (signaled.count, survivors.count, []) }
            await adapter.sleep(milliseconds: 150)
            if Task.isCancelled { return (signaled.count, survivors.count, []) }
            let fresh = await scanTargets(
                roots: [],
                bundlePath: bundlePath,
                bundleIdentifier: bundleIdentifier,
                includeBundleHelpers: includeBundleHelpers,
                ownedPGIDs: ownedPGIDs
            )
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
                bundleIdentifier: bundleIdentifier,
                includeBundleHelpers: includeBundleHelpers,
                ownedPGIDs: ownedPGIDs,
                protectedLaunchdLabels: protectedLabels,
                onForceTerminateRoots: nil
            )
            let confirmedStopped = signaled.union(forced.killed)
                .filter { !adapter.isAlive(pid: $0.pid, birth: $0.birth) }
            return (confirmedStopped.count, forced.remaining, forced.respawnedLabels)
        }

        await adapter.sleep(milliseconds: 200)
        if Task.isCancelled { return (signaled.count, 0, []) }
        let lateFresh = await scanTargets(
            roots: [],
            bundlePath: bundlePath,
            bundleIdentifier: bundleIdentifier,
            includeBundleHelpers: includeBundleHelpers,
            ownedPGIDs: ownedPGIDs
        )
        tracked.formUnion(lateFresh)
        ownedPGIDs.formUnion(lateFresh.map(\.pid))
        let late = tracked.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
        if !late.isEmpty {
            let forced = await runForceKillWaves(
                initialTargets: late,
                roots: [],
                bundlePath: bundlePath,
                bundleIdentifier: bundleIdentifier,
                includeBundleHelpers: includeBundleHelpers,
                ownedPGIDs: ownedPGIDs,
                protectedLaunchdLabels: protectedLabels,
                onForceTerminateRoots: nil
            )
            let confirmedStopped = signaled.union(forced.killed)
                .filter { !adapter.isAlive(pid: $0.pid, birth: $0.birth) }
            return (confirmedStopped.count, forced.remaining, forced.respawnedLabels)
        }
        let confirmedStopped = signaled.filter { !adapter.isAlive(pid: $0.pid, birth: $0.birth) }
        return (confirmedStopped.count, 0, [])
    }

    private func runForceKillWaves(
        initialTargets: Set<ProcessTarget>,
        roots: Set<Int32>,
        explicitTargets: Set<ProcessTarget> = [],
        bundlePath: String?,
        bundleIdentifier: String?,
        includeBundleHelpers: Bool,
        ownedPGIDs initialPGIDs: Set<Int32>,
        protectedLaunchdLabels: Set<String>,
        onForceTerminateRoots: (@Sendable () async -> Void)?
    ) async -> (killed: Set<ProcessTarget>, remaining: Int, respawnedLabels: [String]) {
        var tracked = initialTargets
        var ownedPGIDs = initialPGIDs
        var killed = Set<ProcessTarget>()
        var attemptedLabels = protectedLaunchdLabels
        var protectedLabels = protectedLaunchdLabels

        for wave in 0..<3 {
            if Task.isCancelled { break }
            if wave > 0 {
                await adapter.sleep(milliseconds: 150)
                if Task.isCancelled { break }
            }
            let waveFresh = await scanTargets(
                roots: roots,
                explicitTargets: explicitTargets,
                bundlePath: bundlePath,
                bundleIdentifier: bundleIdentifier,
                includeBundleHelpers: includeBundleHelpers,
                ownedPGIDs: ownedPGIDs,
                pruneDeadPGIDs: false
            )
            if Task.isCancelled { break }
            tracked.formUnion(waveFresh)
            ownedPGIDs.formUnion(waveFresh.map(\.pid))
            let alive = tracked.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
            if alive.isEmpty && wave > 0 { break }

            // Unload same-user LaunchAgents backing alive targets so launchd won't respawn them.
            let bootout = await bootoutLaunchAgents(for: alive, alreadyAttempted: attemptedLabels)
            if Task.isCancelled { break }
            attemptedLabels = bootout.attempted
            protectedLabels.formUnion(bootout.failedLabels)
            for target in alive where bootout.bootedOutPIDs.contains(target.pid) {
                killed.insert(target)
            }

            let stillAlive = alive.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
            for target in stillAlive {
                _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGSTOP)
            }
            let postStopFresh = await scanTargets(
                roots: roots,
                explicitTargets: explicitTargets,
                bundlePath: bundlePath,
                bundleIdentifier: bundleIdentifier,
                includeBundleHelpers: includeBundleHelpers,
                ownedPGIDs: ownedPGIDs,
                pruneDeadPGIDs: false
            )
            tracked.formUnion(postStopFresh)
            ownedPGIDs.formUnion(postStopFresh.map(\.pid))
            let frozenAndLate = tracked.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
            for target in frozenAndLate where !stillAlive.contains(target) {
                _ = adapter.signal(pid: target.pid, birth: target.birth, signal: SIGSTOP)
            }
            if wave == 0, !Task.isCancelled, let onForceTerminateRoots {
                await onForceTerminateRoots()
            }
            // Once a wave has sent SIGSTOP, always finish SIGKILL for frozen targets even on cancellation
            // so a superseded Force Quit never leaves processes suspended indefinitely.
            for target in frozenAndLate {
                if adapter.signal(pid: target.pid, birth: target.birth, signal: SIGKILL) == .sent {
                    killed.insert(target)
                }
            }
            if Task.isCancelled { break }
        }

        for _ in 0..<4 {
            if Task.isCancelled { break }
            if !tracked.contains(where: { adapter.isAlive(pid: $0.pid, birth: $0.birth) }) { break }
            await adapter.sleep(milliseconds: 100)
        }
        if !protectedLabels.isEmpty && !Task.isCancelled {
            await adapter.sleep(milliseconds: 350)
        }
        if Task.isCancelled { return (killed, 0, []) }
        let finalFresh = await scanTargets(
            roots: roots,
            explicitTargets: explicitTargets,
            bundlePath: bundlePath,
            bundleIdentifier: bundleIdentifier,
            includeBundleHelpers: includeBundleHelpers,
            ownedPGIDs: ownedPGIDs,
            pruneDeadPGIDs: false
        )
        tracked.formUnion(finalFresh)
        let survivors = tracked.filter { adapter.isAlive(pid: $0.pid, birth: $0.birth) }
        var respawnedLabels: [String] = []
        if !survivors.isEmpty {
            let finalLabels = await adapter.userLaunchdLabelsByPID()
            let labels = Set(survivors.compactMap { finalLabels[$0.pid] })
            respawnedLabels = labels.sorted()
        }
        return (killed, survivors.count, respawnedLabels)
    }

    // MARK: Fixed-Point Process-Tree Discovery

    public static func terminationTargets(
        roots: Set<Int32>,
        bundlePath: String?,
        includeBundleHelpers: Bool,
        in nodes: [ProcessTreeNode],
        includeRoots: Bool = false,
        excludedPID: Int32 = 0,
        excludedPGID: Int32 = 0,
        extraOwnedPGIDs: Set<Int32> = []
    ) -> [ProcessTarget] {
        var childrenByParent: [Int32: [ProcessTreeNode]] = [:]
        var membersByPGID: [Int32: [ProcessTreeNode]] = [:]
        var byPID: [Int32: ProcessTreeNode] = [:]
        for node in nodes where node.pid > 1 && node.pid != excludedPID {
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

        for pid in roots where pid > 1 && pid != excludedPID {
            queue.append(pid)
        }
        if includeBundleHelpers {
            for node in nodes where node.pid > 1 && node.pid != excludedPID {
                if let bundlePath, node.applicationPath == bundlePath {
                    queue.append(node.pid)
                } else if node.inCompanionContainer {
                    queue.append(node.pid)
                }
            }
        }
        for pgid in extraOwnedPGIDs where pgid > 1 && pgid != excludedPGID {
            ownedPGIDs.insert(pgid)
            for member in membersByPGID[pgid] ?? [] where member.pid != excludedPID {
                queue.append(member.pid)
            }
        }

        while let current = queue.popLast() {
            guard current > 1, current != excludedPID, visited.insert(current).inserted else { continue }
            for child in childrenByParent[current] ?? [] where child.pid != excludedPID && !visited.contains(child.pid) {
                queue.append(child.pid)
            }
            if current != excludedPGID && ownedPGIDs.insert(current).inserted {
                for member in membersByPGID[current] ?? [] where member.pid != excludedPID && !visited.contains(member.pid) {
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
