import Foundation

/// Runtime adapter seam behind HeatWatchCLI. Two adapters: LiveCLIAdapter and in-memory test fakes.
public protocol CLIAdapter: AnyObject {
    func sampleSensorsOnly() -> SampleObservation
    func sampleFull() -> SampleObservation
    func monotonicSeconds() -> Double
    func sleep(seconds: Double)
    func writeStdout(_ line: String)
    func writeStderr(_ line: String)
}

public final class LiveCLIAdapter: CLIAdapter {
    private lazy var engine = SamplingEngine()

    public init() {}

    public func sampleSensorsOnly() -> SampleObservation {
        engine.sample(includeProcesses: false)
    }

    public func sampleFull() -> SampleObservation {
        engine.sample(includeProcesses: true, includeSystemFallback: true)
    }

    public func monotonicSeconds() -> Double {
        MonotonicClock.nowSeconds()
    }

    public func sleep(seconds: Double) {
        Thread.sleep(forTimeInterval: seconds)
    }

    public func writeStdout(_ line: String) {
        print(line)
        fflush(stdout)
    }

    public func writeStderr(_ line: String) {
        fputs(line + "\n", stderr)
        fflush(stderr)
    }
}

/// Standalone CLI for diagnostics, thermal budgets, gating, and compact status JSON.
public enum HeatWatchCLI {
    /// Returns an exit code if CLI arguments were handled, or nil to launch the GUI app.
    public static func runIfRequested(
        arguments: [String],
        adapter: (any CLIAdapter)? = nil
    ) -> Int32? {
        let args = Array(arguments.dropFirst())
        guard let first = args.first else { return nil }
        let rest = Array(args.dropFirst())
        let runtime = adapter ?? LiveCLIAdapter()

        switch first {
        case "--diagnose":
            return runDiagnose(args: rest, adapter: runtime)
        case "status":
            return runStatus(args: rest, adapter: runtime)
        case "budget":
            return runBudget(adapter: runtime)
        case "gate":
            return runGate(args: rest, adapter: runtime)
        case "--help", "-h", "help":
            printHelp(adapter: runtime)
            return 0
        default:
            return nil
        }
    }

    private static func runDiagnose(args: [String], adapter: any CLIAdapter) -> Int32 {
        let count: Int
        switch parseIntOption("--samples", in: args, default: 4, min: 1, max: 120) {
        case .success(let value): count = value
        case .failure(let msg):
            adapter.writeStderr("HeatWatch: \(msg)")
            return 2
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        for index in 0..<count {
            if index > 0 { adapter.sleep(seconds: 5) }
            do {
                let data = try encoder.encode(adapter.sampleFull().snapshot)
                adapter.writeStdout(String(decoding: data, as: UTF8.self))
            } catch {
                adapter.writeStderr("Cannot encode diagnostic readings: \(error)")
                return 1
            }
        }
        return 0
    }

    private static func runStatus(args: [String], adapter: any CLIAdapter) -> Int32 {
        let isFull = args.contains("--full")
        let isRedacted = args.contains("--redacted")
        let pretty = args.contains("--pretty")
        let topLimit: Int
        switch parseIntOption("--top", in: args, default: 5, min: 1, max: 10) {
        case .success(let value): topLimit = value
        case .failure(let msg):
            adapter.writeStderr("HeatWatch: \(msg)")
            return 2
        }

        // Take two samples 1s apart so interval CPU usage is populated.
        _ = adapter.sampleFull()
        adapter.sleep(seconds: 1.0)
        let observation = adapter.sampleFull()
        let snapshot = observation.snapshot
        let history = [HistoryPoint(date: snapshot.date, cpu: snapshot.cpuTemperature, gpu: snapshot.gpuTemperature)]

        do {
            let data: Data
            if isFull {
                data = try SharedReadings(snapshot: snapshot, history: history).jsonData(pretty: pretty)
            } else {
                data = try CompactReport(observation: observation, redacted: isRedacted, topLimit: topLimit)
                    .jsonData(pretty: pretty)
            }
            adapter.writeStdout(String(decoding: data, as: UTF8.self))
            return ThermalAssessment.budget(for: snapshot).exitCode
        } catch {
            adapter.writeStderr("Cannot encode status readings: \(error)")
            return 1
        }
    }

    private static func runBudget(adapter: any CLIAdapter) -> Int32 {
        let snapshot = adapter.sampleSensorsOnly().snapshot
        let budget = ThermalAssessment.budget(for: snapshot)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            let data = try encoder.encode(budget)
            adapter.writeStdout(String(decoding: data, as: UTF8.self))
            return budget.exitCode
        } catch {
            adapter.writeStderr("Cannot encode thermal budget: \(error)")
            return 1
        }
    }

