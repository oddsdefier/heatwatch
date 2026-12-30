import Foundation
import Darwin
import HeatWatchCore

private final class AgentFakeHardware: HardwareAdapter {
    var isSMCOpen: Bool = true
    var cpuTemp: Double = 62.0
    var thermal: ThermalPressure = .normal
    var memoryPressure: Int32 = 1
    var processes: [NativeProcessSample] = []
    var paths: [Int32: String] = [:]
    var awake: Double = 100
    var monotonic: Double = 100
    var now = Date(timeIntervalSince1970: 1_700_000_000)
    var memoryStats = MemoryStats.unavailable
    var clockMHz = Double.nan
    var titles: [Int32: String] = [:]

    func readCPUClockMHz() -> Double { clockMHz }
    func readMemoryStats() -> MemoryStats { memoryStats }
    func readProcessTitle(pid: Int32) -> String { titles[pid] ?? "" }
    func openSMC() -> Bool { isSMCOpen = true; return true }
    func closeSMC() { isSMCOpen = false }
    func readSMC(_ key: String) -> Double {
        if key == "Tp01" { return cpuTemp }
        if key == "TB0T" { return 31.0 }
        if key == "FNum" { return 1 }
        if key == "F0Ac" { return 1800 }
        return .nan
    }
    func readPowerInfo() -> (charging: Int32, powerWatts: Double) { (0, 18.5) }
    func readGPUUsage() -> Double { 12.0 }
    func readMemoryPressureLevel() -> Int32 { memoryPressure }
    func readCPUTopology() -> CPUTopology { CPUTopology(logical: 10, performance: 4, efficiency: 6) }
    func readCPUBrand() -> String { "Apple M4" }
    func readThermalPressure() -> ThermalPressure { thermal }
    func readNativeProcesses() -> [NativeProcessSample]? { processes }
    func readProcessPath(pid: Int32) -> String { paths[pid] ?? "" }
    func readPSFallbackOutput() -> String? { "" }
    func awakeSeconds() -> Double { awake }
    func monotonicSeconds() -> Double { monotonic }
    func currentDate() -> Date { now }
}

final class ThrottleFakeAdapter: ProcessAdapter, @unchecked Sendable {
    private let lock = NSLock()
    var nodes: [Int32: ProcessTreeNode] = [:]
    var throttleLog: [(pid: Int32, enabled: Bool)] = []
    var lateForkNode: ProcessTreeNode?
    /// macOS refuses throttle calls that match: the value is the `enabled` argument.
    var refusedThrottles: Set<Bool> = []
    var refusesSignals = false
    private var scans = 0

    init(_ list: [ProcessTreeNode]) {
        for n in list { nodes[n.pid] = n }
    }

    func captureUserTree(targetBundle: String?, bundleIdentifier: String?) async -> [ProcessTreeNode] {
        lock.withLock {
            scans += 1
            if scans == 2, let late = lateForkNode {
                nodes[late.pid] = late
                lateForkNode = nil
            }
            return Array(nodes.values)
        }
    }

    func isAlive(pid: Int32, birth: UInt64) -> Bool {
        lock.withLock { nodes[pid]?.birth == birth }
    }

    func signal(pid: Int32, birth: UInt64, signal: Int32) -> SignalOutcome {
        lock.withLock { nodes[pid]?.birth == birth ? (refusesSignals ? .failed : .sent) : .gone }
    }

    func setBackgroundThrottle(pid: Int32, birth: UInt64, enabled: Bool) -> SignalOutcome {
        lock.withLock {
            guard nodes[pid]?.birth == birth else { return .gone }
            if refusedThrottles.contains(enabled) { return .failed }
            throttleLog.append((pid, enabled))
            return .sent
        }
    }

    func selfPID() -> Int32 { 99999 }
    func selfPGID() -> Int32 { 88888 }
    func sleep(milliseconds: Int) async {}
}

enum AgentMonitorChecks {
    static func run() async throws {
        checkCatalog()
        checkAgentFoundAfterExec()
        checkAgentFoundByTitle()
        checkClockSpeed()
        try checkAgentAttributionAndPrivacy()
        await checkProcessControllerThrottling()
        checkAgentAdvisor()
        checkAgentGuardHysteresis()
        checkGuardExemptionsAndActivityLog()
        print("Passed AI agent catalog, attribution, memory ranking, E-core throttling, advisor, guard hysteresis, and guard log checks.")
    }

