import Foundation
import Darwin
import Hardware

public struct NativeProcessSample: Equatable, Sendable {
    public let pid: Int32
    public let ppid: Int32
    public let birthNS: UInt64
    public let bsdBirth: UInt64
    public let cpuNS: UInt64
    public let systemCPUNS: UInt64
    public let gpuNS: UInt64
    public let wakeups: UInt64
    public let pageins: UInt64
    public let memoryBytes: UInt64
    public let diskBytes: UInt64
    public let diskReadBytes: UInt64
    public let diskWriteBytes: UInt64
    public let isOwnUser: Bool
    public let isStopped: Bool
    public let hasGPUClient: Bool
    /// Changes when the process runs a new executable with exec.
    public let imageTag: UInt64

    public init(
        pid: Int32,
        ppid: Int32 = -1,
        birthNS: UInt64,
        bsdBirth: UInt64 = 0,
        cpuNS: UInt64,
        systemCPUNS: UInt64 = 0,
        gpuNS: UInt64 = 0,
        wakeups: UInt64 = 0,
        pageins: UInt64 = 0,
        memoryBytes: UInt64 = 0,
        diskBytes: UInt64 = 0,
        diskReadBytes: UInt64 = 0,
        diskWriteBytes: UInt64 = 0,
        isOwnUser: Bool = false,
        isStopped: Bool = false,
        hasGPUClient: Bool = false,
        imageTag: UInt64 = 0
    ) {
        self.pid = pid
        self.ppid = ppid
        self.birthNS = birthNS
        self.bsdBirth = bsdBirth
        self.cpuNS = cpuNS
        self.systemCPUNS = systemCPUNS
        self.gpuNS = gpuNS
        self.wakeups = wakeups
        self.pageins = pageins
        self.memoryBytes = memoryBytes
        self.diskBytes = diskBytes
        self.diskReadBytes = diskReadBytes
        self.diskWriteBytes = diskWriteBytes
        self.isOwnUser = isOwnUser
        self.isStopped = isStopped
        self.hasGPUClient = hasGPUClient
        self.imageTag = imageTag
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
    /// Mean clock of active CPU cores since the previous read. NaN means unavailable.
    func readCPUClockMHz() -> Double
    func readMemoryPressureLevel() -> Int32
    func readMemoryStats() -> MemoryStats
    func readCPUTopology() -> CPUTopology
    func readCPUBrand() -> String
    func readThermalPressure() -> ThermalPressure
    func readNativeProcesses() -> [NativeProcessSample]?
    func readProcessPath(pid: Int32) -> String
    /// Name a script gives its main thread under a shared runtime such as Node. Empty when unknown.
    func readProcessTitle(pid: Int32) -> String
    func readPSFallbackOutput() -> String?
    func awakeSeconds() -> Double
    func monotonicSeconds() -> Double
    func currentDate() -> Date
}

public extension HardwareAdapter {
    /// Test fakes that predate memory stats report every figure as unavailable.
    func readMemoryStats() -> MemoryStats { .unavailable }
    /// Test fakes without a clock report it as unavailable.
    func readCPUClockMHz() -> Double { .nan }
    /// Test fakes without titles match agents by path only.
    func readProcessTitle(pid: Int32) -> String { "" }
}

/// Production hardware adapter bridging Hardware.c, sysctl, ProcessInfo, and bounded /bin/ps.
public final class LiveHardwareAdapter: HardwareAdapter {
    private var connection: OpaquePointer?
    private let clock = hw_clock_open()
    private var pathBuffer = [CChar](repeating: 0, count: 4096)

    public init() {}
    deinit {
        hw_close(connection)
        hw_clock_close(clock)
    }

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

    public func readCPUClockMHz() -> Double {
        hw_clock_mhz(clock)
    }

    public func readMemoryPressureLevel() -> Int32 {
        hw_memory_pressure()
    }

