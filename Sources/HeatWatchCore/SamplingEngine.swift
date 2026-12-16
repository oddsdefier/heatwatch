import Foundation
import Darwin
import Hardware

public struct NativeProcessSample: Equatable, Sendable {
    public let pid: Int32
    public let ppid: Int32
    public let birthNS: UInt64
    public let bsdBirth: UInt64
    public let cpuNS: UInt64
    public let memoryBytes: UInt64
    public let diskBytes: UInt64
    public let isOwnUser: Bool
    public let isStopped: Bool

    public init(
        pid: Int32,
        ppid: Int32 = -1,
        birthNS: UInt64,
        bsdBirth: UInt64 = 0,
        cpuNS: UInt64,
        memoryBytes: UInt64 = 0,
        diskBytes: UInt64 = 0,
        isOwnUser: Bool = false,
        isStopped: Bool = false
    ) {
        self.pid = pid
        self.ppid = ppid
        self.birthNS = birthNS
        self.bsdBirth = bsdBirth
        self.cpuNS = cpuNS
        self.memoryBytes = memoryBytes
        self.diskBytes = diskBytes
        self.isOwnUser = isOwnUser
        self.isStopped = isStopped
    }
}

public struct CPUTopology: Equatable, Sendable {
    public let logical: Int
    public let performance: Int
    public let efficiency: Int

    public init(logical: Int, performance: Int = 0, efficiency: Int = 0) {
        self.logical = logical
        self.performance = performance
        self.efficiency = efficiency
    }
}

public struct SensorCatalogEntry: Equatable, Sendable {
    public let key: String
    public let name: String
    public let group: String

    public init(key: String, name: String, group: String) {
        self.key = key
        self.name = name
        self.group = group
    }
}

/// Raw OS hardware adapter seam behind SamplingEngine. Two adapters: LiveHardwareAdapter and in-memory test fakes.
public protocol HardwareAdapter: AnyObject {
    var isSMCOpen: Bool { get }
    func openSMC() -> Bool
    func closeSMC()
    func readSMC(_ key: String) -> Double
    func readPowerInfo() -> (charging: Int32, powerWatts: Double)
    func readGPUUsage() -> Double
    func readMemoryPressureLevel() -> Int32
    func readCPUTopology() -> CPUTopology
    func readCPUBrand() -> String
    func readThermalPressure() -> ThermalPressure
    func readNativeProcesses() -> [NativeProcessSample]?
    func readProcessPath(pid: Int32) -> String
    func readPSFallbackOutput() -> String?
    func awakeSeconds() -> Double
    func monotonicSeconds() -> Double
    func currentDate() -> Date
}

/// Production hardware adapter bridging Hardware.c, sysctl, ProcessInfo, and bounded /bin/ps.
public final class LiveHardwareAdapter: HardwareAdapter {
    private var connection: OpaquePointer?
    private var pathBuffer = [CChar](repeating: 0, count: 4096)

    public init() {}
    deinit { hw_close(connection) }

    public var isSMCOpen: Bool { connection != nil }

    @discardableResult
    public func openSMC() -> Bool {
        if connection == nil {
            connection = hw_open()
        }
        return connection != nil
    }

    public func closeSMC() {
        hw_close(connection)
        connection = nil
    }

    public func readSMC(_ key: String) -> Double {
        key.withCString { hw_sensor(connection, $0) }
    }

    public func readPowerInfo() -> (charging: Int32, powerWatts: Double) {
        var charging: Int32 = -1
        var watts: Double = .nan
        hw_power_info(connection, &charging, &watts)
        return (charging, watts)
    }

    public func readGPUUsage() -> Double {
        hw_gpu_usage()
    }

    public func readMemoryPressureLevel() -> Int32 {
        hw_memory_pressure()
    }

    public func readCPUTopology() -> CPUTopology {
        let topo = hw_cpu_topology()
        return CPUTopology(
            logical: Int(topo.logical),
            performance: Int(topo.performance),
            efficiency: Int(topo.efficiency)
        )
    }

    public func readCPUBrand() -> String {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else {
            return "Unknown chip"
        }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 else {
            return "Unknown chip"
        }
        let utf8 = bytes.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:))
        return String(decoding: utf8, as: UTF8.self)
    }

    public func readThermalPressure() -> ThermalPressure {
        ThermalPressure(osThermalState: ProcessInfo.processInfo.thermalState)
    }

    public func readNativeProcesses() -> [NativeProcessSample]? {
        var pointer: UnsafeMutablePointer<HWProcess>?
        let count = hw_processes(&pointer)
        guard count >= 0, let pointer else { return nil }
        defer { hw_free_processes(pointer) }
        return (0..<Int(count)).map { index in
            let entry = pointer[index]
            return NativeProcessSample(
                pid: entry.pid,
                ppid: entry.ppid,
                birthNS: entry.birth,
                bsdBirth: entry.bsd_birth,
                cpuNS: entry.cpu_ns,
                memoryBytes: entry.memory_bytes,
                diskBytes: entry.disk_bytes,
                isOwnUser: entry.is_own_user != 0,
                isStopped: entry.is_stopped != 0
            )
        }
    }

    public func readProcessPath(pid: Int32) -> String {
        pathBuffer[0] = 0
        let length = hw_process_path(pid, &pathBuffer, UInt32(pathBuffer.count))
        guard length > 0 else { return "" }
        return String(decoding: pathBuffer.prefix(Int(length)).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    // Requests only numeric counters and start dates, never command lines.
    public func readPSFallbackOutput() -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-axo", "pid=,time=,lstart="]
        task.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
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
        let descriptor = pipe.fileHandleForReading.fileDescriptor
        defer { try? pipe.fileHandleForReading.close() }
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) >= 0 else {
            Self.stopProcess(task)
            return nil
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        let deadline = monotonicSeconds() + 2
        var reachedEnd = false
        while monotonicSeconds() < deadline {
            let count = read(descriptor, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer.prefix(count))
                if data.count > 1_048_576 { break }
            } else if count == 0 {
                reachedEnd = true
                if !task.isRunning { break }
                Thread.sleep(forTimeInterval: 0.005)
            } else if errno == EAGAIN || errno == EINTR {
                var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                _ = poll(&event, 1, 20)
            } else { break }
        }
        guard reachedEnd, !task.isRunning else {
            Self.stopProcess(task)
            return nil
        }
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func stopProcess(_ task: Process) {
        if task.isRunning { kill(task.processIdentifier, SIGKILL) }
        task.waitUntilExit()
    }

    public func awakeSeconds() -> Double { MonotonicClock.awakeSeconds() }
    public func monotonicSeconds() -> Double { MonotonicClock.nowSeconds() }
    public func currentDate() -> Date { Date() }
}