    private static func checkCatalog() {
        let claude = AgentCatalog.match(
            name: "claude",
            app: "claude",
            executablePath: "/Users/me/.local/share/claude/versions/2.1.0/claude",
            applicationPath: nil
        )
        precondition(claude == AgentMatch(id: "claude-code", name: "Claude Code", kind: .codingAgent))

        let codex = AgentCatalog.match(
            name: "codex-aarch64-apple-darwin",
            app: "codex-aarch64-apple-darwin",
            executablePath: "/opt/homebrew/lib/node_modules/@openai/codex/vendor/codex-aarch64-apple-darwin",
            applicationPath: nil
        )
        precondition(codex == AgentMatch(id: "codex", name: "Codex", kind: .codingAgent))

        let antigravity = AgentCatalog.match(
            name: "language_server_macos_arm",
            app: "Antigravity",
            executablePath: "/Applications/Antigravity.app/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm",
            applicationPath: "/Applications/Antigravity.app"
        )
        precondition(antigravity == AgentMatch(id: "antigravity", name: "Antigravity", kind: .aiIDE))

        let ollama = AgentCatalog.match(
            name: "ollama_llama_server",
            app: "ollama_llama_server",
            executablePath: "/opt/homebrew/bin/ollama_llama_server",
            applicationPath: nil
        )
        precondition(ollama == AgentMatch(id: "ollama", name: "Ollama", kind: .localModel))

        // Non-agents must never match.
        precondition(AgentCatalog.match(
            name: "Safari",
            app: "Safari",
            executablePath: "/Applications/Safari.app/Contents/MacOS/Safari",
            applicationPath: "/Applications/Safari.app"
        ) == nil)
        precondition(AgentCatalog.match(
            name: "amp",
            app: "amp",
            executablePath: "/usr/local/bin/amp",
            applicationPath: nil
        ) == nil)
        // Amp matched when thread title is "amp" and executable lives under an amp/sourcegraph path.
        precondition(AgentCatalog.match(
            name: "node",
            app: "node",
            executablePath: "/Users/me/.amp/bin/node",
            applicationPath: nil,
            title: "amp"
        )?.id == "amp")
        // Strict companion path check must reject unrelated substrings like /projects/claude-notes/.
        precondition(AgentCatalog.match(
            name: "helper",
            app: "Claude",
            executablePath: "/Users/me/projects/claude-notes/helper",
            applicationPath: nil
        ) == nil)
        // bundleBasename must only strip trailing .app (not arbitrary 4-char suffixes).
        precondition(AgentCatalog.match(
            name: "tool",
            app: "tool",
            executablePath: "/Applications/Cursor.bak/tool",
            applicationPath: "/Applications/Cursor.bak"
        ) == nil)

        // Each path comes from a real install layout.
        let expected: [(path: String, app: String?, id: String?)] = [
            ("/Users/me/.local/share/claude/versions/2.1.354", nil, "claude-code"),
            ("/Users/me/Library/Application Support/Claude/claude-code/2.1.0/claude.app/Contents/MacOS/claude",
             "/Users/me/Library/Application Support/Claude/claude-code/2.1.0/claude.app", "claude-code"),
            ("/Applications/Claude.app/Contents/MacOS/Claude", "/Applications/Claude.app", "claude-desktop"),
            ("/Users/me/.codex/packages/standalone/releases/0.178.0-aarch64-apple-darwin/bin/codex", nil, "codex"),
            ("/Applications/ChatGPT.app/Contents/Resources/codex", "/Applications/ChatGPT.app", "codex"),
            ("/Applications/ChatGPT.app/Contents/MacOS/ChatGPT", "/Applications/ChatGPT.app", "chatgpt"),
            ("/Users/me/.local/share/devin/cli/_versions/3000.17.20/bin/devin", nil, "devin"),
            ("/Users/me/.local/bin/agy", nil, "agy"),
            ("/Users/me/.local/share/cursor-agent/versions/2026.01.01/node", nil, "cursor-agent"),
            ("/Users/me/.local/bin/droid", nil, "droid"),
            ("/opt/homebrew/bin/crush", nil, "crush"),
            ("/Users/me/.grok/downloads/grok-macos-aarch64", nil, "grok"),
            ("/Users/me/.grok/downloads/grok-1.0.116-macos-aarch64", nil, "grok"),
            ("/Users/me/.grok/bin/grok-1.0.116", nil, "grok"),
            ("/Users/me/.grok/downloads/agent-host-2.0.25-macos-aarch64", nil, "grok"),
            ("/opt/homebrew/lib/node_modules/@xai-official/grok/bin/grok-native", nil, "grok"),
            ("/Users/me/grok-build/target/release/xai-grok-pager", nil, "grok"),
            ("/Applications/Grok Bot.app/Contents/MacOS/Grok Bot", "/Applications/Grok Bot.app", nil),
            ("/Applications/Gemini.app/Contents/MacOS/Gemini", "/Applications/Gemini.app", "gemini"),
            ("/opt/homebrew/bin/gemini", nil, "gemini-cli"),
            ("/Applications/OpenCode.app/Contents/MacOS/OpenCode", "/Applications/OpenCode.app", "opencode"),
            ("/Users/me/devin/build/server", nil, nil),
            ("/bin/zsh", nil, nil)
        ]
        for item in expected {
            let name = item.path.split(separator: "/").last.map(String.init) ?? ""
            let match = AgentCatalog.match(
                name: name, app: name, executablePath: item.path, applicationPath: item.app
            )
            precondition(match?.id == item.id, "\(item.path) matched \(match?.id ?? "nothing")")
        }
    }

