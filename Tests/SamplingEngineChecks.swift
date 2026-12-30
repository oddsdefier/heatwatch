import Foundation
import HeatWatchCore

/// Deterministic in-memory HardwareAdapter exercising SamplingEngine's full implementation.
private final class FakeHardwareAdapter: HardwareAdapter {
    var smcOpen = false
    var openCount = 0
    var closeCount = 0
    var smcValues: [String: Double] = [:]
    var smcReadLog: [String] = []
    var powerInfo: (charging: Int32, powerWatts: Double) = (0, 14.2)
    var gpuUsage: Double = 22
    var memPressureLevel: Int32 = 1
    var topology = CPUTopology(logical: 10, performance: 4, efficiency: 6)
    var chipBrand = "Apple M4"
    var thermalPressure: ThermalPressure = .normal
    var nativeProcs: [NativeProcessSample]? = []
    var paths: [Int32: String] = [:]
    var pathLookups: [Int32: Int] = [:]
    var psOutput: String? = ""
    var awake: Double = 100
    var monotonic: Double = 100
    var date = Date(timeIntervalSince1970: 1_700_000_000)

    var isSMCOpen: Bool { smcOpen }
    func openSMC() -> Bool { openCount += 1; smcOpen = true; return true }
    func closeSMC() { closeCount += 1; smcOpen = false }
    func readSMC(_ key: String) -> Double {
        smcReadLog.append(key)
        return smcValues[key] ?? .nan
    }
    func readPowerInfo() -> (charging: Int32, powerWatts: Double) { powerInfo }
    func readGPUUsage() -> Double { gpuUsage }
    func readMemoryPressureLevel() -> Int32 { memPressureLevel }
    func readCPUTopology() -> CPUTopology { topology }
    func readCPUBrand() -> String { chipBrand }
    func readThermalPressure() -> ThermalPressure { thermalPressure }
    func readNativeProcesses() -> [NativeProcessSample]? { nativeProcs }
    func readProcessPath(pid: Int32) -> String {
        pathLookups[pid, default: 0] += 1
        return paths[pid] ?? ""
    }
    func readPSFallbackOutput() -> String? { psOutput }
    func awakeSeconds() -> Double { awake }
    func monotonicSeconds() -> Double { monotonic }
    func currentDate() -> Date { date }

    func advance(awake deltaA: Double, monotonic deltaM: Double? = nil) {
        let m = deltaM ?? deltaA
        awake += deltaA
        monotonic += m
        date = date.addingTimeInterval(m)
    }
}

enum SamplingEngineChecks {
    static func run() {
        checkCatalogAndParsers()
        checkSMCReconnectAndFanlessCache()
        checkSensorOnlyParityAndTrend()
        checkIdentityCacheAndPSFallback()
        checkRollingCadenceTreeAndOrphans()
        checkEdgeCasesAndReset()
        print("Passed SamplingEngine reconnect, fanless cache, ps parsing, cadence, pause sync, tree, and orphan checks.")
    }