/// Serializes SamplingEngine access across async callers and resets cleanly across sleep/wake generations.
public actor SamplingWorker {
    private let engine: SamplingEngine
    private var generation = 0

    public init(engine: SamplingEngine = SamplingEngine()) {
        self.engine = engine
    }

    public func sample(generation: Int, includeProcesses: Bool = true) -> SampleObservation {
        if generation != self.generation {
            engine.reset()
            self.generation = generation
        }
        return engine.sample(includeProcesses: includeProcesses)
    }
}

/// Pure curated sensor catalogs, parsing, and contributor explanation helpers.
public enum SamplingCatalog {
    public static func isSupportedChip(_ chip: String) -> Bool {
        chip.contains("Apple M1")
            || chip.contains("Apple M2")
            || chip.contains("Apple M3")
            || chip.contains("Apple M4")
            || chip.contains("Intel")
    }

    public static func sensorCatalog(for chip: String) -> [SensorCatalogEntry] {
        if chip.contains("Apple M4") {
            let efficiency = ["Te05", "Te0S", "Te09", "Te0H"]
            let performance = [
                "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e",
                "Tp0H", "Tp0L", "Tp0P", "Tp0T"
            ]
            let graphics = [
                "Tg0G", "Tg0H", "Tg1U", "Tg1k", "Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k"
            ]
            return buildCatalog(efficiency: efficiency, performance: performance, graphics: graphics)
        }
        if chip.contains("Apple M3") {
            let efficiency = ["Te05", "Te0L", "Te0P", "Te0S"]
            let performance = [
                "Tf04", "Tf09", "Tf0A", "Tf0B", "Tf0D", "Tf0E",
                "Tf44", "Tf49", "Tf4A", "Tf4B", "Tf4D", "Tf4E"
            ]
            let graphics = ["Tf14", "Tf18", "Tf19", "Tf1A", "Tf24", "Tf28", "Tf29", "Tf2A"]
            return buildCatalog(efficiency: efficiency, performance: performance, graphics: graphics)
        }
        if chip.contains("Apple M2") {
            let efficiency = ["Tp1h", "Tp1t", "Tp1p", "Tp1l"]
            let performance = ["Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j"]
            let graphics = ["Tg0f", "Tg0j"]
            return buildCatalog(efficiency: efficiency, performance: performance, graphics: graphics)
        }
        if chip.contains("Apple M1") {
            let efficiency = ["Tp09", "Tp0T"]
            let performance = ["Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b"]
            let graphics = ["Tg05", "Tg0D", "Tg0L", "Tg0T"]
            return buildCatalog(efficiency: efficiency, performance: performance, graphics: graphics)
        }
        if chip.contains("Intel") {
            let cpu = [
                ("TC0P", "CPU proximity"), ("TC0D", "CPU die"), ("TC0E", "CPU die E"),
                ("TC0F", "CPU die F"), ("TC0C", "CPU core 1"), ("TC1C", "CPU core 2"),
                ("TC2C", "CPU core 3"), ("TC3C", "CPU core 4")
            ].map { SensorCatalogEntry(key: $0.0, name: $0.1, group: "CPU") }
            let gpu = [
                ("TG0P", "GPU proximity"), ("TG0D", "GPU die")
            ].map { SensorCatalogEntry(key: $0.0, name: $0.1, group: "GPU") }
            return cpu + gpu + [SensorCatalogEntry(key: "TB0T", name: "Battery", group: "Battery")]
        }
        return [
            SensorCatalogEntry(key: "TCMb", name: "CPU die", group: "CPU"),
            SensorCatalogEntry(key: "TB0T", name: "Battery", group: "Battery")
        ]
    }

    private static func buildCatalog(efficiency: [String], performance: [String],
                                     graphics: [String]) -> [SensorCatalogEntry] {
        efficiency.enumerated().map {
            SensorCatalogEntry(key: $0.element, name: "Efficiency sensor \($0.offset + 1)", group: "CPU")
        }
        + performance.enumerated().map {
            SensorCatalogEntry(key: $0.element, name: "Performance sensor \($0.offset + 1)", group: "CPU")
        }
        + graphics.enumerated().map {
            SensorCatalogEntry(key: $0.element, name: "Graphics sensor \($0.offset + 1)", group: "GPU")
        }
        + [SensorCatalogEntry(key: "TB0T", name: "Battery", group: "Battery")]
    }