    private static func runGate(args: [String], adapter: any CLIAdapter) -> Int32 {
        let maxTemp: Double?
        switch parseOptionalDoubleOption("--max-temp", in: args, min: 20, max: 120) {
        case .success(let value): maxTemp = value
        case .failure(let msg):
            adapter.writeStderr("HeatWatch: \(msg)")
            return 2
        }
        let timeout: Int
        switch parseIntOption("--timeout", in: args, default: 120, min: 5, max: 600) {
        case .success(let value): timeout = value
        case .failure(let msg):
            adapter.writeStderr("HeatWatch: \(msg)")
            return 2
        }
        let interval: Int
        switch parseIntOption("--interval", in: args, default: 5, min: 2, max: 30) {
        case .success(let value): interval = value
        case .failure(let msg):
            adapter.writeStderr("HeatWatch: \(msg)")
            return 2
        }
        let wait = args.contains("--wait")
        let strict = args.contains("--strict")
        let deadline = adapter.monotonicSeconds() + Double(timeout)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        while true {
            let snapshot = adapter.sampleSensorsOnly().snapshot
            let result = ThermalAssessment.gate(for: snapshot, maxTempC: maxTemp, allowReduced: !strict)
            if result.allowed || !wait || adapter.monotonicSeconds() >= deadline {
                if let data = try? encoder.encode(result) {
                    adapter.writeStdout(String(decoding: data, as: UTF8.self))
                }
                return result.allowed ? 0 : (result.budget.exitCode == 0 ? 10 : result.budget.exitCode)
            }
            adapter.writeStderr("HeatWatch gate waiting: \(result.reason)")
            let remaining = max(0.1, deadline - adapter.monotonicSeconds())
            adapter.sleep(seconds: min(Double(interval), remaining))
        }
    }

    private enum OptionResult<T> {
        case success(T)
        case failure(String)
    }

    private static func parseIntOption(
        _ name: String, in args: [String], default defaultValue: Int, min lower: Int, max upper: Int
    ) -> OptionResult<Int> {
        guard let index = args.firstIndex(of: name) else { return .success(defaultValue) }
        guard index + 1 < args.count,
              let parsed = Int(args[index + 1]),
              parsed >= lower, parsed <= upper else {
            return .failure("Invalid integer for \(name). Expected \(lower)–\(upper).")
        }
        return .success(parsed)
    }

    private static func parseOptionalDoubleOption(
        _ name: String, in args: [String], min lower: Double, max upper: Double
    ) -> OptionResult<Double?> {
        guard let index = args.firstIndex(of: name) else { return .success(nil) }
        guard index + 1 < args.count,
              let parsed = Double(args[index + 1]),
              parsed.isFinite, parsed >= lower, parsed <= upper else {
            return .failure("Invalid number for \(name). Expected \(Int(lower))–\(Int(upper)) °C.")
        }
        return .success(parsed)
    }

    private static func printHelp(adapter: any CLIAdapter) {
        adapter.writeStdout("""
        HeatWatch: native macOS thermal monitor and budget CLI

        Usage:
          HeatWatch                                Launch menu-bar app
          HeatWatch budget                         Print ~55-token thermal budget JSON (<30 ms)
          HeatWatch status [--compact|--full|--redacted] [--pretty] [--top N]
                                                   Print compact thermal & contributor JSON
          HeatWatch gate [--max-temp C] [--strict] [--wait] [--timeout SEC] [--interval SEC]
                                                   Check or wait until Mac is within thermal budget
          HeatWatch --diagnose [--samples N]       Emit raw hardware diagnostic snapshots (1-120)

        Exit codes (budget / status / gate):
          0   Full thermal budget (allowed)
          10  Reduced budget (limit parallelism / gate limit exceeded)
          20  Cooldown recommended (pause heavy tasks)
          30  Stop (critical macOS heat pressure)
          40  Sensors unavailable
          2   Invalid CLI arguments
        """)
    }
}