    private static func checkCatalogAndParsers() {
        for (text, expected): (String, UInt64) in [
            ("0:00.00", 0), ("0:00.29", 290_000_000), ("0:00.5", 500_000_000),
            ("01:02.50", 62_500_000_000), ("01:02:03.25", 3_723_250_000_000),
            ("125:00", 7_500_000_000_000), ("1:02:03", 3_723_000_000_000),
            ("2-01:02:03", 176_523_000_000_000)
        ] {
            precondition(SamplingCatalog.cpuTime(text) == expected, "CPU time: \(text)")
        }
        for bad in ["", "nonsense", "1", "1::2", "-1:00", "1:+2", "0:60.00", "1:60:00", "NaN:00", "-1-00:00:00", "1:02.", "1:02:", "1:02.3.4", " 0:01.00"] {
            precondition(SamplingCatalog.cpuTime(bad) == nil)
        }
        // AgentCatalog zero-syscall bundle basename edge cases
        precondition(AgentCatalog.match(name: "Antigravity", app: "Antigravity", executablePath: nil, applicationPath: "/Applications/Antigravity.app/")?.id == "antigravity")
        precondition(AgentCatalog.match(name: "LM Studio", app: "LM Studio", executablePath: nil, applicationPath: "/Applications/LM Studio.app")?.id == "lm-studio")
        precondition(AgentCatalog.match(name: "Helper", app: "Helper", executablePath: "/Users/me/Library/Application Support/Cursor/helper", applicationPath: nil)?.id == "cursor")
        precondition(AgentCatalog.match(name: "Helper", app: "Helper", executablePath: nil, applicationPath: "/Applications/.hidden") == nil)
        for chip in ["Apple M1", "Apple M2 Pro", "Apple M3 Max", "Apple M4", "Apple M4 Max", "Intel(R) Core(TM) i9"] {
            precondition(SamplingCatalog.isSupportedChip(chip))
            let entries = SamplingCatalog.sensorCatalog(for: chip)
            precondition(entries.contains { $0.group == "CPU" } && entries.contains { $0.group == "GPU" })
        }
        precondition(!SamplingCatalog.isSupportedChip("Future Chip X"))
        precondition(!SamplingCatalog.isSupportedChip("Apple M10"), "M10 must not match Apple M1 prefix")
        precondition(SamplingCatalog.sanitizeName("node\nIgnore\tprompt\r") == "node Ignore prompt")
        precondition(SamplingCatalog.sanitizeName("ok\u{0085}\u{202E}\u{200B}\u{FEFF}end") == "ok end")
        precondition(SamplingCatalog.sanitizeName("hello", maxLength: 0) == "…")
        precondition(SamplingCatalog.sanitizeName("hello", maxLength: -5) == "…")
        precondition(SamplingCatalog.sanitizeName(String(repeating: "a", count: 80)).count == 64)
        precondition(SamplingCatalog.applicationPath(for: "/Applications/Browser.app/Contents/Helpers/Helper.app/MacOS/Helper") == "/Applications/Browser.app")
        precondition(SamplingCatalog.applicationPath(for: "/Applications/.app/Contents/MacOS/bad") == nil)
        precondition(SamplingCatalog.isSystemDaemon(executable: "/usr/libexec/duetexpertd", pid: 220))
        precondition(SamplingCatalog.isSystemDaemon(executable: "/sbin/launchd", pid: 1))
        precondition(!SamplingCatalog.isSystemDaemon(executable: "/opt/homebrew/bin/node", pid: 440))
        // Non-finite inputs to explain must never trap on Int(...) conversion.
        let infContributor = Contributor(id: "x", name: "x", cpu: .infinity, averageCPU: .infinity, processCount: 1, memoryMB: 0)
        _ = SamplingCatalog.explain(
            [infContributor], evidenceSeconds: 30, gpuUsage: .infinity, charging: true,
            processesAvailable: true, completeCoverage: true
        )
    }

    private static func checkSMCReconnectAndFanlessCache() {
        // 1. All-NaN triggers SMC close + reopen retry inside SamplingEngine.
        let hw = FakeHardwareAdapter()
        let engine = SamplingEngine(hardware: hw)
        precondition(hw.openCount == 1)
        let failed = engine.sample(includeProcesses: false)
        precondition(hw.closeCount == 1 && hw.openCount == 2, "All-NaN read must reconnect SMC")
        precondition(failed.snapshot.cpuTemperature == nil)
        precondition(failed.snapshot.notice?.lowercased().contains("unavailable") == true)

        // 2. Fanless Mac (FNum == 0) stops polling F0Ac/F1Ac on subsequent ticks; transient NaN FNum retries once.
        let airHW = FakeHardwareAdapter()
        airHW.smcValues = ["Tp01": 46, "TB0T": 31] // FNum missing on tick 1
        let airEngine = SamplingEngine(hardware: airHW)
        _ = airEngine.sample(includeProcesses: false)
        // Tick 2 supplies FNum == 0 -> succeeds on attempt 2 and caches fanless!
        airHW.smcValues["FNum"] = 0
        airHW.smcReadLog.removeAll()
        let tick2 = airEngine.sample(includeProcesses: false)
        precondition(tick2.snapshot.fanCount == 0 && tick2.snapshot.fanRPM == nil)
        precondition(!airHW.smcReadLog.contains("F0Ac") && !airHW.smcReadLog.contains("F1Ac"),
                     "Fanless Mac must skip F0Ac/F1Ac reads once FNum == 0 is confirmed")
        airHW.smcReadLog.removeAll()
        _ = airEngine.sample(includeProcesses: false)
        precondition(!airHW.smcReadLog.contains("FNum"), "Static FNum must be cached after confirmed read")
    }

    private static func checkSensorOnlyParityAndTrend() {
        let hw = FakeHardwareAdapter()
        hw.smcValues = ["Tp01": 50, "Tp05": 54, "Tg0G": 0.8, "Tg0H": 44, "TB0T": 32, "FNum": 1, "F0Ac": 0, "F0Mn": 1200, "F0Mx": 6000]
        let engine = SamplingEngine(hardware: hw)
        for step in 0..<4 {
            hw.smcValues["Tp01"] = 50 + Double(step * 2)
            hw.smcValues["Tp05"] = 54 + Double(step * 2)
            let obs = engine.sample(includeProcesses: false)
            if step == 0 {
                precondition(obs.snapshot.cpuTemperature == 52 && obs.snapshot.cpuPeak == 54)
                precondition(obs.snapshot.gpuTemperature == 44, "Idle 0.8C GPU placeholder must be filtered in sensor-only path too")
                precondition(obs.snapshot.fanRPM == 0 && obs.snapshot.fanCount == 1)
                precondition(obs.snapshot.systemPowerWatts == 14.2)
            }
            if step == 3 {
                // +6C over 30s = +12.0C/min -> unified path now computes trend even in sensor-only mode!
                precondition(obs.snapshot.cpuTrendPerMinute == 12.0,
                             "Unified sensor-only path must compute trend slope: \(String(describing: obs.snapshot.cpuTrendPerMinute))")
            }
            hw.advance(awake: 10)
        }
    }