    /// A shell can start an agent with exec. The PID and birth time stay the same.
    private static func checkAgentFoundAfterExec() {
        let hw = AgentFakeHardware()
        hw.paths = [500: "/bin/zsh"]
        func process(cpuNS: UInt64, imageTag: UInt64) -> NativeProcessSample {
            NativeProcessSample(
                pid: 500, ppid: 1, birthNS: 50, bsdBirth: 50, cpuNS: cpuNS,
                memoryBytes: 90_000_000, isOwnUser: true, imageTag: imageTag
            )
        }
        hw.processes = [process(cpuNS: 0, imageTag: 1)]
        let engine = SamplingEngine(hardware: hw)
        precondition(engine.sample().snapshot.agents.isEmpty)

        hw.paths[500] = "/Users/me/.codex/packages/standalone/releases/0.178.0/bin/codex"
        hw.processes = [process(cpuNS: 200_000_000, imageTag: 2)]
        hw.awake += 2
        hw.monotonic += 2
        hw.now += 2
        let agents = engine.sample().snapshot.agents
        precondition(agents.map(\.id) == ["codex"], "Agent missed after exec: \(agents.map(\.id))")
    }

    /// Pi and Hermes run as plain `node` and `python`, and set their title after they start.
    private static func checkAgentFoundByTitle() {
        for (path, title, expected) in [
            ("/opt/homebrew/bin/node", "pi", ["pi"]),
            ("/usr/bin/python3.13", "hermes", ["hermes"]),
            ("/opt/homebrew/bin/node", "node-MainThread", []),
            ("/opt/homebrew/bin/node", "pipeline", [])
        ] {
            let hw = AgentFakeHardware()
            hw.paths = [500: path]
            let engine = SamplingEngine(hardware: hw)
            for (step, name) in ["", title].enumerated() {
                hw.titles[500] = name
                hw.processes = [NativeProcessSample(
                    pid: 500, ppid: 1, birthNS: 50, bsdBirth: 50, cpuNS: UInt64(step) * 200_000_000,
                    memoryBytes: 90_000_000, isOwnUser: true, imageTag: UInt64(step + 1)
                )]
                hw.awake += 2
                hw.monotonic += 2
                hw.now += 2
                let ids = engine.sample().snapshot.agents.map(\.id)
                precondition(ids == (step == 0 ? [] : expected), "Title \(name) gave \(ids)")
            }
        }
        precondition(AgentCatalog.match(name: "hermes", app: "hermes", executablePath: "/x/hermes", applicationPath: nil) == nil)
    }

    private static func checkClockSpeed() {
        let hw = AgentFakeHardware()
        let engine = SamplingEngine(hardware: hw)
        hw.clockMHz = 2_140
        precondition(engine.sample().snapshot.cpuFrequencyGHz == 2.14)
        precondition(engine.sample(includeProcesses: false).snapshot.cpuFrequencyGHz == 2.14)
        for invalid in [Double.nan, 0, -1, 50, 20_000, .infinity] {
            hw.clockMHz = invalid
            precondition(engine.sample().snapshot.cpuFrequencyGHz == nil, "Accepted clock \(invalid)")
        }
    }