    /// Reads RAM size, swap use, and compressor size via read-only sysctl. Failed reads stay nil.
    public func readMemoryStats() -> MemoryStats {
        func readUInt64(_ name: String) -> UInt64? {
            var value: UInt64 = 0
            var size = MemoryLayout<UInt64>.size
            guard sysctlbyname(name, &value, &size, nil, 0) == 0, size == MemoryLayout<UInt64>.size else { return nil }
            return value
        }
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        let swapOK = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0
            && swapSize == MemoryLayout<xsw_usage>.size
        let physical = readUInt64("hw.memsize").flatMap { $0 > 0 ? $0 : nil }
        return MemoryStats(
            physicalBytes: physical,
            swapUsedBytes: swapOK ? swap.xsu_used : nil,
            swapTotalBytes: swapOK ? swap.xsu_total : nil,
            compressedBytes: readUInt64("vm.compressor_bytes_used")
        )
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
                systemCPUNS: entry.system_cpu_ns,
                gpuNS: entry.gpu_ns,
                wakeups: entry.wakeups,
                pageins: entry.pageins,
                memoryBytes: entry.memory_bytes,
                diskBytes: entry.disk_bytes,
                diskReadBytes: entry.disk_read_bytes,
                diskWriteBytes: entry.disk_write_bytes,
                isOwnUser: entry.is_own_user != 0,
                isStopped: entry.is_stopped != 0,
                hasGPUClient: entry.has_gpu_client != 0,
                imageTag: entry.image_tag
            )
        }
    }

    public func readProcessPath(pid: Int32) -> String {
        pathBuffer[0] = 0
        let length = hw_process_path(pid, &pathBuffer, UInt32(pathBuffer.count))
        guard length > 0 else { return "" }
        let count = min(Int(length), pathBuffer.count)
        return pathBuffer.withUnsafeBytes { raw in
            String(decoding: raw.prefix(count), as: UTF8.self)
        }
    }

    public func readProcessTitle(pid: Int32) -> String {
        pathBuffer[0] = 0
        let length = hw_process_title(pid, &pathBuffer, UInt32(pathBuffer.count))
        guard length > 0 else { return "" }
        let limit = min(Int(length), pathBuffer.count)
        return pathBuffer.withUnsafeBytes { raw in
            let slice = raw.prefix(limit)
            let nulIdx = slice.firstIndex(of: 0) ?? slice.endIndex
            return String(decoding: slice[..<nulIdx], as: UTF8.self)
        }
    }

    // Requests only numeric counters and start dates, never command lines.
    public func readPSFallbackOutput() -> String? {
        var pointer: UnsafeMutablePointer<CChar>?
        let length = hw_read_ps_fallback(&pointer)
        guard length >= 0, let pointer else { return nil }
        defer { hw_free_buffer(pointer) }
        return pointer.withMemoryRebound(to: UInt8.self, capacity: Int(length)) { bytes in
            String(decoding: UnsafeBufferPointer(start: bytes, count: Int(length)), as: UTF8.self)
        }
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
    private static func matchesChipGeneration(_ chip: String, _ token: String) -> Bool {
        var searchStart = chip.startIndex
        while let range = chip.range(of: token, range: searchStart..<chip.endIndex) {
            if range.upperBound == chip.endIndex { return true }
            let next = chip[range.upperBound]
            if !(next.isASCII && next.isNumber) { return true }
            searchStart = range.upperBound
        }
        return false
    }

    public static func isSupportedChip(_ chip: String) -> Bool {
        matchesChipGeneration(chip, "Apple M1")
            || matchesChipGeneration(chip, "Apple M2")
            || matchesChipGeneration(chip, "Apple M3")
            || matchesChipGeneration(chip, "Apple M4")
            || chip.contains("Intel")
    }

    public static func sensorCatalog(for chip: String) -> [SensorCatalogEntry] {
        if matchesChipGeneration(chip, "Apple M4") {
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
        if matchesChipGeneration(chip, "Apple M3") {
            let efficiency = ["Te05", "Te0L", "Te0P", "Te0S"]
            let performance = [
                "Tf04", "Tf09", "Tf0A", "Tf0B", "Tf0D", "Tf0E",
                "Tf44", "Tf49", "Tf4A", "Tf4B", "Tf4D", "Tf4E"
            ]
            let graphics = ["Tf14", "Tf18", "Tf19", "Tf1A", "Tf24", "Tf28", "Tf29", "Tf2A"]
            return buildCatalog(efficiency: efficiency, performance: performance, graphics: graphics)
        }
        if matchesChipGeneration(chip, "Apple M2") {
            let efficiency = ["Tp1h", "Tp1t", "Tp1p", "Tp1l"]
            let performance = ["Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j"]
            let graphics = ["Tg0f", "Tg0j"]
            return buildCatalog(efficiency: efficiency, performance: performance, graphics: graphics)
        }
        if matchesChipGeneration(chip, "Apple M1") {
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
        let limit = max(1, maxLength)
        // Zero-allocation fast path for clean single-spaced printable ASCII within limit.
        let utf8 = raw.utf8
        if !utf8.isEmpty && utf8.count <= limit {
            var clean = true
            var prevSpace = true // rejects leading space
            var lastByte: UInt8 = 0
            for b in utf8 {
                if b == 0x20 {
                    if prevSpace { clean = false; break }
                    prevSpace = true
                } else if b >= 0x21 && b <= 0x7E {
                    prevSpace = false
                } else {
                    clean = false
                    break
                }
                lastByte = b
            }
            if clean && lastByte != 0x20 {
                return raw
            }
        }

        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(utf8.count, limit))
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            // Drop BiDi overrides/isolates and invisible zero-width format characters.
            if v == 0x00AD || v == 0x061C
                || (v >= 0x200B && v <= 0x200F)
                || (v >= 0x202A && v <= 0x202E)
                || v == 0x2060
                || (v >= 0x2066 && v <= 0x2069)
                || v == 0xFEFF {
                continue
            }
            if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F)
                || v == 0x2028 || v == 0x2029 || scalar.properties.isWhitespace {
                if !scalars.isEmpty { pendingSpace = true }
                continue
            }
            if pendingSpace {
                scalars.append(" ")
                pendingSpace = false
            }
            scalars.append(scalar)
        }
        let collapsed = String(scalars)
        guard !collapsed.isEmpty else { return "Unknown" }
        if collapsed.count <= limit { return collapsed }
        if limit == 1 { return "…" }
        return String(collapsed.prefix(limit - 1)) + "…"
    }

    public static func cpuTime(_ value: String) -> UInt64? {
        var copy = value
        return copy.withUTF8 { bytes in
            cpuTimeUTF8(bytes)
        }
    }

    static func cpuTimeUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt64? {
        let count = bytes.count
        guard count >= 3 else { return nil }
        var i = 0

        // Parse unsigned integer starting at i; returns nil if no digits or overflow.
        func parseUInt(_ limit: Int) -> (value: UInt64, end: Int)? {
            var idx = i
            var val: UInt64 = 0
            var digits = 0
            while idx < limit {
                let b = bytes[idx]
                if b >= 0x30 && b <= 0x39 {
                    let d = UInt64(b - 0x30)
                    let (m, mo) = val.multipliedReportingOverflow(by: 10)
                    if mo { return nil }
                    let (a, ao) = m.addingReportingOverflow(d)
                    if ao { return nil }
                    val = a
                    digits += 1
                    idx += 1
                } else {
                    break
                }
            }
            return digits > 0 ? (val, idx) : nil
        }

        // Check for optional days- prefix before the first ':'.
        var days: UInt64 = 0
        var dashPos = -1
        for k in 0..<count {
            let b = bytes[k]
            if b == 0x2D { // '-'
                if dashPos >= 0 { return nil }
                dashPos = k
            } else if b == 0x3A { // ':'
                break
            } else if !(b >= 0x30 && b <= 0x39) {
                return nil
            }
        }
        if dashPos >= 0 {
            guard dashPos > 0, let parsedDays = parseUInt(dashPos), parsedDays.end == dashPos else { return nil }
            days = parsedDays.value
            i = dashPos + 1
        }

        // Parse 2 or 3 colon-separated components: [hours:]minutes:seconds[.fraction]
        var part0: UInt64 = 0
        var part1: UInt64 = 0
        var part2: UInt64 = 0
        var partCount = 0
        var fracNS: UInt64 = 0
        var sawFraction = false

        while i < count {
            guard partCount < 3 else { return nil }
            guard let parsed = parseUInt(count) else { return nil }
            i = parsed.end
            if i < count && bytes[i] == 0x2E { // '.' only allowed on final seconds field
                sawFraction = true
                i += 1
                var scale: UInt64 = 100_000_000
                var fracDigits = 0
                var roundUp = false
                while i < count {
                    let b = bytes[i]
                    guard b >= 0x30 && b <= 0x39 else { return nil }
                    let d = UInt64(b - 0x30)
                    if scale > 0 {
                        fracNS += d * scale
                        scale /= 10
                    } else if fracDigits == 9 && d >= 5 {
                        roundUp = true
                    }
                    fracDigits += 1
                    i += 1
                }
                guard fracDigits > 0 else { return nil }
                if roundUp { fracNS += 1 }
            }

            if partCount == 0 { part0 = parsed.value }
            else if partCount == 1 { part1 = parsed.value }
            else { part2 = parsed.value }
            partCount += 1

            if i == count { break }
            guard !sawFraction, bytes[i] == 0x3A else { return nil }
            i += 1
            guard i < count else { return nil } // trailing ':'
        }

        let totalSeconds: UInt64
        if partCount == 2 {
            // part0 = minutes, part1 = seconds
            guard part1 < 60 else { return nil }
            let (dSec, o1) = days.multipliedReportingOverflow(by: 86_400)
            let (mSec, o2) = part0.multipliedReportingOverflow(by: 60)
            let (s1, o3) = dSec.addingReportingOverflow(mSec)
            let (s2, o4) = s1.addingReportingOverflow(part1)
            if o1 || o2 || o3 || o4 { return nil }
            totalSeconds = s2
        } else if partCount == 3 {
            // part0 = hours, part1 = minutes, part2 = seconds
            guard part1 < 60, part2 < 60 else { return nil }
            let (dSec, o1) = days.multipliedReportingOverflow(by: 86_400)
            let (hSec, o2) = part0.multipliedReportingOverflow(by: 3_600)
            let (mSec, o3) = part1.multipliedReportingOverflow(by: 60)
            let (s1, o4) = dSec.addingReportingOverflow(hSec)
            let (s2, o5) = s1.addingReportingOverflow(mSec)
            let (s3, o6) = s2.addingReportingOverflow(part2)
            if o1 || o2 || o3 || o4 || o5 || o6 { return nil }
            totalSeconds = s3
        } else {
            return nil
        }

        let (baseNS, o1) = totalSeconds.multipliedReportingOverflow(by: 1_000_000_000)
        let (finalNS, o2) = baseNS.addingReportingOverflow(fracNS)
        if o1 || o2 { return nil }
        return finalNS
    }

    public static func applicationPath(for executable: String) -> String? {
        guard executable.hasPrefix("/") else { return nil }
        let parts = executable.split(separator: "/")
        guard let index = parts.firstIndex(where: { $0.count > 4 && $0.hasSuffix(".app") }) else { return nil }
        return "/" + parts[...index].joined(separator: "/")
    }

    public static func isSystemDaemon(executable: String, pid: Int32) -> Bool {
        if pid == 0 || pid == 1 { return true }
        guard applicationPath(for: executable) == nil else { return false }
        return executable.hasPrefix("/System/")
            || executable.hasPrefix("/usr/libexec/")
            || executable.hasPrefix("/usr/sbin/")
            || executable.hasPrefix("/sbin/")
    }

    public static func mean(_ values: [Double]) -> Double? {
        var sum = 0.0
        var count = 0
        for v in values where v.isFinite {
            sum += v
            count += 1
        }
        guard count > 0 else { return nil }
        let avg = sum / Double(count)
        return avg.isFinite ? avg : nil
    }

    public static func explain(
        _ apps: [Contributor],
        evidenceSeconds: Double,
        gpuUsage: Double?,
        charging: Bool,
        processesAvailable: Bool,
        completeCoverage: Bool
    ) -> String {
        guard processesAvailable else { return "Process readings unavailable. Heat sources are unknown." }
        guard evidenceSeconds >= Snapshot.warmUpSeconds else { return "Collecting CPU activity. Wait about 15 seconds." }
        var parts: [String] = []
        let active = apps.lazy.filter {
            $0.averageCPU.isFinite && $0.averageCPU >= ThermalAssessment.notableCPU
                && $0.averageCPU < Double(Int.max) && $0.name != "kernel_task"
        }.prefix(2)
        if !active.isEmpty {
            parts.append("Likely CPU contributors: " + active.map {
                "\($0.name) (\(Int($0.averageCPU.rounded()))% average)"
            }.joined(separator: ", ") + ".")
        }
        if let gpuUsage, gpuUsage.isFinite, gpuUsage >= 30 {
            let gpuActive = apps.filter {
                $0.gpuPercent.isFinite && $0.gpuPercent >= 10 && $0.gpuPercent < Double(Int.max) && $0.name != "kernel_task"
            }
                .sorted { $0.gpuPercent > $1.gpuPercent }
                .prefix(2)
            if !gpuActive.isEmpty {
                parts.append("Likely GPU contributors: " + gpuActive.map {
                    "\($0.name) (\(Int($0.gpuPercent.rounded()))% Metal)"
                }.joined(separator: ", ") + ".")
            } else {
                parts.append("GPU load is high. Its app is unknown.")
            }
        }
        if charging { parts.append("Charging may add heat.") }
        if parts.isEmpty {
            parts.append(completeCoverage
                         ? "No sustained high CPU use. Brief tasks, graphics, or airflow may add heat."
                         : "No sustained high CPU use found. Unread processes may add heat.")
        }
        if apps.contains(where: { $0.name == "kernel_task" && $0.averageCPU.isFinite && $0.averageCPU >= ThermalAssessment.notableCPU }) {
            parts.append("kernel_task may reflect heat management, not the cause.")
        }
        return parts.joined(separator: " ")
    }
}

/// Deep sampling module owning SMC reconnects, static fan caching, identity eviction, ps parsing,
/// 30-second rolling accumulation, tree attribution, orphan detection, and unified Snapshot assembly.
public final class SamplingEngine {
    private enum ProcessKey: Hashable {
        case native(pid: Int32, birthNS: UInt64)
        case ps(String)
    }