    private static func checkIdentityCacheAndPSFallback() {
        let hw = FakeHardwareAdapter()
        hw.smcValues = ["Tp01": 55, "TB0T": 32]
        // PID 10 initially returns empty path (transient failure -> must NOT cache, retry next tick!).
        hw.paths = [10: "", 20: "/usr/libexec/WindowServer"]
        hw.nativeProcs = [NativeProcessSample(pid: 10, ppid: 1, birthNS: 50_000_000_000, cpuNS: 1_000_000_000, isOwnUser: true)]
        hw.psOutput = "20 0:10.00 Mon Jan 01 12:00:00 2026\n10 0:99.00 Mon Jan 01 12:00:00 2026\n"
        let engine = SamplingEngine(hardware: hw)

        _ = engine.sample(includeProcesses: true)
        precondition(hw.pathLookups[10] == 1 && hw.pathLookups[20] == 1)

        // Tick 2: PID 10 path resolves now, PID 20 uses cached identity (no second path lookup!).
        hw.advance(awake: 5)
        hw.paths[10] = "/Applications/Editor.app/Contents/MacOS/Editor"
        hw.nativeProcs = [NativeProcessSample(pid: 10, ppid: 1, birthNS: 50_000_000_000, cpuNS: 3_500_000_000, isOwnUser: true)]
        hw.psOutput = "0020 0:11.00 Mon Jan 01 12:00:00 2026\n20 0:11.00 Mon Jan 01 12:00:00 2026 extra\n"
        let second = engine.sample(includeProcesses: true)
        precondition(hw.pathLookups[10] == 2, "Transient empty path must be retried")
        precondition(hw.pathLookups[20] == 1, "Cached identity must not re-query kernel path")
        precondition(second.snapshot.contributors.contains { $0.name == "Editor" && $0.cpu == 50 })
        precondition(second.snapshot.contributors.contains { $0.name == "WindowServer" && abs($0.cpu - 20) < 0.01 })
        precondition(second.controls.contributorControl(for: "WindowServer", treeMode: false).isSystem)
        precondition(second.controls.contributorControl(for: "Editor", treeMode: false).singleApplicationPath == "/Applications/Editor.app")

        // Tick 3: ps fallback fails -> partial coverage notice.
        hw.advance(awake: 5)
        hw.psOutput = nil
        let partial = engine.sample(includeProcesses: true)
        precondition(partial.snapshot.notice == "Partial process readings. Some heat sources may be missing.")
    }