    public static func sanitizeName(_ raw: String, maxLength: Int = 64) -> String {
        let cleaned = raw.unicodeScalars.map { scalar -> Character in
            let v = scalar.value
            if v < 0x20 || v == 0x7F { return " " }
            return Character(scalar)
        }
        let collapsed = String(cleaned)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "Unknown" }
        if collapsed.count <= maxLength { return collapsed }
        return String(collapsed.prefix(maxLength - 1)) + "…"
    }

    public static func cpuTime(_ value: String) -> UInt64? {
        guard !value.isEmpty, !value.contains("+"), !value.contains(where: \.isWhitespace) else { return nil }
        let dayParts = value.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        var seconds: Double = 0
        if dayParts.count == 2 {
            guard !dayParts[0].isEmpty, !dayParts[0].contains("-"),
                  let days = Double(dayParts[0]), days >= 0 else { return nil }
            seconds = days * 86400
        }
        guard let clock = dayParts.last, !clock.contains("-") else { return nil }
        let parts = clock.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.count <= 3 else { return nil }
        var factor: Double = 1
        for (offset, part) in parts.reversed().enumerated() {
            guard !part.isEmpty, let number = Double(part), number >= 0 else { return nil }
            if offset == 0 && number >= 60 { return nil }
            if offset == 1 && parts.count == 3 && number >= 60 { return nil }
            seconds += number * factor
            factor *= 60
        }
        let nanoseconds = (seconds * 1_000_000_000).rounded()
        guard nanoseconds.isFinite, nanoseconds >= 0, nanoseconds < Double(UInt64.max) else { return nil }
        return UInt64(nanoseconds)
    }

    public static func applicationPath(for executable: String) -> String? {
        guard executable.hasPrefix("/") else { return nil }
        let parts = executable.split(separator: "/")
        guard let index = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return "/" + parts[...index].joined(separator: "/")
    }

    public static func isSystemDaemon(executable: String, pid: Int32) -> Bool {
        if pid == 0 { return true }
        guard applicationPath(for: executable) == nil else { return false }
        return executable.hasPrefix("/System/")
            || executable.hasPrefix("/usr/libexec/")
            || executable.hasPrefix("/usr/sbin/")
            || executable.hasPrefix("/sbin/")
    }

    public static func mean(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    public static func explain(
        _ apps: [Contributor],
        evidenceSeconds: Double,
        gpuUsage: Double?,
        charging: Bool,
        processesAvailable: Bool,
        completeCoverage: Bool
    ) -> String {
        guard processesAvailable else { return "Cannot identify likely sources without process readings." }
        guard evidenceSeconds >= 14.5 else { return "Collecting sustained CPU activity. Wait about 15 seconds." }
        var parts: [String] = []
        let active = apps.filter { $0.averageCPU >= 20 && $0.name != "kernel_task" }.prefix(2)
        if !active.isEmpty {
            parts.append("Likely CPU contributors: " + active.map {
                "\($0.name) (\(Int($0.averageCPU.rounded()))% average)"
            }.joined(separator: ", ") + ".")
        }
        if let gpuUsage, gpuUsage >= 30 {
            parts.append("Graphics activity is high. This reading cannot identify its app.")
        }
        if charging { parts.append("Battery charging may also add heat.") }
        if parts.isEmpty {
            parts.append(completeCoverage
                         ? "No sustained high CPU use in sampled processes. Brief tasks, graphics, airflow, or residual heat may contribute."
                         : "No sustained high CPU use in readable processes. Unread processes may add heat.")
        }
        if apps.contains(where: { $0.name == "kernel_task" && $0.averageCPU >= 20 }) {
            parts.append("kernel_task may reflect heat management, not the cause.")
        }
        return parts.joined(separator: " ")
    }
}

/// Deep sampling module owning SMC reconnects, static fan caching, identity eviction, ps parsing,
/// 30-second rolling accumulation, tree attribution, orphan detection, and unified Snapshot assembly.
public final class SamplingEngine {
    private struct ProcessIdentity {
        let name: String
        let app: String
        let applicationPath: String?
        let executablePath: String?
        let isSystem: Bool
    }

    private struct ProcessCounter {
        let identity: String
        let pid: Int32
        let name: String
        let app: String
        let cpuNS: UInt64
        let bornUptime: Double?
        let applicationPath: String?
        let isSystem: Bool
        let ppid: Int32
        let bsdBirth: UInt64
        let memoryBytes: UInt64
        let diskBytes: UInt64
        let executablePath: String?
        let isOwnUser: Bool
        let isStopped: Bool
    }

    private struct ProcessInterval {
        let seconds: Double
        let cpuSeconds: [String: Double]
        let treeCPUSeconds: [String: Double]
    }

    private struct ActiveProcessRow {
        var reading: ProcessReading
        var control: ProcessControl
    }

    public static let activeCPUThreshold = 0.05
    public static let burnCPUThreshold = 25.0
    public static let orphanBurnThresholdSeconds = 60.0

    private let hardware: any HardwareAdapter
    private let chip: String
    private let catalog: [SensorCatalogEntry]
    private let topology: CPUTopology

    // Static fan bounds read once per connection/reset (up to 2 attempts on transient NaN).
    private var staticFanLoaded = false
    private var fanProbeAttempts = 0
    private var cachedFanCount: Double = .nan
    private var cachedFanMin: Double = .nan
    private var cachedFanMax: Double = .nan

    // Per-sample evicted process identity cache.
    private var identities: [String: ProcessIdentity] = [:]
    private var seenIdentities: [String: ProcessIdentity] = [:]

    // Rolling 30-second accumulator state.
    private var previous: [String: ProcessCounter] = [:]
    private var previousAwake: Double?
    private var previousContinuous: Double?
    private var intervals: [ProcessInterval] = []
    private var lastProcessRows: [ActiveProcessRow] = []
    private var lastSampleSeconds: Double = 0
    private var knownSystemApps: Set<String> = ["kernel_task"]
    private var processBurnSeconds: [String: Double] = [:]
    private var appBurnSeconds: [String: Double] = [:]
    private var treeBurnSeconds: [String: Double] = [:]
    private var recentCPUHistory: [HistoryPoint] = []

    public init(hardware: any HardwareAdapter = LiveHardwareAdapter()) {
        self.hardware = hardware
        self.chip = hardware.readCPUBrand()
        self.catalog = SamplingCatalog.sensorCatalog(for: chip)
        self.topology = hardware.readCPUTopology()
        _ = hardware.openSMC()
    }

    deinit {
        hardware.closeSMC()
    }

    public func reset() {
        resetAccumulator()
        identities.removeAll()
        seenIdentities.removeAll()
        staticFanLoaded = false
        fanProbeAttempts = 0
        cachedFanCount = .nan
        cachedFanMin = .nan
        cachedFanMax = .nan
        hardware.closeSMC()
        _ = hardware.openSMC()
    }