    private static func checkAgentAttributionAndPrivacy() throws {
        let hw = AgentFakeHardware()
        let gib: UInt64 = 1 << 30
        hw.memoryStats = MemoryStats(
            physicalBytes: 16 * gib, swapUsedBytes: 4 * gib + gib / 2,
            swapTotalBytes: 6 * gib, compressedBytes: 6 * gib
        )
        hw.paths = [
            100: "/Applications/Cursor.app/Contents/MacOS/Cursor",
            101: "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper.app/Contents/MacOS/Cursor Helper",
            110: "/bin/zsh",
            200: "/Users/me/.local/share/claude/versions/2.1.0/claude",
            201: "/usr/bin/swift-frontend",
            202: "/opt/homebrew/bin/node",
            300: "/opt/homebrew/bin/ollama",
            301: "/opt/homebrew/bin/ollama_llama_server"
        ]

        // Baseline sample
        hw.processes = [
            NativeProcessSample(pid: 100, ppid: 1, birthNS: 10, bsdBirth: 10, cpuNS: 1_000_000_000, memoryBytes: 400_000_000, isOwnUser: true),
            NativeProcessSample(pid: 101, ppid: 100, birthNS: 11, bsdBirth: 11, cpuNS: 2_000_000_000, memoryBytes: 500_000_000, isOwnUser: true),
            NativeProcessSample(pid: 110, ppid: 100, birthNS: 12, bsdBirth: 12, cpuNS: 100_000_000, memoryBytes: 10_000_000, isOwnUser: true),
            NativeProcessSample(pid: 200, ppid: 110, birthNS: 13, bsdBirth: 13, cpuNS: 1_000_000_000, memoryBytes: 180_000_000, isOwnUser: true),
            NativeProcessSample(pid: 201, ppid: 200, birthNS: 14, bsdBirth: 14, cpuNS: 0, memoryBytes: 320_000_000, isOwnUser: true),
            NativeProcessSample(pid: 202, ppid: 200, birthNS: 15, bsdBirth: 15, cpuNS: 0, memoryBytes: 120_000_000, isOwnUser: true),
            NativeProcessSample(pid: 300, ppid: 1, birthNS: 16, bsdBirth: 16, cpuNS: 500_000_000, memoryBytes: 60_000_000, isOwnUser: true),
            NativeProcessSample(pid: 301, ppid: 300, birthNS: 17, bsdBirth: 17, cpuNS: 500_000_000, memoryBytes: 4_200_000_000, isOwnUser: true)
        ]

        let engine = SamplingEngine(hardware: hw)
        _ = engine.sample(includeProcesses: true)

        // Advance 5 seconds: Claude Code's swift-frontend burns 180% CPU, node burns 40%, Cursor Helper burns 20%, Ollama idle with 4.2GB RAM.
        hw.awake += 5
        hw.monotonic += 5
        hw.now = hw.now.addingTimeInterval(5)
        hw.processes = [
            NativeProcessSample(pid: 100, ppid: 1, birthNS: 10, bsdBirth: 10, cpuNS: 1_100_000_000, memoryBytes: 400_000_000, isOwnUser: true),
            NativeProcessSample(pid: 101, ppid: 100, birthNS: 11, bsdBirth: 11, cpuNS: 3_000_000_000, memoryBytes: 500_000_000, isOwnUser: true),
            NativeProcessSample(pid: 110, ppid: 100, birthNS: 12, bsdBirth: 12, cpuNS: 100_000_000, memoryBytes: 10_000_000, isOwnUser: true),
            NativeProcessSample(pid: 200, ppid: 110, birthNS: 13, bsdBirth: 13, cpuNS: 1_500_000_000, memoryBytes: 180_000_000, isOwnUser: true),
            NativeProcessSample(pid: 201, ppid: 200, birthNS: 14, bsdBirth: 14, cpuNS: 9_000_000_000, memoryBytes: 320_000_000, isOwnUser: true),
            NativeProcessSample(pid: 202, ppid: 200, birthNS: 15, bsdBirth: 15, cpuNS: 2_000_000_000, memoryBytes: 120_000_000, isOwnUser: true),
            NativeProcessSample(pid: 300, ppid: 1, birthNS: 16, bsdBirth: 16, cpuNS: 500_000_000, memoryBytes: 60_000_000, isOwnUser: true),
            NativeProcessSample(pid: 301, ppid: 300, birthNS: 17, bsdBirth: 17, cpuNS: 500_000_000, memoryBytes: 4_200_000_000, isOwnUser: true)
        ]

        let obs = engine.sample(includeProcesses: true)
        let agents = obs.snapshot.agents
        precondition(agents.count == 3, "Expected Claude Code, Cursor, and Ollama; got \(agents.map(\.name))")

        // Claude Code must separate out of Cursor's integrated terminal and include swift-frontend + node.
        let claude = agents[0]
        precondition(claude.id == "claude-code" && claude.processCount == 3)
        precondition(abs(claude.cpu - 230.0) < 1.0, "Expected ~230% CPU for Claude Code tree, got \(claude.cpu)")
        precondition(claude.workerNames.contains("swift-frontend") && claude.workerNames.contains("node"))
        let claudeCtrl = obs.controls.agentControl(for: "claude-code")
        precondition(claudeCtrl.primaryPID == 200 && claudeCtrl.rootPIDs == [200] && claudeCtrl.applicationPaths.isEmpty)

        // Cursor must contain only Cursor + Helper + zsh (NOT Claude Code's 230%!).
        let cursor = agents.first { $0.id == "cursor" }!
        precondition(cursor.processCount == 3 && abs(cursor.cpu - 22.0) < 1.0, "Expected ~22% for Cursor, got \(cursor.cpu)")
        precondition(obs.controls.agentControl(for: "cursor").primaryApplicationPath == "/Applications/Cursor.app")

        // Idle Ollama must still surface in Agents with loaded RAM footprint.
        let ollama = agents.first { $0.id == "ollama" }!
        precondition(ollama.kind == .localModel && ollama.processCount == 2 && ollama.memoryMB >= 4000)

        // Memory telemetry passes through unchanged; unavailable fields stay nil.
        precondition(obs.snapshot.memory == hw.memoryStats)

        // Idle groups with large footprints still rank. Ollama sits idle with ~4.2 GB.
        let leaders = obs.snapshot.memoryLeaders
        precondition(!leaders.isEmpty && leaders.count <= 8, "Expected 1–8 memory leaders, got \(leaders.count)")
        precondition(zip(leaders, leaders.dropFirst()).allSatisfy { $0.memoryMB >= $1.memoryMB }, "Memory leaders must sort by size")
        // Tree groups stop at the nearest .app ancestor. Bare CLI binaries such as Ollama stay per process.
        let top = leaders[0]
        precondition(top.name == "ollama_llama_server" && top.processCount == 1 && top.memoryMB >= 4000,
                     "Expected idle Ollama server first, got \(top)")
        precondition(!top.isSystem)
        // Cursor.app owns its helper, its terminal, and the Claude Code subtree: 6 processes, 1.53 GB in bytes, 1459.1 MiB.
        let cursorGroup = leaders.first { $0.processCount == 6 }
        precondition(cursorGroup != nil && abs(cursorGroup!.memoryMB - 1459.1) < 0.1,
                     "Expected Cursor tree to sum 6 processes, got \(leaders)")

        // Export privacy check: Snapshot + CompactReport must never leak filesystem paths or birth stamps.
        let snapJSON = String(decoding: try JSONEncoder().encode(obs.snapshot), as: UTF8.self)
        precondition(!snapJSON.contains("/Users/me") && !snapJSON.contains("executablePath") && !snapJSON.contains("bsdBirth"))
        let compactJSON = String(decoding: try CompactReport(observation: obs, redacted: true).jsonData(), as: UTF8.self)
        precondition(compactJSON.contains("Claude Code") && !compactJSON.contains("/Users/me") && !compactJSON.contains("/Applications/"))

        // Projection check with throttled PID overlay
        let projected = ThermalAssessment.projectAgents(from: obs, normalizeByChip: false, throttledPIDs: [200])
        precondition(projected.rows[0].isThrottled && projected.rows[0].subtitle == "E-cores")
        precondition(!projected.rows[1].isThrottled)
    }

