import Foundation
import HeatWatchCore

private final class WorkloadFakeHardware: HardwareAdapter {
    var isSMCOpen: Bool = true
    var processes: [NativeProcessSample] = []
    var paths: [Int32: String] = [:]
    var awake: Double = 100
    var monotonic: Double = 100
    var now = Date(timeIntervalSince1970: 1_700_000_000)

    func openSMC() -> Bool { isSMCOpen = true; return true }
    func closeSMC() { isSMCOpen = false }
    func readSMC(_ key: String) -> Double { key == "Tp01" ? 84.0 : .nan }
    func readPowerInfo() -> (charging: Int32, powerWatts: Double) { (0, 29.0) }
    func readGPUUsage() -> Double { 68.0 }
    func readMemoryPressureLevel() -> Int32 { 2 }
    func readCPUTopology() -> CPUTopology { CPUTopology(logical: 10, performance: 4, efficiency: 6) }
    func readCPUBrand() -> String { "Apple M4" }
    func readThermalPressure() -> ThermalPressure { .normal }
    func readNativeProcesses() -> [NativeProcessSample]? { processes }
    func readProcessPath(pid: Int32) -> String { paths[pid] ?? "" }
    func readPSFallbackOutput() -> String? { "" }
    func awakeSeconds() -> Double { awake }
    func monotonicSeconds() -> Double { monotonic }
    func currentDate() -> Date { now }
}