    /// Unified sampling path for both full hardware+process observations and fast sensor-only reads.
    public func sample(includeProcesses: Bool = true, includeSystemFallback: Bool = true) -> SampleObservation {
        let sensorDate = hardware.currentDate()
        let sensors = readValidSensorsWithReconnect()
        loadStaticFanBoundsIfNeeded()
        let fanReadings = readFanSpeeds()
        let gpuRaw = hardware.readGPUUsage()
        let powerInfo = hardware.readPowerInfo()
        let memPressure = MemoryPressure(kernelLevel: hardware.readMemoryPressureLevel())
        let thermalState = hardware.readThermalPressure()

        let cpuValues = sensors.filter { $0.group == "CPU" }.map(\.value)
        let gpuValues = sensors.filter { $0.group == "GPU" }.map(\.value)
        let cpuMean = SamplingCatalog.mean(cpuValues)
        let gpuMean = SamplingCatalog.mean(gpuValues)

        let fanRPM = fanReadings.filter { $0.isFinite && $0 >= 0 && $0 <= 20000 }.max()
        let fanCount = cachedFanCount.isFinite && cachedFanCount >= 0 && cachedFanCount <= 8
            ? Int(cachedFanCount.rounded()) : nil
        let fanMax = cachedFanMax.isFinite && cachedFanMax >= 1000 && cachedFanMax <= 20000
            ? cachedFanMax : nil
        let fanMin = cachedFanMin.isFinite && cachedFanMin >= 0
            && (fanMax == nil || cachedFanMin < fanMax!)
            ? cachedFanMin : nil
        let validGPU = gpuRaw.isFinite && gpuRaw >= 0 && gpuRaw <= 100 ? gpuRaw : nil
        let charging: Bool? = powerInfo.charging < 0 ? nil : powerInfo.charging != 0
        let powerWatts = powerInfo.powerWatts.isFinite
            && powerInfo.powerWatts >= 0.1 && powerInfo.powerWatts < 500
            ? (powerInfo.powerWatts * 10).rounded() / 10 : nil

        // Update 60-second recent history on BOTH full and sensor-only reads (tolerating minor NTP steps).
        if let lastPoint = recentCPUHistory.last {
            let delta = sensorDate.timeIntervalSince(lastPoint.date)
            if delta > 30 || delta < -5 {
                recentCPUHistory.removeAll()
            }
        }
        recentCPUHistory.append(HistoryPoint(date: sensorDate, cpu: cpuMean, gpu: gpuMean))
        recentCPUHistory.removeAll { sensorDate.timeIntervalSince($0.date) > 75 }
        let cpuTrend = ThermalAssessment.trendSlopePerMinute(history: recentCPUHistory, windowSeconds: 60)

        if !includeProcesses {
            let notice: String?
            if cpuValues.isEmpty { notice = "CPU temperature unavailable. No guessed reading." }
            else if !SamplingCatalog.isSupportedChip(chip) { notice = "Limited sensor support on this chip." }
            else { notice = nil }
            let snapshot = Snapshot(
                date: sensorDate,
                chip: chip,
                sensors: sensors,
                cpuTemperature: cpuMean,
                cpuPeak: cpuValues.max(),
                gpuTemperature: gpuMean,
                batteryTemperature: sensors.first { $0.group == "Battery" }?.value,
                fanRPM: fanRPM,
                fanCount: fanCount,
                fanMinimum: fanMin,
                fanMaximum: fanMax,
                gpuUsage: validGPU,
                charging: charging,
                systemPowerWatts: powerWatts,
                memoryPressure: memPressure,
                cpuCores: topology.logical,
                performanceCores: topology.performance,
                efficiencyCores: topology.efficiency,
                cpuTrendPerMinute: cpuTrend,
                thermalState: thermalState,
                contributors: [],
                treeContributors: [],
                processes: [],
                orphanedProcesses: [],
                observedProcesses: 0,
                sampleSeconds: 0,
                evidenceSeconds: 0,
                explanation: "Sensor-only reading. Run status for process contributors.",
                notice: notice
            )
            return SampleObservation(snapshot: snapshot, controls: .empty)
        }

        let collection = readProcesses(includeSystemFallback: includeSystemFallback)
        let awakeUptime = hardware.awakeSeconds()
        let continuousUptime = hardware.monotonicSeconds()
        return accumulateObservation(
            date: sensorDate,
            sensors: sensors,
            cpuMean: cpuMean,
            cpuPeak: cpuValues.max(),
            gpuMean: gpuMean,
            fanRPM: fanRPM,
            fanCount: fanCount,
            fanMin: fanMin,
            fanMax: fanMax,
            validGPU: validGPU,
            charging: charging,
            chargingRaw: powerInfo.charging,
            powerWatts: powerWatts,
            memPressure: memPressure,
            cpuTrend: cpuTrend,
            thermalState: thermalState,
            counters: collection.counters,
            completeCoverage: collection.complete,
            awakeUptime: awakeUptime,
            continuousUptime: continuousUptime
        )
    }

    // MARK: Hardware SMC & Fan Handling

    private func readValidSensorsWithReconnect() -> [SensorReading] {
        let wasOpen = hardware.isSMCOpen
        if !wasOpen {
            _ = hardware.openSMC()
            staticFanLoaded = false
            fanProbeAttempts = 0
        }
        var sensors = readValidCatalog()
        if wasOpen && sensors.isEmpty {
            hardware.closeSMC()
            staticFanLoaded = false
            fanProbeAttempts = 0
            if hardware.openSMC() {
                sensors = readValidCatalog()
            }
        }
        return sensors
    }

    private func readValidCatalog() -> [SensorReading] {
        catalog.compactMap { entry in
            let value = hardware.readSMC(entry.key)
            guard value.isFinite, value >= 10, value < 150 else { return nil }
            return SensorReading(key: entry.key, name: entry.name, group: entry.group, value: value)
        }
    }

    private func loadStaticFanBoundsIfNeeded() {
        guard !staticFanLoaded, hardware.isSMCOpen else { return }
        fanProbeAttempts += 1
        let count = hardware.readSMC("FNum")
        if count.isFinite && count >= 0 && count <= 8 {
            cachedFanCount = count
            if count > 0 {
                let mins = ["F0Mn", "F1Mn"].map(hardware.readSMC)
                    .filter { $0.isFinite && $0 >= 0 && $0 <= 20000 }
                let maxs = ["F0Mx", "F1Mx"].map(hardware.readSMC)
                    .filter { $0.isFinite && $0 >= 1000 && $0 <= 20000 }
                cachedFanMin = mins.min() ?? .nan
                cachedFanMax = maxs.max() ?? .nan
            } else {
                cachedFanMin = .nan
                cachedFanMax = .nan
            }
            staticFanLoaded = true
        } else if fanProbeAttempts >= 2 {
            // Stop probing fan keys until SMC reconnects.
            staticFanLoaded = true
        }
    }