    private static func checkProcessControllerThrottling() async {
        let adapter = ThrottleFakeAdapter([
            ProcessTreeNode(pid: 500, ppid: 100, pgid: 500, birth: 50),
            ProcessTreeNode(pid: 501, ppid: 500, pgid: 500, birth: 51),
            ProcessTreeNode(pid: 600, ppid: 100, pgid: 600, birth: 60),
            ProcessTreeNode(pid: 700, ppid: 1, pgid: 88888, birth: 70) // HeatWatch's own PGID -> excluded
        ])
        adapter.lateForkNode = ProcessTreeNode(pid: 502, ppid: 500, pgid: 500, birth: 52)
        let controller = ProcessController(adapter: adapter)

        // Manual throttle on 500 catches 500, 501, and late fork 502.
        let manualOutcome = await controller.throttleTree(ProcessScope(ContributorControl(rootPIDs: [500])), automatic: false)
        precondition(manualOutcome == .changed(count: 3), "Expected 3 throttled processes, got \(manualOutcome)")

        // Auto-throttle on 600.
        let autoOutcome = await controller.throttleTree(ProcessScope(ContributorControl(rootPIDs: [600])), automatic: true)
        precondition(autoOutcome == .changed(count: 1))
        let liveThrottled = await controller.throttledPIDs()
        precondition(liveThrottled == Set([500, 501, 502, 600]))

        // Auto-restore must ONLY restore 600 and preserve user's manual E-core lock on 500..502.
        let restoredAuto = await controller.restoreAllThrottled(onlyAutomatic: true)
        precondition(restoredAuto == 1)
        let afterAuto = await controller.throttledPIDs()
        precondition(afterAuto == Set([500, 501, 502]))

        // Full restore clears remaining manual targets.
        let restoredManual = await controller.restoreAllThrottled(onlyAutomatic: false)
        precondition(restoredManual == 3)
        let remainingThrottled = await controller.throttledPIDs()
        precondition(remainingThrottled.isEmpty)

        // A refused restore keeps the throttle on record, so a later restore can retry it.
        _ = await controller.throttleTree(ProcessScope(ContributorControl(rootPIDs: [600])), automatic: true)
        adapter.refusedThrottles = [false]
        let refusedAll = await controller.restoreAllThrottled(onlyAutomatic: true)
        precondition(refusedAll == 0)
        let refusedTree = await controller.unthrottleTree(ProcessScope(ContributorControl(rootPIDs: [600])))
        precondition(refusedTree == .failed)
        let stillThrottled = await controller.throttledPIDs()
        precondition(stillThrottled == [600], "Refused restore must keep the throttle on record")
        adapter.refusedThrottles = []
        let retried = await controller.restoreAllThrottled(onlyAutomatic: true)
        precondition(retried == 1)
    }