enum WorkloadInspectorChecks {
    static func run() throws {
        let hw = WorkloadFakeHardware()
        hw.paths = [
            800: "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
            801: "/Applications/Brave Browser.app/Contents/Frameworks/Brave Browser Framework.framework/Helpers/Brave Browser Helper (Aperitif).app/Contents/MacOS/Brave Browser Helper (Aperitif)",
            802: "/Applications/Brave Browser.app/Contents/Frameworks/Brave Browser Framework.framework/Helpers/Brave Browser Helper (Aperitif Renderer).app/Contents/MacOS/Brave Browser Helper (Aperitif Renderer)",
            803: "/Applications/Brave Browser.app/Contents/Frameworks/Brave Browser Framework.framework/Helpers/Brave Browser Helper (Aperitif Renderer).app/Contents/MacOS/Brave Browser Helper (Aperitif Renderer)"
        ]

        hw.processes = [
            NativeProcessSample(pid: 800, ppid: 1, birthNS: 10, bsdBirth: 10, cpuNS: 1_000_000_000, memoryBytes: 400_000_000, isOwnUser: true),
            NativeProcessSample(pid: 801, ppid: 800, birthNS: 11, bsdBirth: 11, cpuNS: 1_000_000_000, systemCPUNS: 200_000_000, gpuNS: 10_000_000_000, wakeups: 1000, pageins: 10, memoryBytes: 500_000_000, diskBytes: 1_000_000, diskWriteBytes: 1_000_000, isOwnUser: true, hasGPUClient: true),
            NativeProcessSample(pid: 802, ppid: 800, birthNS: 12, bsdBirth: 12, cpuNS: 1_000_000_000, systemCPUNS: 100_000_000, wakeups: 500, pageins: 20, memoryBytes: 1_600_000_000, diskBytes: 2_000_000, diskWriteBytes: 2_000_000, isOwnUser: true),
            NativeProcessSample(pid: 803, ppid: 800, birthNS: 13, bsdBirth: 13, cpuNS: 1_000_000_000, memoryBytes: 800_000_000, isOwnUser: true)
        ]

        let engine = SamplingEngine(hardware: hw)
        _ = engine.sample(includeProcesses: true)

        // Advance 5 seconds:
        // - PID 801 (GPU helper): 2s Metal GPU (40% GPU), 2s CPU (40%), 2500 wakeups (500/s), 25MB writes (5MB/s)
        // - PID 802 (Renderer): 3.5s CPU (70%), 150 page-ins (30/s), 1500 wakeups (300/s)
        // - PID 803 (Idle renderer): 0 CPU, 800 MB RAM (still counted in Tab Renderers subsystem!)
        hw.awake += 5
        hw.monotonic += 5
        hw.now = hw.now.addingTimeInterval(5)
        hw.processes = [
            NativeProcessSample(pid: 800, ppid: 1, birthNS: 10, bsdBirth: 10, cpuNS: 1_250_000_000, memoryBytes: 400_000_000, isOwnUser: true),
            NativeProcessSample(pid: 801, ppid: 800, birthNS: 11, bsdBirth: 11, cpuNS: 3_000_000_000, systemCPUNS: 1_200_000_000, gpuNS: 12_000_000_000, wakeups: 3500, pageins: 10, memoryBytes: 500_000_000, diskBytes: 26_000_000, diskWriteBytes: 26_000_000, isOwnUser: true, hasGPUClient: true),
            NativeProcessSample(pid: 802, ppid: 800, birthNS: 12, bsdBirth: 12, cpuNS: 4_500_000_000, systemCPUNS: 600_000_000, wakeups: 2000, pageins: 170, memoryBytes: 1_600_000_000, diskBytes: 2_000_000, diskWriteBytes: 2_000_000, isOwnUser: true),
            NativeProcessSample(pid: 803, ppid: 800, birthNS: 13, bsdBirth: 13, cpuNS: 1_000_000_000, memoryBytes: 800_000_000, isOwnUser: true)
        ]

        let obs = engine.sample(includeProcesses: true)
        guard let brave = obs.snapshot.contributors.first(where: { $0.name == "Brave Browser" }) else {
            preconditionFailure("Brave Browser must appear in contributors")
        }
        precondition(abs(brave.gpuPercent - 40.0) < 0.5, "Expected 40% Metal GPU for Brave, got \(brave.gpuPercent)")
        precondition(brave.wakeupsPerSec >= 750, "Expected >=750 wakeups/s, got \(brave.wakeupsPerSec)")
        precondition(brave.pageinsPerSec >= 25, "Expected >=25 pageins/s, got \(brave.pageinsPerSec)")
        precondition(brave.diskWriteMBPerSec >= 4.0, "Expected >=4 MB/s disk writes, got \(brave.diskWriteMBPerSec)")

        let workload = obs.snapshot.workloads[brave.id]
        precondition(workload != nil, "Workload breakdown must be populated for Brave Browser")
        let gpuSub = workload?.subsystems.first { $0.role == .gpuCompositor }
        let rendererSub = workload?.subsystems.first { $0.role == .renderer }
        precondition(gpuSub?.processCount == 1 && abs((gpuSub?.gpuPercent ?? 0) - 40.0) < 0.5)
        precondition(rendererSub?.processCount == 2 && (rendererSub?.memoryMB ?? 0) >= 2200)

        let report = WorkloadInspector.analyze(contributor: brave, workload: workload, snapshot: obs.snapshot)
        precondition(report.drivers.contains { $0.id == "gpu_metal" })
        precondition(report.drivers.contains { $0.id == "renderers" })
        precondition(report.hotPID == 801 || report.hotPID == 802)
        precondition(report.browserTip?.contains("⇧Esc") == true && report.secondaryTip?.contains("brave://settings/system") == true)

        // CompactReport must carry gpuPct & wakeups without leaking paths or PIDs when redacted.
        let compactJSON = String(decoding: try CompactReport(observation: obs, redacted: true).jsonData(), as: UTF8.self)
        precondition(compactJSON.contains("\"gpuPct\":40") && !compactJSON.contains("/Applications/"))

        // SubsystemRole.classify covers all roles and guards non-finite GPU%.
        precondition(SubsystemRole.classify(processName: "Brave Helper (GPU)", ownerName: "Brave", hasGPUClient: false, gpuPercent: 0) == .gpuCompositor)
        precondition(SubsystemRole.classify(processName: "Brave Helper (Renderer)", ownerName: "Brave", hasGPUClient: false, gpuPercent: 0) == .renderer)
        precondition(SubsystemRole.classify(processName: "Brave Helper (Plugin)", ownerName: "Brave", hasGPUClient: false, gpuPercent: 0) == .plugin)
        precondition(SubsystemRole.classify(processName: "Brave Helper", ownerName: "Brave", hasGPUClient: false, gpuPercent: .infinity) == .helper)
        precondition(SubsystemRole.classify(processName: "Brave", ownerName: "Brave", hasGPUClient: false, gpuPercent: .infinity) == .main)
        precondition(SubsystemRole.classify(processName: "node", ownerName: "Brave", hasGPUClient: false, gpuPercent: 0) == .worker)

        // Non-browser apps whose names contain "arc", "edge", or "zen" as substrings must not receive browser tips.
        for nonBrowser in ["Archive Utility", "Ledger Live", "Zendesk"] {
            let item = Contributor(id: nonBrowser, name: nonBrowser, cpu: 50, averageCPU: 50, processCount: 2, memoryMB: 300)
            let nonBrowserReport = WorkloadInspector.analyze(contributor: item, workload: nil, snapshot: obs.snapshot)
            precondition(nonBrowserReport.browserTip == nil, "\(nonBrowser) must not match browser tips")
        }

        // .unavailable memory pressure must not trigger a memory_paging driver, and .hot drivers rank ahead of .warm.
        var unavailSnap = obs.snapshot
        unavailSnap.memoryPressure = .unavailable
        let largeWarm = Contributor(
            id: "App", name: "App", cpu: 30, averageCPU: 30, processCount: 2,
            memoryMB: 4096, gpuPercent: 12, systemCPUPercent: 15, wakeupsPerSec: 400,
            pageinsPerSec: 0, diskWriteMBPerSec: 20.0
        )
        let prioritized = WorkloadInspector.analyze(contributor: largeWarm, workload: nil, snapshot: unavailSnap)
        precondition(!prioritized.drivers.contains { $0.id == "memory_paging" },
                     ".unavailable memory pressure must not emit a memory_paging driver")
        precondition(prioritized.drivers.first?.id == "disk_writes" && prioritized.drivers.first?.severity == .hot,
                     ".hot disk_writes driver must rank ahead of .warm drivers: \(prioritized.drivers.map(\.id))")

        print("Passed per-PID GPU attribution, subsystem classification, and WorkloadInspector checks.")
    }
}