    private struct ProcessIdentity {
        let name: String
        let app: String
        let applicationPath: String?
        let executablePath: String?
        let isSystem: Bool
        let directAgentMatch: AgentMatch?
        let imageTag: UInt64
    }

    private struct ProcessCounter {
        let identity: ProcessKey
        let pid: Int32
        let name: String
        let app: String
        let cpuNS: UInt64
        let systemCPUNS: UInt64
        let gpuNS: UInt64
        let wakeups: UInt64
        let pageins: UInt64
        let bornUptime: Double?
        let applicationPath: String?
        let isSystem: Bool
        let ppid: Int32
        let bsdBirth: UInt64
        let memoryBytes: UInt64
        let diskBytes: UInt64
        let diskReadBytes: UInt64
        let diskWriteBytes: UInt64
        let executablePath: String?
        let isOwnUser: Bool
        let isStopped: Bool
        let hasGPUClient: Bool
        let directAgentMatch: AgentMatch?
    }

    private struct ProcessInterval {
        let seconds: Double
        let cpuSeconds: [String: Double]
        let treeCPUSeconds: [String: Double]
        let agentCPUSeconds: [String: Double]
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
    private var identities: [ProcessKey: ProcessIdentity] = [:]
    private var seenIdentities: [ProcessKey: ProcessIdentity] = [:]

    // Rolling 30-second accumulator state.
    private var previous: [ProcessKey: ProcessCounter] = [:]
    private var previousAwake: Double?
    private var previousContinuous: Double?
    private var intervals: [ProcessInterval] = []
    private var lastProcessRows: [ActiveProcessRow] = []
    private var lastSampleSeconds: Double = 0
    private var knownSystemApps: Set<String> = ["kernel_task"]
    private var processBurnSeconds: [ProcessKey: Double] = [:]
    private var appBurnSeconds: [String: Double] = [:]
    private var treeBurnSeconds: [String: Double] = [:]
    private var agentBurnSeconds: [String: Double] = [:]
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
        recentCPUHistory.removeAll()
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
        let memStats = hardware.readMemoryStats()
        let thermalState = hardware.readThermalPressure()
        let clockMHz = hardware.readCPUClockMHz()
        let clockGHz = clockMHz.isFinite && clockMHz >= 100 && clockMHz <= 10_000
            ? (clockMHz / 10).rounded() / 100 : nil

        var cpuSum = 0.0
        var cpuCount = 0
        var cpuPeak: Double?
        var gpuSum = 0.0
        var gpuCount = 0
        var batteryTemp: Double?
        for sensor in sensors {
            switch sensor.group {
            case "CPU":
                cpuSum += sensor.value
                cpuCount += 1
                if let currentPeak = cpuPeak {
                    if sensor.value > currentPeak { cpuPeak = sensor.value }
                } else {
                    cpuPeak = sensor.value
                }
            case "GPU":
                gpuSum += sensor.value
                gpuCount += 1
            case "Battery":
                if batteryTemp == nil { batteryTemp = sensor.value }
            default:
                break
            }
        }
        let cpuMean = cpuCount > 0 ? cpuSum / Double(cpuCount) : nil
        let gpuMean = gpuCount > 0 ? gpuSum / Double(gpuCount) : nil

        let fanRPM = fanReadings.filter { $0.isFinite && $0 >= 0 && $0 <= 20000 }.max()
        let fanCount = cachedFanCount.isFinite && cachedFanCount >= 0 && cachedFanCount <= 8
            ? Int(cachedFanCount.rounded()) : nil
        let fanMax = cachedFanMax.isFinite && cachedFanMax >= 1000 && cachedFanMax <= 20000
            ? cachedFanMax : nil
        let fanMin = cachedFanMin.isFinite && cachedFanMin >= 0 && cachedFanMin <= 20000
            && (fanMax == nil || cachedFanMin < fanMax!)
            ? cachedFanMin : nil
        let validGPU = gpuRaw.isFinite && gpuRaw >= 0 && gpuRaw <= 100 ? gpuRaw : nil
        let charging: Bool? = powerInfo.charging < 0 ? nil : powerInfo.charging != 0
        let powerWatts = powerInfo.powerWatts.isFinite
            && powerInfo.powerWatts >= 0.1 && powerInfo.powerWatts < 500
            ? (powerInfo.powerWatts * 10).rounded() / 10 : nil

        // Update 60-second recent history on BOTH full and sensor-only reads (tolerating minor NTP steps).
        let point = HistoryPoint(date: sensorDate, cpu: cpuMean, gpu: gpuMean)
        if let lastPoint = recentCPUHistory.last {
            let delta = sensorDate.timeIntervalSince(lastPoint.date)
            if delta > 30 || delta < -5 {
                recentCPUHistory.removeAll()
                recentCPUHistory.append(point)
            } else if delta < 0 {
                recentCPUHistory.removeAll { $0.date >= sensorDate }
                recentCPUHistory.append(point)
            } else if delta == 0 {
                recentCPUHistory[recentCPUHistory.count - 1] = point
            } else {
                recentCPUHistory.append(point)
            }
        } else {
            recentCPUHistory.append(point)
        }
        recentCPUHistory.removeAll { sensorDate.timeIntervalSince($0.date) > 75 }
        if recentCPUHistory.count > 150 {
            recentCPUHistory.removeFirst(recentCPUHistory.count - 150)
        }
        let cpuTrend = ThermalAssessment.trendSlopePerMinute(history: recentCPUHistory, windowSeconds: 60)

        if !includeProcesses {
            let notice: String?
            if cpuCount == 0 { notice = "CPU temperature unavailable." }
            else if !SamplingCatalog.isSupportedChip(chip) { notice = "Limited sensor support on this chip." }
            else { notice = nil }
            let snapshot = Snapshot(
                date: sensorDate,
                chip: chip,
                sensors: sensors,
                cpuTemperature: cpuMean,
                cpuPeak: cpuPeak,
                gpuTemperature: gpuMean,
                batteryTemperature: batteryTemp,
                fanRPM: fanRPM,
                fanCount: fanCount,
                fanMinimum: fanMin,
                fanMaximum: fanMax,
                gpuUsage: validGPU,
                charging: charging,
                systemPowerWatts: powerWatts,
                memoryPressure: memPressure,
                memory: memStats,
                cpuCores: topology.logical,
                performanceCores: topology.performance,
                efficiencyCores: topology.efficiency,
                cpuFrequencyGHz: clockGHz,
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
            cpuPeak: cpuPeak,
            gpuMean: gpuMean,
            batteryTemp: batteryTemp,
            fanRPM: fanRPM,
            fanCount: fanCount,
            fanMin: fanMin,
            fanMax: fanMax,
            validGPU: validGPU,
            charging: charging,
            powerWatts: powerWatts,
            memPressure: memPressure,
            memStats: memStats,
            clockGHz: clockGHz,
            cpuTrend: cpuTrend,
            thermalState: thermalState,
            counters: collection.counters,
            completeCoverage: collection.complete,
            awakeUptime: awakeUptime,
            continuousUptime: continuousUptime
        )
    }

    // MARK: Hardware SMC & Fan Handling

    private func resetFanCache() {
        staticFanLoaded = false
        fanProbeAttempts = 0
        cachedFanCount = .nan
        cachedFanMin = .nan
        cachedFanMax = .nan
    }