    private static func checkAgentAdvisor() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let ollama = AgentContributor(
            id: "ollama", name: "Ollama", kind: .localModel,
            cpu: 220, averageCPU: 210, processCount: 2, workerNames: ["ollama_llama_server"],
            memoryMB: 8192, diskMBPerSec: 0, burnSeconds: 180
        )
        let snap = Snapshot(
            date: now, chip: "Apple M4", sensors: [], cpuTemperature: 86, cpuPeak: 91,
            gpuTemperature: 72, batteryTemperature: 39, fanRPM: 3500, fanCount: 1,
            gpuUsage: 85, charging: true, systemPowerWatts: 34.0, memoryPressure: .warning,
            cpuCores: 10, performanceCores: 4, efficiencyCores: 6, thermalState: .normal,
            contributors: [], treeContributors: [], agents: [ollama],
            processes: [], orphanedProcesses: [], observedProcesses: 10,
            sampleSeconds: 5, evidenceSeconds: 30, explanation: "Hot", notice: nil
        )
        let report = AgentAdvisor.analyze(agent: ollama, snapshot: snap)
        precondition(report.recommendedWorkers >= 1 && report.recommendedWorkers <= 4)
        precondition(report.guardrailSnippet.contains("OLLAMA_NUM_PARALLEL"))
        precondition(!report.recommendations.isEmpty)
        // Charging with hot battery (39C) and high CPU must surface charging-heat in the top 3 recommendations.
        precondition(report.recommendations.contains { $0.id == "charging-heat" },
                     "Charging heat recommendation must appear in top 3: \(report.recommendations.map(\.id))")

