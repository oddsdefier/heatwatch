import Foundation
import HeatWatchCore

private final class FakeCLIAdapter: CLIAdapter {
    var sensorQueue: [SampleObservation]
    var fullQueue: [SampleObservation]
    var monotonic: Double = 100
    var sleeps: [Double] = []
    var stdoutLines: [String] = []
    var stderrLines: [String] = []
    private var sensorIdx = 0
    private var fullIdx = 0

    init(sensors: [SampleObservation], full: [SampleObservation]? = nil) {
        self.sensorQueue = sensors
        self.fullQueue = full ?? sensors
    }

    func sampleSensorsOnly() -> SampleObservation {
        let item = sensorQueue[min(sensorIdx, sensorQueue.count - 1)]
        sensorIdx += 1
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
}

enum CLIChecks {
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

        // 3. Strict first-arg dispatch: `status --diagnose` stays in status (never preempted by --diagnose).
        let statusAdapter = FakeCLIAdapter(sensors: [obs(cpu: 50)])
        let statusRC = HeatWatchCLI.runIfRequested(arguments: ["HeatWatch", "status", "--diagnose", "--redacted"], adapter: statusAdapter)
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

        // 5. Uniform strict numeric validation rejects invalid AND out-of-range flags with exit code 2.
        for badArgs in [
            ["HeatWatch", "gate", "--max-temp", "abc"],
            ["HeatWatch", "gate", "--max-temp", "150"],
            ["HeatWatch", "gate", "--timeout", "1"],
            ["HeatWatch", "gate", "--interval", "1"],
            ["HeatWatch", "status", "--top", "99"],
            ["HeatWatch", "status", "--top", "nope"],
            ["HeatWatch", "--diagnose", "--samples", "0"],
            ["HeatWatch", "--diagnose", "--samples", "999"]
        ] {
            let adapter = FakeCLIAdapter(sensors: [obs(cpu: 50)])
            let rc = HeatWatchCLI.runIfRequested(arguments: badArgs, adapter: adapter)
            precondition(rc == 2 && !adapter.stderrLines.isEmpty, "Expected exit 2 for \(badArgs), got \(String(describing: rc))")
        }

        // 6. --diagnose emits N snapshots spaced 5s apart.
        let diagAdapter = FakeCLIAdapter(sensors: [obs(cpu: 52), obs(cpu: 53)])
        let diagRC = HeatWatchCLI.runIfRequested(arguments: ["HeatWatch", "--diagnose", "--samples", "2"], adapter: diagAdapter)
        precondition(diagRC == 0 && diagAdapter.stdoutLines.count == 2 && diagAdapter.sleeps == [5.0])

        print("Passed HeatWatchCLI dispatch, budget/status/gate/diagnose, wait-loop, and strict flag checks.")
    }
}