    private func readValidSensorsWithReconnect() -> [SensorReading] {
        let wasOpen = hardware.isSMCOpen
        if !wasOpen {
            _ = hardware.openSMC()
            resetFanCache()
        }
        var sensors = readValidCatalog()
        if wasOpen && sensors.isEmpty {
            hardware.closeSMC()
            resetFanCache()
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
            let roundedCount = Int(count.rounded())
            cachedFanCount = Double(roundedCount)
            if roundedCount > 0 {
                let minKeys = roundedCount == 1 ? ["F0Mn"] : ["F0Mn", "F1Mn"]
                let maxKeys = roundedCount == 1 ? ["F0Mx"] : ["F0Mx", "F1Mx"]
                let mins = minKeys.map(hardware.readSMC)
                    .filter { $0.isFinite && $0 >= 0 && $0 <= 20000 }
                let maxs = maxKeys.map(hardware.readSMC)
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
        guard hardware.isSMCOpen else { return [] }
        if staticFanLoaded && cachedFanCount == 0 { return [] }
        if staticFanLoaded && cachedFanCount == 1 {
            return [hardware.readSMC("F0Ac")]
        }
        return ["F0Ac", "F1Ac"].map(hardware.readSMC)
    }

    // MARK: Process Collection & Identity Cache

    private func readProcesses(includeSystemFallback: Bool) -> (counters: [ProcessCounter]?, complete: Bool) {
        seenIdentities.removeAll(keepingCapacity: true)
        let native = nativeProcesses()
        guard includeSystemFallback else {
            if native != nil {
                swap(&identities, &seenIdentities)
            }
            return (native, false)
        }
        var nativePIDs = Set<Int32>()
        if let native {
            nativePIDs.reserveCapacity(native.count)
            for item in native { nativePIDs.insert(item.pid) }
        }
        let fallback = systemProcesses(excluding: nativePIDs)
        guard native != nil || fallback != nil else { return (nil, false) }
        if native != nil && fallback != nil {
            swap(&identities, &seenIdentities)
        } else if native != nil {
            for (k, v) in identities where seenIdentities[k] == nil {
                if case .ps = k { seenIdentities[k] = v }
            }
            swap(&identities, &seenIdentities)
        } else {
            for (k, v) in identities where seenIdentities[k] == nil {
                if case .native = k { seenIdentities[k] = v }
            }
            swap(&identities, &seenIdentities)
        }
        return ((native ?? []) + (fallback ?? []), native != nil && fallback != nil)
    }

    /// Exec and script titles keep the PID and birth time, so a new image tag forces a fresh lookup.
    private func resolveIdentity(_ key: ProcessKey, pid: Int32, imageTag: UInt64 = 0) -> ProcessIdentity {
        if let known = identities[key] ?? seenIdentities[key], known.imageTag == imageTag {
            seenIdentities[key] = known
            return known
        }
        let path = hardware.readProcessPath(pid: pid)
        let parts = path.split(separator: "/")
        let rawName = pid == 0 ? "kernel_task" : parts.last.map(String.init) ?? "Process \(pid)"
        let appIndex = path.hasPrefix("/") ? parts.firstIndex(where: { $0.count > 4 && $0.hasSuffix(".app") }) : nil
        let rawApp = pid == 0 ? "kernel_task" : (appIndex.map { String(parts[$0].dropLast(4)) } ?? rawName)
        let sanitizedName = SamplingCatalog.sanitizeName(rawName)
        let sanitizedApp = SamplingCatalog.sanitizeName(rawApp)
        let appPath = appIndex.map { "/" + parts[...$0].joined(separator: "/") }
        let execPath = path.isEmpty ? nil : path
        let isSystem = SamplingCatalog.isSystemDaemon(executable: path, pid: pid)
        let directMatch: AgentMatch?
        if pid > 1 && !isSystem {
            let lowerName = sanitizedName.lowercased()
            let isSharedRuntime = lowerName == "node" || lowerName == "bun"
                || lowerName == "deno" || lowerName.hasPrefix("python")
            let title = (isSharedRuntime && !path.isEmpty) ? hardware.readProcessTitle(pid: pid) : ""
            directMatch = AgentCatalog.match(
                name: sanitizedName,
                app: sanitizedApp,
                executablePath: execPath,
                applicationPath: appPath,
                title: title
            )
        } else {
            directMatch = nil
        }
        let resolved = ProcessIdentity(
            name: sanitizedName,
            app: sanitizedApp,
            applicationPath: appPath,
            executablePath: execPath,
            isSystem: isSystem,
            directAgentMatch: directMatch,
            imageTag: imageTag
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
            let key = ProcessKey.native(pid: entry.pid, birthNS: entry.birthNS)
            let known = resolveIdentity(key, pid: entry.pid, imageTag: entry.imageTag)
            return ProcessCounter(
                identity: key,
                pid: entry.pid,
                name: known.name,
                app: known.app,
                cpuNS: entry.cpuNS,
                systemCPUNS: entry.systemCPUNS,
                gpuNS: entry.gpuNS,
                wakeups: entry.wakeups,
                pageins: entry.pageins,
                bornUptime: Double(entry.birthNS) / 1_000_000_000,
                applicationPath: known.applicationPath,
                isSystem: known.isSystem,
                ppid: entry.ppid,
                bsdBirth: entry.bsdBirth,
                memoryBytes: entry.memoryBytes,
                diskBytes: entry.diskBytes,
                diskReadBytes: entry.diskReadBytes,
                diskWriteBytes: entry.diskWriteBytes,
                executablePath: known.executablePath,
                isOwnUser: entry.isOwnUser,
                isStopped: entry.isStopped,
                hasGPUClient: entry.hasGPUClient,
                directAgentMatch: known.directAgentMatch
            )
        }
    }

    private func systemProcesses(excluding nativePIDs: Set<Int32>) -> [ProcessCounter]? {
        guard var output = hardware.readPSFallbackOutput() else { return nil }
        return output.withUTF8 { bytes in
            var results: [ProcessCounter] = []
            results.reserveCapacity(256)
            let count = bytes.count
            guard let base = bytes.baseAddress else { return results }
            var cursor = 0

            @inline(__always)
            func isASCIIWhitespace(_ b: UInt8) -> Bool {
                b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0B || b == 0x0C
            }

            while cursor < count {
                let lineStart = cursor
                while cursor < count && bytes[cursor] != 0x0A {
                    cursor += 1
                }
                let lineEnd = cursor
                if cursor < count { cursor += 1 } // skip '\n'

                var p = lineStart
                while p < lineEnd && isASCIIWhitespace(bytes[p]) { p += 1 }
                if p >= lineEnd { continue }

                // Field 0: PID (fast ASCII digit scan so native PIDs skip the rest of the line immediately)
                let pidStart = p
                var pidVal: Int64 = 0
                var pidValid = true
                while p < lineEnd && !isASCIIWhitespace(bytes[p]) {
                    let b = bytes[p]
                    if b >= 0x30 && b <= 0x39 {
                        pidVal = pidVal * 10 + Int64(b - 0x30)
                        if pidVal > Int64(Int32.max) { pidValid = false; break }
                    } else {
                        pidValid = false
                        break
                    }
                    p += 1
                }
                let pidEnd = p
                guard pidValid, pidEnd > pidStart else { continue }
                let pid = Int32(pidVal)
                if nativePIDs.contains(pid) { continue }

                // Field 1: CPU time
                while p < lineEnd && isASCIIWhitespace(bytes[p]) { p += 1 }
                let timeStart = p
                while p < lineEnd && !isASCIIWhitespace(bytes[p]) { p += 1 }
                let timeEnd = p
                guard timeEnd > timeStart else { continue }

                // Fields 2..6: lstart (5 tokens, and no extra 8th token)
                var f2Start = 0, f2End = 0
                var f3Start = 0, f3End = 0
                var f4Start = 0, f4End = 0
                var f5Start = 0, f5End = 0
                var f6Start = 0, f6End = 0
                var fieldIdx = 2
                var tooMany = false
                while fieldIdx <= 7 {
                    while p < lineEnd && isASCIIWhitespace(bytes[p]) { p += 1 }
                    if p >= lineEnd { break }
                    if fieldIdx == 7 { tooMany = true; break }
                    let s = p
                    while p < lineEnd && !isASCIIWhitespace(bytes[p]) { p += 1 }
                    switch fieldIdx {
                    case 2: f2Start = s; f2End = p
                    case 3: f3Start = s; f3End = p
                    case 4: f4Start = s; f4End = p
                    case 5: f5Start = s; f5End = p
                    default: f6Start = s; f6End = p
                    }
                    fieldIdx += 1
                }
                guard fieldIdx == 7, !tooMany else { continue }

                let timeSlice = UnsafeBufferPointer(start: base + timeStart, count: timeEnd - timeStart)
                guard let cpuNS = SamplingCatalog.cpuTimeUTF8(timeSlice) else { continue }

                // Build "ps:<pid>:<f2> <f3> <f4> <f5> <f6>" directly in one buffer allocation.
                var canonicalPIDStart = pidStart
                while canonicalPIDStart + 1 < pidEnd && bytes[canonicalPIDStart] == 0x30 {
                    canonicalPIDStart += 1
                }
                let pidDigitsLen = pidEnd - canonicalPIDStart
                let l2 = f2End - f2Start
                let l3 = f3End - f3Start
                let l4 = f4End - f4Start
                let l5 = f5End - f5Start
                let l6 = f6End - f6Start
                let totalLen = 3 + pidDigitsLen + 1 + l2 + 1 + l3 + 1 + l4 + 1 + l5 + 1 + l6
                let rawKey = String(unsafeUninitializedCapacity: totalLen) { out in
                    var w = 0
                    out[w] = 0x70; w += 1 // 'p'
                    out[w] = 0x73; w += 1 // 's'
                    out[w] = 0x3A; w += 1 // ':'
                    for k in 0..<pidDigitsLen { out[w] = bytes[canonicalPIDStart + k]; w += 1 }
                    out[w] = 0x3A; w += 1 // ':'
                    for k in 0..<l2 { out[w] = bytes[f2Start + k]; w += 1 }
                    out[w] = 0x20; w += 1
                    for k in 0..<l3 { out[w] = bytes[f3Start + k]; w += 1 }
                    out[w] = 0x20; w += 1
                    for k in 0..<l4 { out[w] = bytes[f4Start + k]; w += 1 }
                    out[w] = 0x20; w += 1
                    for k in 0..<l5 { out[w] = bytes[f5Start + k]; w += 1 }
                    out[w] = 0x20; w += 1
                    for k in 0..<l6 { out[w] = bytes[f6Start + k]; w += 1 }
                    return w
                }
                let key = ProcessKey.ps(rawKey)
                let known = resolveIdentity(key, pid: pid)
                results.append(ProcessCounter(
                    identity: key,
                    pid: pid,
                    name: known.name,
                    app: known.app,
                    cpuNS: cpuNS,
                    systemCPUNS: 0,
                    gpuNS: 0,
                    wakeups: 0,
                    pageins: 0,
                    bornUptime: nil,
                    applicationPath: known.applicationPath,
                    isSystem: known.isSystem,
                    ppid: -1,
                    bsdBirth: 0,
                    memoryBytes: 0,
                    diskBytes: 0,
                    diskReadBytes: 0,
                    diskWriteBytes: 0,
                    executablePath: known.executablePath,
                    isOwnUser: false,
                    isStopped: false,
                    hasGPUClient: false,
                    directAgentMatch: known.directAgentMatch
                ))
            }
            return results
        }
    }

    // MARK: Rolling Accumulation & Attribution

    static let memoryLeaderLimit = 8

    /// Ranks process-tree groups by summed physical footprint. Groups with no readable footprint are dropped.
    static func rankMemoryLeaders(
        bytes: [String: UInt64],
        counts: [String: Int],
        allSystem: [String: Bool]
    ) -> [MemoryLeader] {
        var top: [MemoryLeader] = []
        top.reserveCapacity(memoryLeaderLimit + 1)
        for (name, total) in bytes where total > 0 {
            let candidate = MemoryLeader(
                name: name,
                memoryMB: (Double(total) / 1_048_576 * 10).rounded() / 10,
                processCount: counts[name] ?? 0,
                isSystem: allSystem[name] ?? false
            )
            var idx = top.count
            while idx > 0 {
                let prev = top[idx - 1]
                let better = candidate.memoryMB != prev.memoryMB
                    ? candidate.memoryMB > prev.memoryMB
                    : candidate.name < prev.name
                if !better { break }
                idx -= 1
            }
            if idx < memoryLeaderLimit {
                top.insert(candidate, at: idx)
                if top.count > memoryLeaderLimit {
                    top.removeLast()
                }
            }
        }
        return top
    }

    private static func addSat(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? UInt64.max : sum
    }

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
        agentBurnSeconds.removeAll()
    }

    private func resolveTreeOwner(
        for counter: ProcessCounter,
        byPID: [Int32: ProcessCounter],
        visited: inout [Int32]
    ) -> (app: String, applicationPath: String?) {
        if let appPath = counter.applicationPath {
            return (counter.app, appPath)
        }
        if counter.isSystem || counter.pid <= 1 {
            return (counter.app, nil)
        }
        visited.removeAll(keepingCapacity: true)
        visited.append(counter.pid)
        var currentPID = counter.ppid
        for _ in 0..<16 {
            guard currentPID > 1, !visited.contains(currentPID),
                  let parent = byPID[currentPID] else { break }
            visited.append(currentPID)
            if let appPath = parent.applicationPath {
                return (parent.app, appPath)
            }
            currentPID = parent.ppid
        }
        return (counter.app, nil)
    }

    /// Walks ppid upward and stops at the nearest matched AI agent root so CLI agents running inside
    /// a terminal or IDE are attributed separately alongside all of their spawned child workers.
    private func resolveAgentOwner(
        for counter: ProcessCounter,
        byPID: [Int32: ProcessCounter],
        visited: inout [Int32]
    ) -> (match: AgentMatch, root: ProcessCounter, applicationPath: String?)? {
        guard !counter.isSystem, counter.pid > 1 else { return nil }
        visited.removeAll(keepingCapacity: true)
        visited.append(counter.pid)
        if let direct = counter.directAgentMatch {
            // If an ancestor shares the exact same agent identity, walk up to its shallowest root.
            var root = counter
            var currentPID = counter.ppid
            for _ in 0..<16 {
                guard currentPID > 1, !visited.contains(currentPID),
                      let parent = byPID[currentPID] else { break }
                visited.append(currentPID)
                if let parentMatch = parent.directAgentMatch, parentMatch.id == direct.id {
                    root = parent
                    currentPID = parent.ppid
                } else {
                    break
                }
            }
            return (direct, root, root.applicationPath ?? counter.applicationPath)
        }

        var currentPID = counter.ppid
        for _ in 0..<16 {
            guard currentPID > 1, !visited.contains(currentPID),
                  let parent = byPID[currentPID] else { break }
            visited.append(currentPID)
            if let match = parent.directAgentMatch {
                var root = parent
                var upPID = parent.ppid
                for _ in 0..<8 {
                    guard upPID > 1, !visited.contains(upPID),
                          let higher = byPID[upPID] else { break }
                    visited.append(upPID)
                    if let higherMatch = higher.directAgentMatch, higherMatch.id == match.id {
                        root = higher
                        upPID = higher.ppid
                    } else {
                        break
                    }
                }
                return (match, root, root.applicationPath ?? parent.applicationPath)
            }
            currentPID = parent.ppid
        }
        return nil
    }

    private func accumulateObservation(
        date: Date,
        sensors: [SensorReading],
        cpuMean: Double?,
        cpuPeak: Double?,
        gpuMean: Double?,
        batteryTemp: Double?,
        fanRPM: Double?,
        fanCount: Int?,
        fanMin: Double?,
        fanMax: Double?,
        validGPU: Double?,
        charging: Bool?,
        powerWatts: Double?,
        memPressure: MemoryPressure,
        memStats: MemoryStats,
        clockGHz: Double?,
        cpuTrend: Double?,
        thermalState: ThermalPressure,
        counters: [ProcessCounter]?,
        completeCoverage: Bool,
        awakeUptime: Double,
        continuousUptime: Double
    ) -> SampleObservation {
        var current: [ProcessKey: ProcessCounter] = [:]
        var uniqueCounters: [ProcessCounter] = []
        var byPID: [Int32: ProcessCounter] = [:]
        if let counters {
            var seenPIDs = Set<Int32>()
            seenPIDs.reserveCapacity(counters.count)
            current.reserveCapacity(counters.count)
            byPID.reserveCapacity(counters.count)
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
        var agentByPID: [Int32: AgentMatch] = [:]
        var agentRootByPID: [Int32: ProcessCounter] = [:]
        var agentMatchesByID: [String: AgentMatch] = [:]
        var agentPathByID: [String: Set<String>] = [:]
        var agentRootsByID: [String: [Int32: ProcessCounter]] = [:]
        if !uniqueCounters.isEmpty {
            treeAppByPID.reserveCapacity(uniqueCounters.count)
            var visited: [Int32] = []
            visited.reserveCapacity(24)
            for counter in uniqueCounters {
                let resolved = resolveTreeOwner(for: counter, byPID: byPID, visited: &visited)
                treeAppByPID[counter.pid] = resolved.app
                if let path = resolved.applicationPath {
                    treePathByApp[resolved.app, default: []].insert(path)
                }
                if let agent = resolveAgentOwner(for: counter, byPID: byPID, visited: &visited) {
                    agentByPID[counter.pid] = agent.match
                    agentRootByPID[counter.pid] = agent.root
                    agentMatchesByID[agent.match.id] = agent.match
                    agentRootsByID[agent.match.id, default: [:]][agent.root.pid] = agent.root
                    if let path = agent.applicationPath {
                        agentPathByID[agent.match.id, default: []].insert(path)
                    }
                }
            }
        }

        if counters != nil {
            let finiteClocks = awakeUptime.isFinite && continuousUptime.isFinite
            if finiteClocks, let prevAwake = previousAwake, let prevCont = previousContinuous {
                let awakeElapsed = awakeUptime - prevAwake
                let continuousElapsed = continuousUptime - prevCont
                let clockSkewed = !awakeElapsed.isFinite || !continuousElapsed.isFinite
                    || awakeElapsed < 0 || continuousElapsed < 0
                    || abs(continuousElapsed - awakeElapsed) > 1.0
                if !clockSkewed && continuousElapsed >= 0.5 && continuousElapsed <= 25 && awakeElapsed >= 0.5 {
                    var cpuSeconds: [String: Double] = [:]
                    var treeCPUSeconds: [String: Double] = [:]
                    var agentCPUSeconds: [String: Double] = [:]
                    var rows: [ActiveProcessRow] = []
                    var nextProcessBurn: [ProcessKey: Double] = [:]
                    var appNowCPU: [String: Double] = [:]
                    var treeNowCPU: [String: Double] = [:]
                    var agentNowCPU: [String: Double] = [:]

                    for counter in uniqueCounters {
                        let seconds: Double
                        let sysSeconds: Double
                        let gpuSeconds: Double
                        let wakeupsPerSec: Double
                        let pageinsPerSec: Double
                        let diskMBPerSec: Double
                        let diskReadMBPerSec: Double
                        let diskWriteMBPerSec: Double
                        if let old = previous[counter.identity] {
                            guard counter.cpuNS >= old.cpuNS else { continue }
                            seconds = Double(counter.cpuNS - old.cpuNS) / 1_000_000_000
                            let sysDelta = counter.systemCPUNS >= old.systemCPUNS ? counter.systemCPUNS - old.systemCPUNS : 0
                            sysSeconds = Double(sysDelta) / 1_000_000_000
                            let gpuDelta = counter.gpuNS >= old.gpuNS ? counter.gpuNS - old.gpuNS : 0
                            gpuSeconds = Double(gpuDelta) / 1_000_000_000
                            let wkDelta = counter.wakeups >= old.wakeups ? counter.wakeups - old.wakeups : 0
                            wakeupsPerSec = Double(wkDelta) / awakeElapsed
                            let pgDelta = counter.pageins >= old.pageins ? counter.pageins - old.pageins : 0
                            pageinsPerSec = Double(pgDelta) / awakeElapsed
                            let diskDelta = counter.diskBytes >= old.diskBytes ? counter.diskBytes - old.diskBytes : 0
                            diskMBPerSec = (Double(diskDelta) / 1_048_576.0) / awakeElapsed
                            let readDelta = counter.diskReadBytes >= old.diskReadBytes ? counter.diskReadBytes - old.diskReadBytes : 0
                            diskReadMBPerSec = (Double(readDelta) / 1_048_576.0) / awakeElapsed
                            let writeDelta = counter.diskWriteBytes >= old.diskWriteBytes ? counter.diskWriteBytes - old.diskWriteBytes : 0
                            diskWriteMBPerSec = (Double(writeDelta) / 1_048_576.0) / awakeElapsed
                        } else if let birth = counter.bornUptime, birth.isFinite, birth >= prevAwake, birth <= awakeUptime {
                            seconds = Double(counter.cpuNS) / 1_000_000_000
                            sysSeconds = Double(counter.systemCPUNS) / 1_000_000_000
                            gpuSeconds = Double(counter.gpuNS) / 1_000_000_000
                            wakeupsPerSec = Double(counter.wakeups) / awakeElapsed
                            pageinsPerSec = Double(counter.pageins) / awakeElapsed
                            diskMBPerSec = (Double(counter.diskBytes) / 1_048_576.0) / awakeElapsed
                            diskReadMBPerSec = (Double(counter.diskReadBytes) / 1_048_576.0) / awakeElapsed
                            diskWriteMBPerSec = (Double(counter.diskWriteBytes) / 1_048_576.0) / awakeElapsed
                        } else {
                            continue
                        }
                        let cpu = seconds / awakeElapsed * 100
                        let sysCPU = min(cpu, sysSeconds / awakeElapsed * 100)
                        let gpuPct = min(1000.0, max(0.0, gpuSeconds / awakeElapsed * 100))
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

                        guard cpu >= Self.activeCPUThreshold || gpuPct >= 0.5 || counter.isStopped else { continue }

                        let treeOwner = treeAppByPID[counter.pid] ?? counter.app
                        if seconds > 0 {
                            cpuSeconds[counter.app, default: 0] += seconds
                            treeCPUSeconds[treeOwner, default: 0] += seconds
                            if let agent = agentByPID[counter.pid] {
                                agentCPUSeconds[agent.id, default: 0] += seconds
                            }
                        }
                        appNowCPU[counter.app, default: 0] += cpu
                        treeNowCPU[treeOwner, default: 0] += cpu
                        if let agent = agentByPID[counter.pid] {
                            agentNowCPU[agent.id, default: 0] += cpu
                        }

                        let memMB = Int((Double(counter.memoryBytes) / 1_048_576.0).rounded())
                        let roundedDisk = (diskMBPerSec * 10).rounded() / 10
                        let roundedRead = (diskReadMBPerSec * 10).rounded() / 10
                        let roundedWrite = (diskWriteMBPerSec * 10).rounded() / 10
                        let roundedGPU = (gpuPct * 10).rounded() / 10
                        let roundedSys = (sysCPU * 10).rounded() / 10
                        let roundedWk = wakeupsPerSec.isFinite ? wakeupsPerSec.rounded() : 0
                        let roundedPg = pageinsPerSec.isFinite ? (pageinsPerSec * 10).rounded() / 10 : 0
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
                                gpuPercent: roundedGPU,
                                hasGPUClient: counter.hasGPUClient,
                                systemCPUPercent: roundedSys,
                                wakeupsPerSec: roundedWk,
                                pageinsPerSec: roundedPg,
                                diskReadMBPerSec: roundedRead,
                                diskWriteMBPerSec: roundedWrite,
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

                    var nextAgentBurn: [String: Double] = [:]
                    for (agentID, cpu) in agentNowCPU {
                        if cpu >= Self.burnCPUThreshold {
                            nextAgentBurn[agentID] = (agentBurnSeconds[agentID] ?? 0) + awakeElapsed
                        } else if cpu >= 15.0, let prior = agentBurnSeconds[agentID] {
                            nextAgentBurn[agentID] = prior
                        }
                    }
                    agentBurnSeconds = nextAgentBurn

                    intervals.append(ProcessInterval(
                        seconds: awakeElapsed,
                        cpuSeconds: cpuSeconds,
                        treeCPUSeconds: treeCPUSeconds,
                        agentCPUSeconds: agentCPUSeconds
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
                    agentBurnSeconds.removeAll()
                    previous = current
                    previousAwake = awakeUptime
                    previousContinuous = continuousUptime
                    lastProcessRows.removeAll()
                    lastSampleSeconds = 0
                } else {
                    // Sub-0.5s burst refresh: preserve baseline while syncing live liveness and paused state.
                    var existingPIDs = Set<Int32>()
                    lastProcessRows = lastProcessRows.compactMap { row in
                        guard let live = byPID[row.reading.pid],
                              row.control.bsdBirth == 0 || live.bsdBirth == row.control.bsdBirth else {
                            return nil
                        }
                        existingPIDs.insert(row.reading.pid)
                        var updated = row
                        if live.isStopped && updated.reading.isOrphaned {
                            let r = updated.reading
                            updated.reading = ProcessReading(
                                pid: r.pid,
                                name: r.name,
                                app: r.app,
                                cpu: r.cpu,
                                treeApp: r.treeApp,
                                memoryMB: r.memoryMB,
                                diskMBPerSec: r.diskMBPerSec,
                                burnSeconds: r.burnSeconds,
                                gpuPercent: r.gpuPercent,
                                hasGPUClient: r.hasGPUClient,
                                systemCPUPercent: r.systemCPUPercent,
                                wakeupsPerSec: r.wakeupsPerSec,
                                pageinsPerSec: r.pageinsPerSec,
                                diskReadMBPerSec: r.diskReadMBPerSec,
                                diskWriteMBPerSec: r.diskWriteMBPerSec,
                                isOrphaned: false
                            )
                        }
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
                processBurnSeconds.removeAll()
                appBurnSeconds.removeAll()
                treeBurnSeconds.removeAll()
                agentBurnSeconds.removeAll()
                previous = current
                previousAwake = finiteClocks ? awakeUptime : nil
                previousContinuous = finiteClocks ? continuousUptime : nil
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
        var appDiskReadRate: [String: Double] = [:]
        var appDiskWriteRate: [String: Double] = [:]
        var appGPUPercent: [String: Double] = [:]
        var appSysCPU: [String: Double] = [:]
        var appWakeups: [String: Double] = [:]
        var appPageins: [String: Double] = [:]
        var appPrimaryRow: [String: ActiveProcessRow] = [:]

        var treeCPU: [String: Double] = [:]
        var treeAverage: [String: Double] = [:]
        var treeCounts: [String: Int] = [:]
        var treeMemoryBytes: [String: UInt64] = [:]
        var treeAllSystem: [String: Bool] = [:]
        var treeDiskRate: [String: Double] = [:]
        var treeDiskReadRate: [String: Double] = [:]
        var treeDiskWriteRate: [String: Double] = [:]
        var treeGPUPercent: [String: Double] = [:]
        var treeSysCPU: [String: Double] = [:]
        var treeWakeups: [String: Double] = [:]
        var treePageins: [String: Double] = [:]
        var treePrimaryRow: [String: ActiveProcessRow] = [:]

        var agentCPU: [String: Double] = [:]
        var agentAverage: [String: Double] = [:]
        var agentCounts: [String: Int] = [:]
        var agentMemoryBytes: [String: UInt64] = [:]
        var agentDiskRate: [String: Double] = [:]
        var agentGPUPercent: [String: Double] = [:]
        var agentWakeups: [String: Double] = [:]
        var agentOrphaned: [String: Bool] = [:]
        var agentWorkerScore: [String: [String: Double]] = [:]
        var agentRootCPU: [String: [Int32: Double]] = [:]

        var activeByPID: [Int32: ProcessReading] = [:]
        activeByPID.reserveCapacity(activeRows.count)
        var pidControls: [Int32: ProcessControl] = [:]
        pidControls.reserveCapacity(activeRows.count)
        var nonSystemSeen: Set<String> = []
        var systemSeen: Set<String> = []

        for active in activeRows {
            let row = active.reading
            activeByPID[row.pid] = row
            pidControls[row.pid] = active.control
            appCPU[row.app, default: 0] += row.cpu
            appDiskRate[row.app, default: 0] += row.diskMBPerSec
            appDiskReadRate[row.app, default: 0] += row.diskReadMBPerSec
            appDiskWriteRate[row.app, default: 0] += row.diskWriteMBPerSec
            appGPUPercent[row.app, default: 0] += row.gpuPercent
            appSysCPU[row.app, default: 0] += row.systemCPUPercent
            appWakeups[row.app, default: 0] += row.wakeupsPerSec
            appPageins[row.app, default: 0] += row.pageinsPerSec
            if let existing = appPrimaryRow[row.app] {
                if row.cpu + row.gpuPercent > existing.reading.cpu + existing.reading.gpuPercent {
                    appPrimaryRow[row.app] = active
                }
            } else {
                appPrimaryRow[row.app] = active
            }
            let owner = row.treeApp ?? row.app
            treeCPU[owner, default: 0] += row.cpu
            treeDiskRate[owner, default: 0] += row.diskMBPerSec
            treeDiskReadRate[owner, default: 0] += row.diskReadMBPerSec
            treeDiskWriteRate[owner, default: 0] += row.diskWriteMBPerSec
            treeGPUPercent[owner, default: 0] += row.gpuPercent
            treeSysCPU[owner, default: 0] += row.systemCPUPercent
            treeWakeups[owner, default: 0] += row.wakeupsPerSec
            treePageins[owner, default: 0] += row.pageinsPerSec
            if let existing = treePrimaryRow[owner] {
                if row.cpu + row.gpuPercent > existing.reading.cpu + existing.reading.gpuPercent {
                    treePrimaryRow[owner] = active
                }
            } else {
                treePrimaryRow[owner] = active
            }
            if let agent = agentByPID[row.pid] {
                agentCPU[agent.id, default: 0] += row.cpu
                agentDiskRate[agent.id, default: 0] += row.diskMBPerSec
                agentGPUPercent[agent.id, default: 0] += row.gpuPercent
                agentWakeups[agent.id, default: 0] += row.wakeupsPerSec
                if row.isOrphaned { agentOrphaned[agent.id] = true }
                if let root = agentRootByPID[row.pid] {
                    agentRootCPU[agent.id, default: [:]][root.pid, default: 0] += row.cpu
                    if row.pid != root.pid {
                        agentWorkerScore[agent.id, default: [:]][row.name, default: 0] += max(0.1, row.cpu + row.gpuPercent)
                    }
                }
            }
        }

        var appFallbackCounter: [String: ProcessCounter] = [:]
        var treeFallbackCounter: [String: ProcessCounter] = [:]
        for counter in uniqueCounters {
            appCounts[counter.app, default: 0] += 1
            appMemoryBytes[counter.app] = Self.addSat(appMemoryBytes[counter.app] ?? 0, counter.memoryBytes)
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
            treeMemoryBytes[owner] = Self.addSat(treeMemoryBytes[owner] ?? 0, counter.memoryBytes)
            treeAllSystem[owner] = (treeAllSystem[owner] ?? true) && counter.isSystem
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
            if let agent = agentByPID[counter.pid] {
                agentCounts[agent.id, default: 0] += 1
                agentMemoryBytes[agent.id] = Self.addSat(agentMemoryBytes[agent.id] ?? 0, counter.memoryBytes)
                if let root = agentRootByPID[counter.pid], counter.pid != root.pid, counter.memoryBytes >= 20 * 1_048_576 {
                    agentWorkerScore[agent.id, default: [:]][counter.name, default: 0] += 0.05
                }
            }
        }

        var activeAppNames = systemSeen.union(nonSystemSeen)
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
                    appAverage[app, default: 0] += seconds
                }
                for (owner, seconds) in interval.treeCPUSeconds {
                    treeAverage[owner, default: 0] += seconds
                }
                for (agentID, seconds) in interval.agentCPUSeconds {
                    agentAverage[agentID, default: 0] += seconds
                }
            }
            let pctScale = 100.0 / evidenceSeconds
            for key in appAverage.keys { appAverage[key]! *= pctScale }
            for key in treeAverage.keys { treeAverage[key]! *= pctScale }
            for key in agentAverage.keys { agentAverage[key]! *= pctScale }
        }

        func buildGroup(
            cpuMap: [String: Double],
            avgMap: [String: Double],
            counts: [String: Int],
            pathsMap: [String: Set<String>],
            memBytes: [String: UInt64],
            diskMap: [String: Double],
            diskReadMap: [String: Double],
            diskWriteMap: [String: Double],
            gpuMap: [String: Double],
            sysCPUMap: [String: Double],
            wakeupsMap: [String: Double],
            pageinsMap: [String: Double],
            burnMap: [String: Double],
            primaryRows: [String: ActiveProcessRow],
            fallbackCounters: [String: ProcessCounter]
        ) -> ([Contributor], [String: ContributorControl]) {
            var list: [Contributor] = []
            var controls: [String: ContributorControl] = [:]
            for app in Set(cpuMap.keys).union(avgMap.keys) {
                let cpu = cpuMap[app] ?? 0
                let avg = avgMap[app] ?? 0
                let gpu = ((gpuMap[app] ?? 0) * 10).rounded() / 10
                let primary = primaryRows[app]
                let fallback = fallbackCounters[app]
                let stopped = primary?.control.isStopped ?? fallback?.isStopped ?? false
                guard cpu >= Self.activeCPUThreshold || avg >= Self.activeCPUThreshold || gpu >= 0.5 || stopped else {
                    continue
                }
                let paths = Array(pathsMap[app] ?? []).sorted()
                let memMB = Int((Double(memBytes[app] ?? 0) / 1_048_576.0).rounded())
                let disk = ((diskMap[app] ?? 0) * 10).rounded() / 10
                let diskRead = ((diskReadMap[app] ?? 0) * 10).rounded() / 10
                let diskWrite = ((diskWriteMap[app] ?? 0) * 10).rounded() / 10
                let sysCPU = ((sysCPUMap[app] ?? 0) * 10).rounded() / 10
                let wakeups = (wakeupsMap[app] ?? 0).rounded()
                let pageins = ((pageinsMap[app] ?? 0) * 10).rounded() / 10
                let item = Contributor(
                    id: app,
                    name: app,
                    cpu: cpu,
                    averageCPU: avg,
                    processCount: counts[app] ?? 0,
                    memoryMB: memMB,
                    diskMBPerSec: disk,
                    burnSeconds: (burnMap[app] ?? 0).rounded(),
                    gpuPercent: gpu,
                    systemCPUPercent: sysCPU,
                    wakeupsPerSec: wakeups,
                    pageinsPerSec: pageins,
                    diskReadMBPerSec: diskRead,
                    diskWriteMBPerSec: diskWrite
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
                if $0.averageCPU != $1.averageCPU { return $0.averageCPU > $1.averageCPU }
                if $0.cpu != $1.cpu { return $0.cpu > $1.cpu }
                if $0.gpuPercent != $1.gpuPercent { return $0.gpuPercent > $1.gpuPercent }
                if $0.memoryMB != $1.memoryMB { return $0.memoryMB > $1.memoryMB }
                return $0.name < $1.name
            }
            return (list, controls)
        }

        let (contributors, appControls) = buildGroup(
            cpuMap: appCPU, avgMap: appAverage, counts: appCounts, pathsMap: appPaths,
            memBytes: appMemoryBytes, diskMap: appDiskRate, diskReadMap: appDiskReadRate,
            diskWriteMap: appDiskWriteRate, gpuMap: appGPUPercent, sysCPUMap: appSysCPU,
            wakeupsMap: appWakeups, pageinsMap: appPageins, burnMap: appBurnSeconds,
            primaryRows: appPrimaryRow, fallbackCounters: appFallbackCounter
        )
        let (treeContributors, treeControls) = buildGroup(
            cpuMap: treeCPU, avgMap: treeAverage, counts: treeCounts, pathsMap: treePathByApp,
            memBytes: treeMemoryBytes, diskMap: treeDiskRate, diskReadMap: treeDiskReadRate,
            diskWriteMap: treeDiskWriteRate, gpuMap: treeGPUPercent, sysCPUMap: treeSysCPU,
            wakeupsMap: treeWakeups, pageinsMap: treePageins, burnMap: treeBurnSeconds,
            primaryRows: treePrimaryRow, fallbackCounters: treeFallbackCounter
        )

        // Build export-safe subsystem & top-helper workload breakdowns for top non-system contributors.
        let topWorkloadIDs = Set(
            contributors.prefix(8).map(\.id) + treeContributors.prefix(8).map(\.id)
        )
        var countersByOwner: [String: [ProcessCounter]] = [:]
        for counter in uniqueCounters {
            if topWorkloadIDs.contains(counter.app) {
                countersByOwner[counter.app, default: []].append(counter)
            }
            let owner = treeAppByPID[counter.pid] ?? counter.app
            if owner != counter.app, topWorkloadIDs.contains(owner) {
                countersByOwner[owner, default: []].append(counter)
            }
        }
        var workloads: [String: ContributorWorkload] = [:]
        for (owner, members) in countersByOwner where !members.isEmpty {
            let ownerLower = owner.lowercased()
            var bucketCount: [SubsystemRole: Int] = [:]
            var bucketCPU: [SubsystemRole: Double] = [:]
            var bucketGPU: [SubsystemRole: Double] = [:]
            var bucketMem: [SubsystemRole: UInt64] = [:]
            var bucketWakeups: [SubsystemRole: Double] = [:]
            var bucketDiskWrite: [SubsystemRole: Double] = [:]
            var helpers: [WorkloadHelperSample] = []

            for member in members {
                let live = activeByPID[member.pid]
                let cpu = live?.cpu ?? 0
                let gpu = live?.gpuPercent ?? 0
                let wk = live?.wakeupsPerSec ?? 0
                let dw = live?.diskWriteMBPerSec ?? 0
                let hasGPU = member.hasGPUClient || (live?.hasGPUClient ?? false)
                let role = SubsystemRole.classify(
                    processName: member.name,
                    ownerLower: ownerLower,
                    hasGPUClient: hasGPU,
                    gpuPercent: gpu
                )
                bucketCount[role, default: 0] += 1
                bucketCPU[role, default: 0] += cpu
                bucketGPU[role, default: 0] += gpu
                bucketMem[role] = Self.addSat(bucketMem[role] ?? 0, member.memoryBytes)
                bucketWakeups[role, default: 0] += wk
                bucketDiskWrite[role, default: 0] += dw
                let memMB = Int((Double(member.memoryBytes) / 1_048_576.0).rounded())
                if cpu >= 0.5 || gpu >= 0.5 || hasGPU || memMB >= 128 {
                    helpers.append(WorkloadHelperSample(
                        pid: member.pid,
                        name: member.name,
                        role: role,
                        cpu: (cpu * 10).rounded() / 10,
                        gpuPercent: (gpu * 10).rounded() / 10,
                        memoryMB: memMB,
                        wakeupsPerSec: wk.rounded(),
                        hasGPUClient: hasGPU
                    ))
                }
            }

            let subsystems: [WorkloadSubsystem] = bucketCount.keys.map { role in
                WorkloadSubsystem(
                    role: role,
                    processCount: bucketCount[role] ?? 0,
                    cpu: ((bucketCPU[role] ?? 0) * 10).rounded() / 10,
                    gpuPercent: ((bucketGPU[role] ?? 0) * 10).rounded() / 10,
                    memoryMB: Int((Double(bucketMem[role] ?? 0) / 1_048_576.0).rounded()),
                    wakeupsPerSec: (bucketWakeups[role] ?? 0).rounded(),
                    diskWriteMBPerSec: ((bucketDiskWrite[role] ?? 0) * 10).rounded() / 10
                )
            }.sorted { lhs, rhs in
                let lhsScore = lhs.cpu + lhs.gpuPercent * 2.0
                let rhsScore = rhs.cpu + rhs.gpuPercent * 2.0
                if lhsScore != rhsScore { return lhsScore > rhsScore }
                if lhs.memoryMB != rhs.memoryMB { return lhs.memoryMB > rhs.memoryMB }
                return lhs.role.rawValue < rhs.role.rawValue
            }

            let topHelpers = helpers.sorted { lhs, rhs in
                let lhsScore = lhs.cpu + lhs.gpuPercent * 2.0 + (lhs.hasGPUClient ? 5.0 : 0.0)
                let rhsScore = rhs.cpu + rhs.gpuPercent * 2.0 + (rhs.hasGPUClient ? 5.0 : 0.0)
                if lhsScore != rhsScore { return lhsScore > rhsScore }
                if lhs.memoryMB != rhs.memoryMB { return lhs.memoryMB > rhs.memoryMB }
                return lhs.pid < rhs.pid
            }.prefix(4)

            workloads[owner] = ContributorWorkload(
                subsystems: subsystems,
                topHelpers: Array(topHelpers)
            )
        }

        var agents: [AgentContributor] = []
        var agentControls: [String: ContributorControl] = [:]
        for (agentID, match) in agentMatchesByID {
            let count = agentCounts[agentID] ?? 0
            guard count > 0 else { continue }
            let cpu = agentCPU[agentID] ?? 0
            let avg = agentAverage[agentID] ?? 0
            let memMB = Int((Double(agentMemoryBytes[agentID] ?? 0) / 1_048_576.0).rounded())
            let disk = ((agentDiskRate[agentID] ?? 0) * 10).rounded() / 10
            let rootsMap = agentRootsByID[agentID] ?? [:]
            let rootList = Array(rootsMap.values)
            let rootScores = agentRootCPU[agentID] ?? [:]
            let primaryRoot = rootList.max { lhs, rhs in
                if lhs.isOwnUser != rhs.isOwnUser { return !lhs.isOwnUser && rhs.isOwnUser }
                let lhsCPU = rootScores[lhs.pid] ?? 0
                let rhsCPU = rootScores[rhs.pid] ?? 0
                if lhsCPU != rhsCPU { return lhsCPU < rhsCPU }
                if lhs.isStopped != rhs.isStopped { return !lhs.isStopped && rhs.isStopped }
                if lhs.memoryBytes != rhs.memoryBytes { return lhs.memoryBytes < rhs.memoryBytes }
                return lhs.pid > rhs.pid
            }
            let anyStopped = !rootList.isEmpty && rootList.allSatisfy(\.isStopped)
            let ownUser = rootList.contains(where: \.isOwnUser)
            let sortedWorkers = (agentWorkerScore[agentID] ?? [:])
                .sorted { lhs, rhs in
                    lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
                }
                .prefix(4)
                .map { SamplingCatalog.sanitizeName($0.key) }
            let paths = Array(agentPathByID[agentID] ?? []).sorted()

            agents.append(AgentContributor(
                id: agentID,
                name: match.name,
                kind: match.kind,
                cpu: cpu,
                averageCPU: avg,
                processCount: count,
                workerNames: sortedWorkers,
                memoryMB: memMB,
                diskMBPerSec: disk,
                burnSeconds: (agentBurnSeconds[agentID] ?? 0).rounded(),
                gpuPercent: ((agentGPUPercent[agentID] ?? 0) * 10).rounded() / 10,
                wakeupsPerSec: (agentWakeups[agentID] ?? 0).rounded(),
                isOrphaned: agentOrphaned[agentID] ?? false
            ))
            agentControls[agentID] = ContributorControl(
                applicationPaths: paths,
                isSystem: false,
                isOrphaned: agentOrphaned[agentID] ?? false,
                primaryPID: primaryRoot?.pid,
                primaryBSDBirth: primaryRoot?.bsdBirth ?? 0,
                rootPIDs: rootList.map(\.pid).sorted(),
                executablePath: primaryRoot?.executablePath,
                isOwnUser: ownUser,
                isStopped: anyStopped
            )
        }
        agents.sort { lhs, rhs in
            if lhs.averageCPU != rhs.averageCPU { return lhs.averageCPU > rhs.averageCPU }
            if lhs.cpu != rhs.cpu { return lhs.cpu > rhs.cpu }
            if lhs.memoryMB != rhs.memoryMB { return lhs.memoryMB > rhs.memoryMB }
            return lhs.name < rhs.name
        }

        let sortedProcesses = activeRows.sorted { lhs, rhs in
            if lhs.control.isStopped != rhs.control.isStopped && (lhs.reading.cpu < 1 && rhs.reading.cpu < 1) {
                return lhs.control.isStopped
            }
            if lhs.reading.cpu != rhs.reading.cpu { return lhs.reading.cpu > rhs.reading.cpu }
            if lhs.reading.gpuPercent != rhs.reading.gpuPercent { return lhs.reading.gpuPercent > rhs.reading.gpuPercent }
            return lhs.reading.pid < rhs.reading.pid
        }.prefix(12).map(\.reading)

        let orphanedReadings: [ProcessReading] = activeRows.compactMap { row in
            row.reading.isOrphaned ? row.reading : nil
        }
        let orphaned = orphanedReadings.sorted { lhs, rhs in
            if lhs.burnSeconds != rhs.burnSeconds { return lhs.burnSeconds > rhs.burnSeconds }
            if lhs.cpu != rhs.cpu { return lhs.cpu > rhs.cpu }
            return lhs.pid < rhs.pid
        }

        // Rank app groups by summed footprint over ALL processes, so idle memory holders still appear.
        let memoryLeaders = Self.rankMemoryLeaders(
            bytes: treeMemoryBytes, counts: treeCounts, allSystem: treeAllSystem
        )

        let notice: String?
        if cpuMean == nil { notice = "CPU temperature unavailable." }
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
            batteryTemperature: batteryTemp,
            fanRPM: fanRPM,
            fanCount: fanCount,
            fanMinimum: fanMin,
            fanMaximum: fanMax,
            gpuUsage: validGPU,
            charging: charging,
            systemPowerWatts: powerWatts,
            memoryPressure: memPressure,
            memory: memStats,
            memoryLeaders: memoryLeaders,
            cpuCores: topology.logical,
            performanceCores: topology.performance,
            efficiencyCores: topology.efficiency,
            cpuFrequencyGHz: clockGHz,
            cpuTrendPerMinute: cpuTrend,
            thermalState: thermalState,
            contributors: contributors,
            treeContributors: treeContributors,
            agents: agents,
            workloads: workloads,
            processes: Array(sortedProcesses),
            orphanedProcesses: Array(orphaned.prefix(5)),
            observedProcesses: counters == nil ? 0 : uniqueCounters.count,
            sampleSeconds: sampleSeconds,
            evidenceSeconds: evidenceSeconds,
            explanation: SamplingCatalog.explain(
                contributors,
                evidenceSeconds: evidenceSeconds,
                gpuUsage: validGPU,
                charging: charging == true,
                processesAvailable: counters != nil,
                completeCoverage: completeCoverage
            ),
            notice: notice
        )
        let controlIndex = ControlIndex(
            byApp: appControls,
            byTreeApp: treeControls,
            byAgent: agentControls,
            byPID: pidControls
        )
        return SampleObservation(snapshot: snapshot, controls: controlIndex)
    }
}