    private func readFanSpeeds() -> [Double] {
        if staticFanLoaded && cachedFanCount == 0 { return [] }
        return ["F0Ac", "F1Ac"].map(hardware.readSMC)
    }

    // MARK: Process Collection & Identity Cache

    private func readProcesses(includeSystemFallback: Bool) -> (counters: [ProcessCounter]?, complete: Bool) {
        seenIdentities.removeAll(keepingCapacity: true)
        defer { swap(&identities, &seenIdentities) }
        let native = nativeProcesses()
        guard includeSystemFallback else {
            return (native, false)
        }
        let fallback = systemProcesses(excluding: Set((native ?? []).map(\.pid)))
        guard native != nil || fallback != nil else { return (nil, false) }
        return ((native ?? []) + (fallback ?? []), native != nil && fallback != nil)
    }

    private func resolveIdentity(_ key: String, pid: Int32) -> ProcessIdentity {
        if let known = identities[key] ?? seenIdentities[key] {
            seenIdentities[key] = known
            return known
        }
        let path = hardware.readProcessPath(pid: pid)
        let parts = path.split(separator: "/")
        let rawName = pid == 0 ? "kernel_task" : parts.last.map(String.init) ?? "Process \(pid)"
        let rawApp = parts.first { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) } ?? rawName
        let resolved = ProcessIdentity(
            name: SamplingCatalog.sanitizeName(rawName),
            app: SamplingCatalog.sanitizeName(rawApp),
            applicationPath: SamplingCatalog.applicationPath(for: path),
            executablePath: path.isEmpty ? nil : path,
            isSystem: SamplingCatalog.isSystemDaemon(executable: path, pid: pid)
        )
        // Transient empty path lookups are retried on the next sample.
        if !path.isEmpty || pid == 0 {
            seenIdentities[key] = resolved
        }
        return resolved
    }

    private func nativeProcesses() -> [ProcessCounter]? {
        guard let entries = hardware.readNativeProcesses() else { return nil }
        return entries.map { entry in
            let key = "\(entry.pid):\(entry.birthNS)"
            let known = resolveIdentity(key, pid: entry.pid)
            return ProcessCounter(
                identity: key,
                pid: entry.pid,
                name: known.name,
                app: known.app,
                cpuNS: entry.cpuNS,
                bornUptime: Double(entry.birthNS) / 1_000_000_000,
                applicationPath: known.applicationPath,
                isSystem: known.isSystem,
                ppid: entry.ppid,
                bsdBirth: entry.bsdBirth,
                memoryBytes: entry.memoryBytes,
                diskBytes: entry.diskBytes,
                executablePath: known.executablePath,
                isOwnUser: entry.isOwnUser,
                isStopped: entry.isStopped
            )
        }
    }

    private func systemProcesses(excluding nativePIDs: Set<Int32>) -> [ProcessCounter]? {
        guard let output = hardware.readPSFallbackOutput() else { return nil }
        return output.split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard fields.count == 7,
                  let pid = Int32(fields[0]),
                  !nativePIDs.contains(pid),
                  let cpuNS = SamplingCatalog.cpuTime(String(fields[1])) else { return nil }
            let key = "ps:\(pid):\(fields[2...6].joined(separator: " "))"
            let known = resolveIdentity(key, pid: pid)
            return ProcessCounter(
                identity: key,
                pid: pid,
                name: known.name,
                app: known.app,
                cpuNS: cpuNS,
                bornUptime: nil,
                applicationPath: known.applicationPath,
                isSystem: known.isSystem,
                ppid: -1,
                bsdBirth: 0,
                memoryBytes: 0,
                diskBytes: 0,
                executablePath: known.executablePath,
                isOwnUser: false,
                isStopped: false
            )
        }
    }

    // MARK: Rolling Accumulation & Attribution

    private func resetAccumulator() {
        previous.removeAll()
        previousAwake = nil
        previousContinuous = nil
        intervals.removeAll()
        lastProcessRows.removeAll()
        lastSampleSeconds = 0
        knownSystemApps = ["kernel_task"]
        processBurnSeconds.removeAll()
        appBurnSeconds.removeAll()
        treeBurnSeconds.removeAll()
        recentCPUHistory.removeAll()
    }

    private func resolveTreeOwner(
        for counter: ProcessCounter,
        byPID: [Int32: ProcessCounter]
    ) -> (app: String, applicationPath: String?) {
        if let appPath = counter.applicationPath {
            return (counter.app, appPath)
        }
        if counter.isSystem || counter.pid <= 1 {
            return (counter.app, nil)
        }
        var currentPID = counter.ppid
        var visited = Set<Int32>([counter.pid])
        for _ in 0..<16 {
            guard currentPID > 1, visited.insert(currentPID).inserted,
                  let parent = byPID[currentPID] else { break }
            if let appPath = parent.applicationPath {
                return (parent.app, appPath)
            }
            currentPID = parent.ppid
        }
        return (counter.app, nil)
    }

    private func accumulateObservation(
        date: Date,
        sensors: [SensorReading],
        cpuMean: Double?,
        cpuPeak: Double?,
        gpuMean: Double?,
        fanRPM: Double?,
        fanCount: Int?,
        fanMin: Double?,
        fanMax: Double?,
        validGPU: Double?,
        charging: Bool?,
        chargingRaw: Int32,
        powerWatts: Double?,
        memPressure: MemoryPressure,
        cpuTrend: Double?,
        thermalState: ThermalPressure,
        counters: [ProcessCounter]?,
        completeCoverage: Bool,
        awakeUptime: Double,
        continuousUptime: Double
    ) -> SampleObservation {
        var current: [String: ProcessCounter] = [:]
        var uniqueCounters: [ProcessCounter] = []
        var byPID: [Int32: ProcessCounter] = [:]
        if let counters {
            var seenPIDs = Set<Int32>()
            uniqueCounters.reserveCapacity(counters.count)
            for counter in counters {
                guard counter.pid >= 0,
                      current[counter.identity] == nil,
                      seenPIDs.insert(counter.pid).inserted else { continue }
                current[counter.identity] = counter
                byPID[counter.pid] = counter
                uniqueCounters.append(counter)
            }
        }

        var treeAppByPID: [Int32: String] = [:]
        var treePathByApp: [String: Set<String>] = [:]
        if !uniqueCounters.isEmpty {
            treeAppByPID.reserveCapacity(uniqueCounters.count)
            for counter in uniqueCounters {
                let resolved = resolveTreeOwner(for: counter, byPID: byPID)
                treeAppByPID[counter.pid] = resolved.app
                if let path = resolved.applicationPath {
                    treePathByApp[resolved.app, default: []].insert(path)
                }
            }
        }

        if counters != nil {
            if let prevAwake = previousAwake, let prevCont = previousContinuous {
                let awakeElapsed = awakeUptime - prevAwake
                let continuousElapsed = continuousUptime - prevCont
                let clockSkewed = awakeElapsed < 0 || continuousElapsed < 0
                    || abs(continuousElapsed - awakeElapsed) > 1.0
                if !clockSkewed && continuousElapsed >= 0.5 && continuousElapsed <= 25 && awakeElapsed >= 0.5 {
                    var cpuSeconds: [String: Double] = [:]
                    var treeCPUSeconds: [String: Double] = [:]
                    var rows: [ActiveProcessRow] = []
                    var nextProcessBurn: [String: Double] = [:]
                    var appNowCPU: [String: Double] = [:]
                    var treeNowCPU: [String: Double] = [:]

                    for counter in uniqueCounters {
                        let seconds: Double
                        let diskMBPerSec: Double
                        if let old = previous[counter.identity], counter.cpuNS >= old.cpuNS {
                            seconds = Double(counter.cpuNS - old.cpuNS) / 1_000_000_000
                            let diskDelta = counter.diskBytes >= old.diskBytes ? counter.diskBytes - old.diskBytes : 0
                            diskMBPerSec = (Double(diskDelta) / 1_048_576.0) / awakeElapsed
                        } else if let birth = counter.bornUptime, birth >= prevAwake, birth <= awakeUptime {
                            seconds = Double(counter.cpuNS) / 1_000_000_000
                            diskMBPerSec = (Double(counter.diskBytes) / 1_048_576.0) / awakeElapsed
                        } else {
                            continue
                        }
                        let cpu = seconds / awakeElapsed * 100
                        guard cpu.isFinite, cpu >= 0 else { continue }

                        let priorBurn = processBurnSeconds[counter.identity] ?? 0
                        let updatedBurn: Double
                        if cpu >= Self.burnCPUThreshold {
                            updatedBurn = priorBurn + awakeElapsed
                            nextProcessBurn[counter.identity] = updatedBurn
                        } else if cpu >= 15.0 && priorBurn > 0 {
                            updatedBurn = priorBurn
                            nextProcessBurn[counter.identity] = updatedBurn
                        } else {
                            updatedBurn = 0
                        }

                        guard cpu >= Self.activeCPUThreshold || counter.isStopped else { continue }

                        let treeOwner = treeAppByPID[counter.pid] ?? counter.app
                        if seconds > 0 {
                            cpuSeconds[counter.app, default: 0] += seconds
                            treeCPUSeconds[treeOwner, default: 0] += seconds
                        }
                        appNowCPU[counter.app, default: 0] += cpu
                        treeNowCPU[treeOwner, default: 0] += cpu

                        let memMB = Int((Double(counter.memoryBytes) / 1_048_576.0).rounded())
                        let roundedDisk = (diskMBPerSec * 10).rounded() / 10
                        let orphaned = counter.ppid == 1
                            && !counter.isSystem
                            && counter.applicationPath == nil
                            && counter.isOwnUser
                            && !counter.isStopped
                            && cpu >= Self.burnCPUThreshold
                            && updatedBurn >= Self.orphanBurnThresholdSeconds

                        rows.append(ActiveProcessRow(
                            reading: ProcessReading(
                                pid: counter.pid,
                                name: counter.name,
                                app: counter.app,
                                cpu: cpu,
                                treeApp: treeOwner == counter.app ? nil : treeOwner,
                                memoryMB: memMB,
                                diskMBPerSec: roundedDisk,
                                burnSeconds: updatedBurn.rounded(),
                                isOrphaned: orphaned
                            ),
                            control: ProcessControl(
                                ppid: counter.ppid,
                                bsdBirth: counter.bsdBirth,
                                executablePath: counter.executablePath,
                                isOwnUser: counter.isOwnUser,
                                isStopped: counter.isStopped,
                                isSystem: counter.isSystem
                            )
                        ))
                    }

                    processBurnSeconds = nextProcessBurn
                    var nextAppBurn: [String: Double] = [:]
                    for (app, cpu) in appNowCPU {
                        if cpu >= Self.burnCPUThreshold {
                            nextAppBurn[app] = (appBurnSeconds[app] ?? 0) + awakeElapsed
                        } else if cpu >= 15.0, let prior = appBurnSeconds[app] {
                            nextAppBurn[app] = prior
                        }
                    }
                    appBurnSeconds = nextAppBurn

                    var nextTreeBurn: [String: Double] = [:]
                    for (tree, cpu) in treeNowCPU {
                        if cpu >= Self.burnCPUThreshold {
                            nextTreeBurn[tree] = (treeBurnSeconds[tree] ?? 0) + awakeElapsed
                        } else if cpu >= 15.0, let prior = treeBurnSeconds[tree] {
                            nextTreeBurn[tree] = prior
                        }
                    }
                    treeBurnSeconds = nextTreeBurn

                    intervals.append(ProcessInterval(
                        seconds: awakeElapsed,
                        cpuSeconds: cpuSeconds,
                        treeCPUSeconds: treeCPUSeconds
                    ))
                    var totalWindow = intervals.reduce(0) { $0 + $1.seconds }
                    while intervals.count > 1 && (totalWindow - intervals[0].seconds >= 30.0 || intervals.count > 20) {
                        totalWindow -= intervals.removeFirst().seconds
                    }
                    previous = current
                    previousAwake = awakeUptime
                    previousContinuous = continuousUptime
                    lastProcessRows = rows
                    lastSampleSeconds = awakeElapsed
                } else if clockSkewed || continuousElapsed > 25 {
                    intervals.removeAll()
                    processBurnSeconds.removeAll()
                    appBurnSeconds.removeAll()
                    treeBurnSeconds.removeAll()
                    previous = current
                    previousAwake = awakeUptime
                    previousContinuous = continuousUptime
                    lastProcessRows.removeAll()
                    lastSampleSeconds = 0
                } else {
                    // Sub-0.5s burst refresh: preserve baseline while syncing live liveness and paused state.
                    var existingPIDs = Set<Int32>()
                    lastProcessRows = lastProcessRows.compactMap { row in
                        guard let live = byPID[row.reading.pid] else { return nil }
                        existingPIDs.insert(row.reading.pid)
                        var updated = row
                        updated.control = ProcessControl(
                            ppid: live.ppid,
                            bsdBirth: live.bsdBirth,
                            executablePath: live.executablePath,
                            isOwnUser: live.isOwnUser,
                            isStopped: live.isStopped,
                            isSystem: live.isSystem
                        )
                        return updated
                    }
                    for counter in uniqueCounters where counter.isStopped && !existingPIDs.contains(counter.pid) {
                        let treeOwner = treeAppByPID[counter.pid] ?? counter.app
                        lastProcessRows.append(ActiveProcessRow(
                            reading: ProcessReading(
                                pid: counter.pid,
                                name: counter.name,
                                app: counter.app,
                                cpu: 0,
                                treeApp: treeOwner == counter.app ? nil : treeOwner,
                                memoryMB: Int((Double(counter.memoryBytes) / 1_048_576.0).rounded())
                            ),
                            control: ProcessControl(
                                ppid: counter.ppid,
                                bsdBirth: counter.bsdBirth,
                                executablePath: counter.executablePath,
                                isOwnUser: counter.isOwnUser,
                                isStopped: true,
                                isSystem: counter.isSystem
                            )
                        ))
                    }
                }
            } else {
                intervals.removeAll()
                previous = current
                previousAwake = awakeUptime
                previousContinuous = continuousUptime
                lastProcessRows.removeAll()
                lastSampleSeconds = 0
            }
        } else {
            resetAccumulator()
        }

        let activeRows = lastProcessRows
        let sampleSeconds = lastSampleSeconds
        let evidenceSeconds = intervals.reduce(0) { $0 + $1.seconds }

        var appCPU: [String: Double] = [:]
        var appAverage: [String: Double] = [:]
        var appCounts: [String: Int] = [:]
        var appPaths: [String: Set<String>] = [:]
        var appMemoryBytes: [String: UInt64] = [:]
        var appDiskRate: [String: Double] = [:]
        var appPrimaryRow: [String: ActiveProcessRow] = [:]

        var treeCPU: [String: Double] = [:]
        var treeAverage: [String: Double] = [:]
        var treeCounts: [String: Int] = [:]
        var treeMemoryBytes: [String: UInt64] = [:]
        var treeDiskRate: [String: Double] = [:]
        var treePrimaryRow: [String: ActiveProcessRow] = [:]

        var pidControls: [Int32: ProcessControl] = [:]
        var nonSystemSeen: Set<String> = []
        var systemSeen: Set<String> = []

        for active in activeRows {
            let row = active.reading
            pidControls[row.pid] = active.control
            appCPU[row.app, default: 0] += row.cpu
            appDiskRate[row.app, default: 0] += row.diskMBPerSec
            if let existing = appPrimaryRow[row.app] {
                if row.cpu > existing.reading.cpu { appPrimaryRow[row.app] = active }
            } else {
                appPrimaryRow[row.app] = active
            }
            let owner = row.treeApp ?? row.app
            treeCPU[owner, default: 0] += row.cpu
            treeDiskRate[owner, default: 0] += row.diskMBPerSec
            if let existing = treePrimaryRow[owner] {
                if row.cpu > existing.reading.cpu { treePrimaryRow[owner] = active }
            } else {
                treePrimaryRow[owner] = active
            }
        }

        var appFallbackCounter: [String: ProcessCounter] = [:]
        var treeFallbackCounter: [String: ProcessCounter] = [:]
        for counter in current.values {
            appCounts[counter.app, default: 0] += 1
            appMemoryBytes[counter.app, default: 0] += counter.memoryBytes
            if let path = counter.applicationPath { appPaths[counter.app, default: []].insert(path) }
            if counter.isSystem && counter.applicationPath == nil {
                systemSeen.insert(counter.app)
            } else {
                nonSystemSeen.insert(counter.app)
            }
            if counter.isOwnUser && !counter.isSystem {
                if let existing = appFallbackCounter[counter.app] {
                    if (counter.isStopped && !existing.isStopped)
                        || (counter.isStopped == existing.isStopped && counter.memoryBytes > existing.memoryBytes) {
                        appFallbackCounter[counter.app] = counter
                    }
                } else {
                    appFallbackCounter[counter.app] = counter
                }
            }
            let owner = treeAppByPID[counter.pid] ?? counter.app
            treeCounts[owner, default: 0] += 1
            treeMemoryBytes[owner, default: 0] += counter.memoryBytes
            if counter.isOwnUser && !counter.isSystem {
                if let existing = treeFallbackCounter[owner] {
                    if (counter.isStopped && !existing.isStopped)
                        || (counter.isStopped == existing.isStopped && counter.memoryBytes > existing.memoryBytes) {
                        treeFallbackCounter[owner] = counter
                    }
                } else {
                    treeFallbackCounter[owner] = counter
                }
            }
        }

        var activeAppNames = Set(current.values.map(\.app))
        for interval in intervals {
            activeAppNames.formUnion(interval.cpuSeconds.keys)
            activeAppNames.formUnion(interval.treeCPUSeconds.keys)
        }
        activeAppNames.insert("kernel_task")
        knownSystemApps.formIntersection(activeAppNames)
        knownSystemApps.subtract(nonSystemSeen)
        knownSystemApps.formUnion(systemSeen.subtracting(nonSystemSeen))

        if evidenceSeconds > 0 {
            for interval in intervals {
                for (app, seconds) in interval.cpuSeconds {
                    appAverage[app, default: 0] += seconds / evidenceSeconds * 100
                }
                for (owner, seconds) in interval.treeCPUSeconds {
                    treeAverage[owner, default: 0] += seconds / evidenceSeconds * 100
                }
            }
        }

        func buildGroup(
            cpuMap: [String: Double],
            avgMap: [String: Double],
            counts: [String: Int],
            pathsMap: [String: Set<String>],
            memBytes: [String: UInt64],
            diskMap: [String: Double],
            burnMap: [String: Double],
            primaryRows: [String: ActiveProcessRow],
            fallbackCounters: [String: ProcessCounter]
        ) -> ([Contributor], [String: ContributorControl]) {
            var list: [Contributor] = []
            var controls: [String: ContributorControl] = [:]
            for app in Set(cpuMap.keys).union(avgMap.keys) {
                let cpu = cpuMap[app] ?? 0
                let avg = avgMap[app] ?? 0
                let primary = primaryRows[app]
                let fallback = fallbackCounters[app]
                let stopped = primary?.control.isStopped ?? fallback?.isStopped ?? false
                guard cpu >= Self.activeCPUThreshold || avg >= Self.activeCPUThreshold || stopped else {
                    continue
                }
                let paths = Array(pathsMap[app] ?? []).sorted()
                let memMB = Int((Double(memBytes[app] ?? 0) / 1_048_576.0).rounded())
                let disk = ((diskMap[app] ?? 0) * 10).rounded() / 10
                let item = Contributor(
                    id: app,
                    name: app,
                    cpu: cpu,
                    averageCPU: avg,
                    processCount: counts[app] ?? 0,
                    memoryMB: memMB,
                    diskMBPerSec: disk,
                    burnSeconds: (burnMap[app] ?? 0).rounded()
                )
                list.append(item)
                controls[app] = ContributorControl(
                    applicationPaths: paths,
                    isSystem: paths.isEmpty && knownSystemApps.contains(app),
                    isOrphaned: primary?.reading.isOrphaned ?? false,
                    primaryPID: primary?.reading.pid ?? fallback?.pid,
                    primaryBSDBirth: primary?.control.bsdBirth ?? fallback?.bsdBirth ?? 0,
                    executablePath: primary?.control.executablePath ?? fallback?.executablePath,
                    isOwnUser: primary?.control.isOwnUser ?? fallback?.isOwnUser ?? false,
                    isStopped: stopped
                )
            }
            list.sort {
                $0.averageCPU == $1.averageCPU ? $0.cpu > $1.cpu : $0.averageCPU > $1.averageCPU
            }
            return (list, controls)
        }

        let (contributors, appControls) = buildGroup(
            cpuMap: appCPU, avgMap: appAverage, counts: appCounts, pathsMap: appPaths,
            memBytes: appMemoryBytes, diskMap: appDiskRate, burnMap: appBurnSeconds,
            primaryRows: appPrimaryRow, fallbackCounters: appFallbackCounter
        )
        let (treeContributors, treeControls) = buildGroup(
            cpuMap: treeCPU, avgMap: treeAverage, counts: treeCounts, pathsMap: treePathByApp,
            memBytes: treeMemoryBytes, diskMap: treeDiskRate, burnMap: treeBurnSeconds,
            primaryRows: treePrimaryRow, fallbackCounters: treeFallbackCounter
        )

        let sortedProcesses = activeRows.sorted { lhs, rhs in
            if lhs.control.isStopped != rhs.control.isStopped && (lhs.reading.cpu < 1 && rhs.reading.cpu < 1) {
                return lhs.control.isStopped
            }
            return lhs.reading.cpu > rhs.reading.cpu
        }.prefix(12).map(\.reading)

        let orphanedReadings: [ProcessReading] = activeRows.compactMap { row in
            row.reading.isOrphaned ? row.reading : nil
        }
        let orphaned = orphanedReadings.sorted { lhs, rhs in
            if lhs.burnSeconds == rhs.burnSeconds { return lhs.cpu > rhs.cpu }
            return lhs.burnSeconds > rhs.burnSeconds
        }

        let notice: String?
        if cpuMean == nil { notice = "CPU temperature unavailable. No guessed reading." }
        else if counters == nil { notice = "Process readings unavailable. Heat sources are unknown." }
        else if !completeCoverage { notice = "Partial process readings. Some heat sources may be missing." }
        else if !SamplingCatalog.isSupportedChip(chip) { notice = "Limited sensor support on this chip." }
        else { notice = nil }

        let snapshot = Snapshot(
            date: date,
            chip: chip,
            sensors: sensors,
            cpuTemperature: cpuMean,
            cpuPeak: cpuPeak,
            gpuTemperature: gpuMean,
            batteryTemperature: sensors.first { $0.group == "Battery" }?.value,
            fanRPM: fanRPM,
            fanCount: fanCount,
            fanMinimum: fanMin,
            fanMaximum: fanMax,
            gpuUsage: validGPU,
            charging: charging,
            systemPowerWatts: powerWatts,
            memoryPressure: memPressure,
            cpuCores: topology.logical,
            performanceCores: topology.performance,
            efficiencyCores: topology.efficiency,
            cpuTrendPerMinute: cpuTrend,
            thermalState: thermalState,
            contributors: contributors,
            treeContributors: treeContributors,
            processes: Array(sortedProcesses),
            orphanedProcesses: Array(orphaned.prefix(5)),
            observedProcesses: counters == nil ? 0 : uniqueCounters.count,
            sampleSeconds: sampleSeconds,
            evidenceSeconds: evidenceSeconds,
            explanation: SamplingCatalog.explain(
                contributors,
                evidenceSeconds: evidenceSeconds,
                gpuUsage: validGPU,
                charging: chargingRaw == 1,
                processesAvailable: counters != nil,
                completeCoverage: completeCoverage
            ),
            notice: notice
        )
        let controlIndex = ControlIndex(byApp: appControls, byTreeApp: treeControls, byPID: pidControls)
        return SampleObservation(snapshot: snapshot, controls: controlIndex)
    }
}