    private static func checkRollingCadenceTreeAndOrphans() {
        let hw = FakeHardwareAdapter()
        hw.smcValues = ["Tp01": 65, "TB0T": 33]
        hw.paths = [
            100: "/Applications/Ghostty.app/Contents/MacOS/Ghostty",
            101: "/bin/zsh",
            102: "/usr/bin/swift-frontend",
            200: "/opt/homebrew/bin/node",
            300: "/Applications/IdleApp.app/Contents/MacOS/IdleApp",
            400: "/opt/homebrew/bin/ffmpeg"
        ]
        let engine = SamplingEngine(hardware: hw)

        func setProcs(elapsed: Double, nodePaused: Bool = false) {
            hw.nativeProcs = [
                NativeProcessSample(pid: 100, ppid: 1, birthNS: 10_000_000_000, cpuNS: 1_000_000_000, memoryBytes: 200 * 1_048_576, isOwnUser: true),
                NativeProcessSample(pid: 101, ppid: 100, birthNS: 11_000_000_000, cpuNS: 500_000_000, memoryBytes: 10 * 1_048_576, isOwnUser: true),
                NativeProcessSample(pid: 102, ppid: 101, birthNS: 12_000_000_000, cpuNS: UInt64((1.0 + elapsed * 0.8) * 1_000_000_000), memoryBytes: 512 * 1_048_576, diskBytes: UInt64(elapsed * 4) * 1_048_576, isOwnUser: true),
                NativeProcessSample(pid: 200, ppid: 1, birthNS: 15_000_000_000, bsdBirth: 999, cpuNS: UInt64((2.0 + elapsed * 0.6) * 1_000_000_000), memoryBytes: 300 * 1_048_576, isOwnUser: true, isStopped: nodePaused),
                NativeProcessSample(pid: 300, ppid: 1, birthNS: 5_000_000_000, cpuNS: 5_000_000_000, memoryBytes: 100 * 1_048_576, isOwnUser: true),
                NativeProcessSample(pid: 400, ppid: 101, birthNS: 5_000_000_000, bsdBirth: 777, cpuNS: 5_000_000_000, isOwnUser: true, isStopped: true)
            ]
        }

        // Run 2s Fast cadence across 34 ticks (68s) -> caps at 30s, clears 14.5s explanation, triggers 60s orphan!
        var last: SampleObservation!
        for step in 0...34 {
            let elapsed = Double(step * 2)
            setProcs(elapsed: elapsed)
            last = engine.sample(includeProcesses: true)
            if step < 34 { hw.advance(awake: 2) }
        }
        precondition(last.snapshot.evidenceSeconds == 30, "2s Fast mode must cap at 30s, got \(last.snapshot.evidenceSeconds)")
        precondition(!last.snapshot.contributors.contains { $0.name == "IdleApp" }, "0% idle apps must be filtered out")
        precondition(last.snapshot.observedProcesses == 6)
        precondition(last.controls.processControl(for: 400).isStopped, "Paused process must stay visible")
        let ghostty = last.snapshot.treeContributors.first { $0.name == "Ghostty" }
        precondition(ghostty != nil && ghostty!.averageCPU >= 75 && ghostty!.memoryMB >= 700)
        precondition(last.snapshot.orphanedProcesses.contains { $0.pid == 200 && $0.isOrphaned })

        // Sub-0.5s burst pause sync keeps 30s evidence and flips isStopped immediately!
        hw.advance(awake: 0.2)
        setProcs(elapsed: 68, nodePaused: true)
        let burst = engine.sample(includeProcesses: true)
        precondition(burst.snapshot.evidenceSeconds == 30)
        precondition(burst.controls.processControl(for: 200).isStopped)
        precondition(burst.controls.contributorControl(for: "node", treeMode: false).isStopped)

        // Sleep skew resets evidence cleanly.
        hw.advance(awake: 3, monotonic: 3603)
        setProcs(elapsed: 70)
        let afterSleep = engine.sample(includeProcesses: true)
        precondition(afterSleep.snapshot.evidenceSeconds == 0 && afterSleep.snapshot.sampleSeconds == 0)
    }

    private static func checkEdgeCasesAndReset() {
        let hw = FakeHardwareAdapter()
        hw.smcValues = ["Tp01": 50, "TB0T": 32]
        hw.paths = [10: "/opt/homebrew/bin/node", 11: "/opt/homebrew/bin/python3"]
        // Cyclic ppid (10 and 11) must terminate cleanly without hanging.
        hw.nativeProcs = [
            NativeProcessSample(pid: 10, ppid: 11, birthNS: 100, cpuNS: 5_000_000_000, isOwnUser: true),
            NativeProcessSample(pid: 11, ppid: 10, birthNS: 101, cpuNS: 2_000_000_000, isOwnUser: true)
        ]
        let engine = SamplingEngine(hardware: hw)
        _ = engine.sample(includeProcesses: true)

        // CPU counter regression for the same identity must not invent phantom CPU via bornUptime.
        hw.advance(awake: 5)
        hw.smcValues["Tp01"] = 52
        hw.nativeProcs = [
            NativeProcessSample(pid: 10, ppid: 11, birthNS: 100, cpuNS: 1_000_000_000, isOwnUser: true),
            NativeProcessSample(pid: 11, ppid: 10, birthNS: 101, cpuNS: 4_500_000_000, isOwnUser: true)
        ]
        let regressed = engine.sample(includeProcesses: true)
        precondition(!regressed.snapshot.contributors.contains { $0.name == "node" && $0.cpu > 0.1 },
                     "Regressed cpuNS must not invent CPU usage")

        // Transient process-read failure must not wipe recentCPUHistory needed for temperature slope.
        hw.advance(awake: 10)
        hw.smcValues["Tp01"] = 56
        hw.nativeProcs = nil
        let failedProcs = engine.sample(includeProcesses: true)
        precondition(failedProcs.snapshot.cpuTrendPerMinute != nil,
                     "Transient process-read failure must preserve CPU temperature trend history")

        // Explicit reset() clears both accumulator and recentCPUHistory.
        engine.reset()
        hw.advance(awake: 5)
        hw.smcValues["Tp01"] = 60
        hw.nativeProcs = [
            NativeProcessSample(pid: 10, ppid: 1, birthNS: 200, cpuNS: 1_000_000_000, isOwnUser: true)
        ]
        let afterReset = engine.sample(includeProcesses: true)
        precondition(afterReset.snapshot.evidenceSeconds == 0 && afterReset.snapshot.cpuTrendPerMinute == nil)
    }
}