        // .unavailable memory pressure must NOT claim elevated memory pressure.
        let unavailMemSnap = Snapshot(
            date: now, chip: "Apple M4", sensors: [], cpuTemperature: 60, cpuPeak: 65,
            gpuTemperature: 50, batteryTemperature: 32, fanRPM: 1800, fanCount: 1,
            gpuUsage: 10, charging: false, systemPowerWatts: 18.0, memoryPressure: .unavailable,
            cpuCores: 10, performanceCores: 4, efficiencyCores: 6, thermalState: .normal,
            contributors: [], treeContributors: [], agents: [ollama],
            processes: [], orphanedProcesses: [], observedProcesses: 10,
            sampleSeconds: 5, evidenceSeconds: 30, explanation: "Warm", notice: nil
        )
        let unavailMemReport = AgentAdvisor.analyze(agent: ollama, snapshot: unavailMemSnap)
        precondition(!unavailMemReport.observedPatterns.contains { $0.lowercased().contains("unavailable memory pressure") },
                     "Unavailable memory pressure must not be flagged as elevated")
        let gemini = AgentContributor(
            id: "gemini-cli", name: "Gemini CLI", kind: .codingAgent,
            cpu: 50, averageCPU: 0, processCount: 1, memoryMB: 100
        )
        precondition(AgentAdvisor.analyze(agent: gemini, snapshot: snap).guardrailSnippet.contains("--max-temp 88 -- gemini"))
        precondition(!AgentAdvisor.analyze(agent: gemini, snapshot: snap).guardrailSnippet.contains("gemini-cli"))
        precondition(gemini.averageOrLiveCPU == 50 && gemini.effectiveCPU == 50)
    }

    private static func checkAgentGuardHysteresis() {
        var engine = AgentGuardEngine()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let agent = AgentContributor(
            id: "claude-code", name: "Claude Code", kind: .codingAgent,
            cpu: 180, averageCPU: 170, processCount: 4, memoryMB: 600, burnSeconds: 90
        )
        let ctrl = ControlIndex(
            byApp: [:],
            byTreeApp: [:],
            byAgent: ["claude-code": ContributorControl(primaryPID: 200, primaryBSDBirth: 20, rootPIDs: [200], isOwnUser: true)],
            byPID: [901: ProcessControl(ppid: 1, bsdBirth: 91, isOwnUser: true)]
        )
        func obs(offset: TimeInterval, temp: Double, pressure: ThermalPressure = .normal, orphans: [ProcessReading] = []) -> SampleObservation {
            let snap = Snapshot(
                date: base.addingTimeInterval(offset), chip: "Apple M4", sensors: [],
                cpuTemperature: temp, cpuPeak: temp, gpuTemperature: 45, batteryTemperature: 32,
                fanRPM: 2000, fanCount: 1, gpuUsage: 10, charging: false, systemPowerWatts: 25,
                memoryPressure: .normal, cpuCores: 10, thermalState: pressure,
                contributors: [], treeContributors: [], agents: [agent],
                processes: [], orphanedProcesses: orphans, observedProcesses: 8,
                sampleSeconds: 5, evidenceSeconds: 30, explanation: "OK", notice: nil
            )
            return SampleObservation(snapshot: snap, controls: ctrl)
        }

        let enabled = AgentGuardSettings(autoThrottleHotAgents: true, autoPauseDetachedAgentWorkers: true)

        // 0s & 50s at 84 °C -> not yet 60s, no throttle action.
        precondition(engine.evaluate(observation: obs(offset: 0, temp: 84), settings: enabled).isEmpty)
        precondition(engine.evaluate(observation: obs(offset: 50, temp: 85), settings: enabled).isEmpty)

        // 60s at 85 °C -> emits throttleAgent once.
        let triggered = engine.evaluate(observation: obs(offset: 60, temp: 85), settings: enabled)
        precondition(triggered.count == 1)
        if case .throttleAgent(let id, _, _) = triggered[0] {
            precondition(id == "claude-code")
        } else {
            preconditionFailure("Expected throttleAgent action")
        }

        // Still hot at 70s -> already throttled, no duplicate action.
        precondition(engine.evaluate(observation: obs(offset: 70, temp: 86), settings: enabled).isEmpty)

        // Hysteresis zone (72 °C): does not restore early.
        precondition(engine.evaluate(observation: obs(offset: 90, temp: 72), settings: enabled).isEmpty)
        precondition(engine.evaluate(observation: obs(offset: 130, temp: 70), settings: enabled).isEmpty)

        // Cool below 65 °C: waits 30s then restores.
        precondition(engine.evaluate(observation: obs(offset: 150, temp: 62), settings: enabled).isEmpty)
        precondition(engine.evaluate(observation: obs(offset: 170, temp: 60), settings: enabled).isEmpty)
        let restored = engine.evaluate(observation: obs(offset: 180, temp: 60), settings: enabled)
        precondition(restored == [.restoreAutoThrottledAgents])

        // Detached worker burning 190s -> auto-pauses once with cooldown.
        let orphan = ProcessReading(pid: 901, name: "node", app: "node", cpu: 95, burnSeconds: 190, isOrphaned: true)
        let paused = engine.evaluate(observation: obs(offset: 200, temp: 60, orphans: [orphan]), settings: enabled)
        precondition(paused == [.pauseDetachedWorker(pid: 901, birth: 91, name: "node")])
        precondition(engine.evaluate(observation: obs(offset: 210, temp: 60, orphans: [orphan]), settings: enabled).isEmpty)
    }

    private static func checkGuardExemptionsAndActivityLog() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let agent = AgentContributor(
            id: "claude-code", name: "Claude Code", kind: .codingAgent,
            cpu: 180, averageCPU: 170, processCount: 4, memoryMB: 600, burnSeconds: 90
        )
        let control = ContributorControl(primaryPID: 200, primaryBSDBirth: 20, rootPIDs: [200], isOwnUser: true)
        let ctrl = ControlIndex(
            byApp: [:], byTreeApp: [:], byAgent: ["claude-code": control],
            byPID: [901: ProcessControl(ppid: 1, bsdBirth: 91, isOwnUser: true)]
        )
        let orphan = ProcessReading(pid: 901, name: "node", app: "node", cpu: 95, burnSeconds: 190, isOrphaned: true)
        func obs(offset: TimeInterval, temp: Double) -> SampleObservation {
            let snap = Snapshot(
                date: base.addingTimeInterval(offset), chip: "Apple M4", sensors: [],
                cpuTemperature: temp, cpuPeak: temp, gpuTemperature: 45, batteryTemperature: 32,
                fanRPM: 2000, fanCount: 1, gpuUsage: 10, charging: false, systemPowerWatts: 25,
                memoryPressure: .normal, cpuCores: 10, thermalState: .normal,
                contributors: [], treeContributors: [], agents: [agent],
                processes: [], orphanedProcesses: [orphan], observedProcesses: 8,
                sampleSeconds: 5, evidenceSeconds: 30, explanation: "OK", notice: nil
            )
            return SampleObservation(snapshot: snap, controls: ctrl)
        }

        // Exempt names block both throttle and auto-pause.
        var exemptEngine = AgentGuardEngine()
        let exempt = AgentGuardSettings(
            autoThrottleHotAgents: true, autoPauseDetachedAgentWorkers: true,
            exemptNames: ["Claude Code", "node"]
        )
        for offset in stride(from: 0.0, through: 240.0, by: 10.0) {
            precondition(exemptEngine.evaluate(observation: obs(offset: offset, temp: 86), settings: exempt).isEmpty,
                         "Exempt agent and worker must never trigger guard actions")
        }

        // The log names trigger, target, outcome, and offers undo only for applied actions.
        let enabled = AgentGuardSettings(autoThrottleHotAgents: true, autoPauseDetachedAgentWorkers: true)
        let hot = obs(offset: 60, temp: 85).snapshot
        var log = GuardActivityLog()
        log.record(.throttleAgent(agentID: "claude-code", name: "Claude Code", control: control),
                   result: .process(.changed(count: 3)), snapshot: hot, settings: enabled)
        var event = log.events[0]
        precondition(event.kind == .throttled && event.target == "Claude Code" && event.pid == 200)
        precondition(event.trigger.contains("85°C") && event.trigger.contains("180%") && event.trigger.contains("15%"),
                     "Throttle trigger must state heat, agent CPU, and limit; got \(event.trigger)")
        precondition(event.outcome == "Applied to 3 processes." && event.undo == .unthrottle(control))

        // Undo clears the pending action and records the user reversal once.
        precondition(log.markUndone(id: event.id, at: hot.date, result: .changed(count: 3)))
        event = log.events[0]
        precondition(event.undo == nil && event.undoneAt == hot.date && event.outcome.hasSuffix("Undone by you."))
        precondition(!log.markUndone(id: event.id, at: hot.date, result: .changed(count: 3)))

        // Failed actions offer no undo.
        log.record(.pauseDetachedWorker(pid: 901, birth: 91, name: "node"),
                   result: .process(.failed), snapshot: hot, settings: enabled)
        precondition(log.events[0].undo == nil && log.events[0].trigger.contains("190s"))

        // A full restore removes stale throttle undos.
        log.record(.throttleAgent(agentID: "claude-code", name: "Claude Code", control: control),
                   result: .process(.changed(count: 1)), snapshot: hot, settings: enabled)
        log.record(.restoreAutoThrottledAgents, result: .restored(count: 1),
                   snapshot: obs(offset: 200, temp: 60).snapshot, settings: enabled)
        precondition(log.events[0].kind == .restored && log.events[0].outcome == "Restored 1 process.")
        precondition(log.events.allSatisfy { $0.kind != .throttled || $0.undo == nil })

        // The log stays bounded.
        for _ in 0..<(GuardActivityLog.capacity + 5) {
            log.record(.restoreAutoThrottledAgents, result: .restored(count: 0), snapshot: hot, settings: enabled)
        }
        precondition(log.events.count == GuardActivityLog.capacity)
    }
}
