import Foundation
import Darwin

/// Canonical monotonic and awake clocks shared across sampling, timers, and CLI timeouts.
public enum MonotonicClock {
    public static func nowSeconds() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }

    public static func awakeSeconds() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }
}

public enum ThermalPressure: String, Codable, CaseIterable, Equatable, Sendable {
    case normal = "Normal"
    case warm = "Warm"
    case high = "High"
    case critical = "Critical"
    case unknown = "Unknown"

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ThermalPressure(rawValue: raw) ?? .unknown
    }

    public init(osThermalState: ProcessInfo.ThermalState) {
        switch osThermalState {
        case .nominal: self = .normal
        case .fair: self = .warm
        case .serious: self = .high
        case .critical: self = .critical
        @unknown default: self = .unknown
        }
    }

    public var isElevated: Bool {
        self == .warm || self == .high || self == .critical
    }
}

public enum MemoryPressure: String, Codable, CaseIterable, Equatable, Sendable {
    case normal = "Normal"
    case warning = "Warning"
    case critical = "Critical"
    case unavailable = "Unavailable"

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MemoryPressure(rawValue: raw) ?? .unavailable
    }

    public init(kernelLevel: Int32) {
        switch kernelLevel {
        case 1: self = .normal
        case 2: self = .warning
        case 4: self = .critical
        default: self = .unavailable
        }
    }

    public var isElevated: Bool {
        self == .warning || self == .critical
    }
}

public struct SensorReading: Codable, Identifiable, Equatable, Sendable {
    public let key: String
    public let name: String
    public let group: String
    public let value: Double
    public var id: String { key }

    public init(key: String, name: String, group: String, value: Double) {
        self.key = key
        self.name = name
        self.group = group
        self.value = value
    }
}

/// Export-safe subsystem role inferred purely from executable basename and IOKit GPU client presence (never argv).
public enum SubsystemRole: String, Codable, CaseIterable, Equatable, Sendable {
    case gpuCompositor = "GPU / Metal"
    case renderer = "Tab Renderers"
    case plugin = "Plugins & Extensions"
    case helper = "Background Helpers"
    case worker = "Child Workers"
    case main = "Main Process"

    public static func classify(
        processName: String,
        ownerName: String,
        hasGPUClient: Bool,
        gpuPercent: Double
    ) -> SubsystemRole {
        classify(
            processName: processName,
            ownerLower: ownerName.lowercased(),
            hasGPUClient: hasGPUClient,
            gpuPercent: gpuPercent
        )
    }

    internal static func classify(
        processName: String,
        ownerLower: String,
        hasGPUClient: Bool,
        gpuPercent: Double
    ) -> SubsystemRole {
        let lower = processName.lowercased()
        let validGPU = gpuPercent.isFinite ? gpuPercent : 0
        if lower.contains("(gpu)") || (hasGPUClient && lower != ownerLower) || (validGPU >= 1.0 && lower.contains("helper")) {
            return .gpuCompositor
        }
        if lower.contains("renderer") || lower.contains("web content") || lower.contains("webcontent") {
            return .renderer
        }
        if lower.contains("plugin") || lower.contains("alerts") || lower.contains("extension") {
            return .plugin
        }
        if lower == ownerLower {
            return hasGPUClient && validGPU >= 10.0 ? .gpuCompositor : .main
        }
        if lower.contains("helper") {
            return .helper
        }
        return .worker
    }
}

/// Export-safe subsystem rollup inside an app or process tree (e.g. Brave GPU helper vs 27 Tab Renderers).
public struct WorkloadSubsystem: Codable, Identifiable, Equatable, Sendable {
    public let role: SubsystemRole
    public let processCount: Int
    public let cpu: Double
    public let gpuPercent: Double
    public let memoryMB: Int
    public let wakeupsPerSec: Double
    public let diskWriteMBPerSec: Double
    public var id: String { role.rawValue }

    public init(
        role: SubsystemRole,
        processCount: Int,
        cpu: Double,
        gpuPercent: Double = 0,
        memoryMB: Int = 0,
        wakeupsPerSec: Double = 0,
        diskWriteMBPerSec: Double = 0
    ) {
        self.role = role
        self.processCount = processCount
        self.cpu = cpu
        self.gpuPercent = gpuPercent
        self.memoryMB = memoryMB
        self.wakeupsPerSec = wakeupsPerSec
        self.diskWriteMBPerSec = diskWriteMBPerSec
    }
}

/// Export-safe top helper process inside a contributor (no paths, args, or birth stamps).
public struct WorkloadHelperSample: Codable, Identifiable, Equatable, Sendable {
    public let pid: Int32
    public let name: String
    public let role: SubsystemRole
    public let cpu: Double
    public let gpuPercent: Double
    public let memoryMB: Int
    public let wakeupsPerSec: Double
    public let hasGPUClient: Bool
    public var id: Int32 { pid }

    public init(
        pid: Int32,
        name: String,
        role: SubsystemRole,
        cpu: Double,
        gpuPercent: Double = 0,
        memoryMB: Int = 0,
        wakeupsPerSec: Double = 0,
        hasGPUClient: Bool = false
    ) {
        self.pid = pid
        self.name = name
        self.role = role
        self.cpu = cpu
        self.gpuPercent = gpuPercent
        self.memoryMB = memoryMB
        self.wakeupsPerSec = wakeupsPerSec
        self.hasGPUClient = hasGPUClient
    }
}

/// Export-safe subsystem and hottest-helper breakdown for one contributor.
public struct ContributorWorkload: Codable, Equatable, Sendable {
    public let subsystems: [WorkloadSubsystem]
    public let topHelpers: [WorkloadHelperSample]

    public init(subsystems: [WorkloadSubsystem], topHelpers: [WorkloadHelperSample]) {
        self.subsystems = subsystems
        self.topHelpers = topHelpers
    }
}

/// CPU load of a contributor. Each rule has one owner here.
public protocol CPULoad {
    var cpu: Double { get }
    var averageCPU: Double { get }
}

extension CPULoad {
    /// The larger of live and average CPU. Use it for thresholds.
    public var effectiveCPU: Double { max(averageCPU, cpu) }
    /// The rolling average, or live CPU before an average exists. Use it for display.
    public var averageOrLiveCPU: Double { averageCPU > 0 ? averageCPU : cpu }
}

/// Export-safe app or tree contributor. Contains no filesystem paths or kernel birth stamps.
public struct Contributor: Codable, Identifiable, Equatable, Sendable, CPULoad {
    public let id: String
    public let name: String
    public let cpu: Double
    public let averageCPU: Double
    public let processCount: Int
    public var memoryMB: Int
    public var diskMBPerSec: Double
    public var burnSeconds: Double
    public var gpuPercent: Double
    public var systemCPUPercent: Double
    public var wakeupsPerSec: Double
    public var pageinsPerSec: Double
    public var diskReadMBPerSec: Double
    public var diskWriteMBPerSec: Double

    public init(
        id: String,
        name: String,
        cpu: Double,
        averageCPU: Double,
        processCount: Int,
        memoryMB: Int = 0,
        diskMBPerSec: Double = 0,
        burnSeconds: Double = 0,
        gpuPercent: Double = 0,
        systemCPUPercent: Double = 0,
        wakeupsPerSec: Double = 0,
        pageinsPerSec: Double = 0,
        diskReadMBPerSec: Double = 0,
        diskWriteMBPerSec: Double = 0
    ) {
        self.id = id
        self.name = name
        self.cpu = cpu
        self.averageCPU = averageCPU
        self.processCount = processCount
        self.memoryMB = memoryMB
        self.diskMBPerSec = diskMBPerSec
        self.burnSeconds = burnSeconds
        self.gpuPercent = gpuPercent
        self.systemCPUPercent = systemCPUPercent
        self.wakeupsPerSec = wakeupsPerSec
        self.pageinsPerSec = pageinsPerSec
        self.diskReadMBPerSec = diskReadMBPerSec
        self.diskWriteMBPerSec = diskWriteMBPerSec
    }
}

/// Export-safe AI agent or local model rollup. Contains no filesystem paths, command arguments, or birth stamps.
public struct AgentContributor: Codable, Identifiable, Equatable, Sendable, CPULoad {
    public let id: String
    public let name: String
    public let kind: AgentKind
    public let cpu: Double
    public let averageCPU: Double
    public let processCount: Int
    public let workerNames: [String]
    public var memoryMB: Int
    public var diskMBPerSec: Double
    public var burnSeconds: Double
    public var gpuPercent: Double
    public var wakeupsPerSec: Double
    public var isOrphaned: Bool

    public init(
        id: String,
        name: String,
        kind: AgentKind,
        cpu: Double,
        averageCPU: Double,
        processCount: Int,
        workerNames: [String] = [],
        memoryMB: Int = 0,
        diskMBPerSec: Double = 0,
        burnSeconds: Double = 0,
        gpuPercent: Double = 0,
        wakeupsPerSec: Double = 0,
        isOrphaned: Bool = false
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.cpu = cpu
        self.averageCPU = averageCPU
        self.processCount = processCount
        self.workerNames = workerNames
        self.memoryMB = memoryMB
        self.diskMBPerSec = diskMBPerSec
        self.burnSeconds = burnSeconds
        self.gpuPercent = gpuPercent
        self.wakeupsPerSec = wakeupsPerSec
        self.isOrphaned = isOrphaned
    }
}

/// Export-safe single process reading. Contains no executable path or kernel birth stamp.
public struct ProcessReading: Codable, Identifiable, Equatable, Sendable {
    public let pid: Int32
    public let name: String
    public let app: String
    public let cpu: Double
    public var treeApp: String?
    public var memoryMB: Int
    public var diskMBPerSec: Double
    public var burnSeconds: Double
    public var gpuPercent: Double
    public var hasGPUClient: Bool
    public var systemCPUPercent: Double
    public var wakeupsPerSec: Double
    public var pageinsPerSec: Double
    public var diskReadMBPerSec: Double
    public var diskWriteMBPerSec: Double
    public var isOrphaned: Bool
    public var id: Int32 { pid }

    public init(
        pid: Int32,
        name: String,
        app: String,
        cpu: Double,
        treeApp: String? = nil,
        memoryMB: Int = 0,
        diskMBPerSec: Double = 0,
        burnSeconds: Double = 0,
        gpuPercent: Double = 0,
        hasGPUClient: Bool = false,
        systemCPUPercent: Double = 0,
        wakeupsPerSec: Double = 0,
        pageinsPerSec: Double = 0,
        diskReadMBPerSec: Double = 0,
        diskWriteMBPerSec: Double = 0,
        isOrphaned: Bool = false
    ) {
        self.pid = pid
        self.name = name
        self.app = app
        self.cpu = cpu
        self.treeApp = treeApp
        self.memoryMB = memoryMB
        self.diskMBPerSec = diskMBPerSec
        self.burnSeconds = burnSeconds
        self.gpuPercent = gpuPercent
        self.hasGPUClient = hasGPUClient
        self.systemCPUPercent = systemCPUPercent
        self.wakeupsPerSec = wakeupsPerSec
        self.pageinsPerSec = pageinsPerSec
        self.diskReadMBPerSec = diskReadMBPerSec
        self.diskWriteMBPerSec = diskWriteMBPerSec
        self.isOrphaned = isOrphaned
    }
}

/// Export-safe point-in-time hardware and process telemetry snapshot.
/// System-wide memory figures. Each nil field means the OS did not report it; never shown as zero.
public struct MemoryStats: Codable, Equatable, Sendable {
    public let physicalBytes: UInt64?
    public let swapUsedBytes: UInt64?
    public let swapTotalBytes: UInt64?
    public let compressedBytes: UInt64?

    public init(
        physicalBytes: UInt64? = nil,
        swapUsedBytes: UInt64? = nil,
        swapTotalBytes: UInt64? = nil,
        compressedBytes: UInt64? = nil
    ) {
        self.physicalBytes = physicalBytes
        self.swapUsedBytes = swapUsedBytes
        self.swapTotalBytes = swapTotalBytes
        self.compressedBytes = compressedBytes
    }

    public static let unavailable = MemoryStats()
}

/// One app group ranked by summed physical footprint across all its processes, active or idle.
public struct MemoryLeader: Codable, Identifiable, Equatable, Sendable {
    public let name: String
    public let memoryMB: Double
    public let processCount: Int
    public let isSystem: Bool
    public var id: String { name }

    public init(name: String, memoryMB: Double, processCount: Int, isSystem: Bool) {
        self.name = name
        self.memoryMB = memoryMB
        self.processCount = processCount
        self.isSystem = isSystem
    }
}

public struct Snapshot: Codable, Equatable, Sendable {
    public let date: Date
    public let chip: String
    public let sensors: [SensorReading]
    public let cpuTemperature: Double?
    public let cpuPeak: Double?
    public let gpuTemperature: Double?
    public let batteryTemperature: Double?
    public let fanRPM: Double?
    public var fanCount: Int?
    public var fanMinimum: Double?
    public var fanMaximum: Double?
    public let gpuUsage: Double?
    public let charging: Bool?
    public var systemPowerWatts: Double?
    public var memoryPressure: MemoryPressure
    public var memory: MemoryStats
    public var memoryLeaders: [MemoryLeader]
    public var cpuCores: Int
    public var performanceCores: Int
    public var efficiencyCores: Int
    /// Mean clock of active CPU cores since the previous sample. Nil means unavailable.
    public var cpuFrequencyGHz: Double?
    public var cpuTrendPerMinute: Double?
    public let thermalState: ThermalPressure
    public let contributors: [Contributor]
    public var treeContributors: [Contributor]
    public var agents: [AgentContributor]
    public var workloads: [String: ContributorWorkload]
    public let processes: [ProcessReading]
    public var orphanedProcesses: [ProcessReading]
    public let observedProcesses: Int
    public let sampleSeconds: Double
    public let evidenceSeconds: Double
    public let explanation: String
    public let notice: String?

    public init(
        date: Date,
        chip: String,
        sensors: [SensorReading],
        cpuTemperature: Double?,
        cpuPeak: Double?,
        gpuTemperature: Double?,
        batteryTemperature: Double?,
        fanRPM: Double?,
        fanCount: Int? = nil,
        fanMinimum: Double? = nil,
        fanMaximum: Double? = nil,
        gpuUsage: Double?,
        charging: Bool?,
        systemPowerWatts: Double? = nil,
        memoryPressure: MemoryPressure = .unavailable,
        memory: MemoryStats = .unavailable,
        memoryLeaders: [MemoryLeader] = [],
        cpuCores: Int = 0,
        performanceCores: Int = 0,
        efficiencyCores: Int = 0,
        cpuFrequencyGHz: Double? = nil,
        cpuTrendPerMinute: Double? = nil,
        thermalState: ThermalPressure,
        contributors: [Contributor],
        treeContributors: [Contributor] = [],
        agents: [AgentContributor] = [],
        workloads: [String: ContributorWorkload] = [:],
        processes: [ProcessReading],
        orphanedProcesses: [ProcessReading] = [],
        observedProcesses: Int,
        sampleSeconds: Double,
        evidenceSeconds: Double,
        explanation: String,
        notice: String?
    ) {
        self.date = date
        self.chip = chip
        self.sensors = sensors
        self.cpuTemperature = cpuTemperature
        self.cpuPeak = cpuPeak
        self.gpuTemperature = gpuTemperature
        self.batteryTemperature = batteryTemperature
        self.fanRPM = fanRPM
        self.fanCount = fanCount
        self.fanMinimum = fanMinimum
        self.fanMaximum = fanMaximum
        self.gpuUsage = gpuUsage
        self.charging = charging
        self.systemPowerWatts = systemPowerWatts
        self.memoryPressure = memoryPressure
        self.memory = memory
        self.memoryLeaders = memoryLeaders
        self.cpuCores = cpuCores
        self.performanceCores = performanceCores
        self.efficiencyCores = efficiencyCores
        self.cpuFrequencyGHz = cpuFrequencyGHz
        self.cpuTrendPerMinute = cpuTrendPerMinute
        self.thermalState = thermalState
        self.contributors = contributors
        self.treeContributors = treeContributors
        self.agents = agents
        self.workloads = workloads
        self.processes = processes
        self.orphanedProcesses = orphanedProcesses
        self.observedProcesses = observedProcesses
        self.sampleSeconds = sampleSeconds
        self.evidenceSeconds = evidenceSeconds
        self.explanation = explanation
        self.notice = notice
    }
}

public struct HistoryContributor: Equatable, Sendable {
    public let name: String
    public let cpu: Double

    public init(name: String, cpu: Double) {
        self.name = name
        self.cpu = cpu
    }
}

public struct HistoryPoint: Identifiable, Encodable, Equatable, Sendable {
    public let date: Date
    public let cpu: Double?
    public let gpu: Double?
    public let powerWatts: Double?
    public let likelyContributors: [HistoryContributor]
    /// UI-only context so chart hover can tie contributors to heat and memory events.
    public let thermalState: ThermalPressure
    public let memoryPressure: MemoryPressure
    public let swapUsedBytes: UInt64?
    public var id: Date { date }

    private enum CodingKeys: String, CodingKey {
        case date, cpu, gpu
    }

    public init(
        date: Date,
        cpu: Double?,
        gpu: Double?,
        powerWatts: Double? = nil,
        likelyContributors: [HistoryContributor] = [],
        thermalState: ThermalPressure = .unknown,
        memoryPressure: MemoryPressure = .unavailable,
        swapUsedBytes: UInt64? = nil
    ) {
        self.date = date
        self.cpu = cpu
        self.gpu = gpu
        self.powerWatts = powerWatts
        self.likelyContributors = likelyContributors
        self.thermalState = thermalState
        self.memoryPressure = memoryPressure
        self.swapUsedBytes = swapUsedBytes
    }
}

// MARK: Local-only, non-Encodable control metadata (sealed off the export seam)

public struct ContributorControl: Equatable, Sendable {
    public let applicationPaths: [String]
    public let isSystem: Bool
    public let isOrphaned: Bool
    public let primaryPID: Int32?
    public let primaryBSDBirth: UInt64
    public let rootPIDs: [Int32]
    public let executablePath: String?
    public let isOwnUser: Bool
    public let isStopped: Bool

    public var singleApplicationPath: String? {
        applicationPaths.count == 1 ? applicationPaths.first : nil
    }

    /// Resolves the primary outer `.app` path even when a tree contributor also touched a child bundle.
    public var primaryApplicationPath: String? {
        if let single = singleApplicationPath { return single }
        guard !applicationPaths.isEmpty else { return nil }
        if let exe = executablePath, let fromExe = SamplingCatalog.applicationPath(for: exe),
           applicationPaths.contains(fromExe) {
            return fromExe
        }
        return applicationPaths.min { $0.count != $1.count ? $0.count < $1.count : $0 < $1 }
    }

    public init(
        applicationPaths: [String] = [],
        isSystem: Bool = false,
        isOrphaned: Bool = false,
        primaryPID: Int32? = nil,
        primaryBSDBirth: UInt64 = 0,
        rootPIDs: [Int32] = [],
        executablePath: String? = nil,
        isOwnUser: Bool = false,
        isStopped: Bool = false
    ) {
        self.applicationPaths = applicationPaths
        self.isSystem = isSystem
        self.isOrphaned = isOrphaned
        self.primaryPID = primaryPID
        self.primaryBSDBirth = primaryBSDBirth
        self.rootPIDs = rootPIDs
        self.executablePath = executablePath
        self.isOwnUser = isOwnUser
        self.isStopped = isStopped
    }
}

public struct ProcessControl: Equatable, Sendable {
    public let ppid: Int32
    public let bsdBirth: UInt64
    public let executablePath: String?
    public let isOwnUser: Bool
    public let isStopped: Bool
    public let isSystem: Bool

    public init(
        ppid: Int32 = -1,
        bsdBirth: UInt64 = 0,
        executablePath: String? = nil,
        isOwnUser: Bool = false,
        isStopped: Bool = false,
        isSystem: Bool = false
    ) {
        self.ppid = ppid
        self.bsdBirth = bsdBirth
        self.executablePath = executablePath
        self.isOwnUser = isOwnUser
        self.isStopped = isStopped
        self.isSystem = isSystem
    }

    /// Row control for the process tree under this one process.
    public func treeControl(pid: Int32) -> ContributorControl {
        ContributorControl(
            isSystem: isSystem,
            primaryPID: pid,
            primaryBSDBirth: bsdBirth,
            rootPIDs: [pid],
            executablePath: executablePath,
            isOwnUser: isOwnUser,
            isStopped: isStopped
        )
    }
}

/// Non-Encodable index of local process paths, bundle paths, and kernel birth stamps.
public struct ControlIndex: Equatable, Sendable {
    public let byApp: [String: ContributorControl]
    public let byTreeApp: [String: ContributorControl]
    public let byAgent: [String: ContributorControl]
    public let byPID: [Int32: ProcessControl]

    public static let empty = ControlIndex(byApp: [:], byTreeApp: [:], byAgent: [:], byPID: [:])

    public init(
        byApp: [String: ContributorControl],
        byTreeApp: [String: ContributorControl],
        byAgent: [String: ContributorControl] = [:],
        byPID: [Int32: ProcessControl]
    ) {
        self.byApp = byApp
        self.byTreeApp = byTreeApp
        self.byAgent = byAgent
        self.byPID = byPID
    }

    public func contributorControl(for id: String, treeMode: Bool) -> ContributorControl {
        let map = treeMode && !byTreeApp.isEmpty ? byTreeApp : byApp
        return map[id] ?? byApp[id] ?? ContributorControl()
    }

    public func agentControl(for id: String) -> ContributorControl {
        byAgent[id] ?? ContributorControl()
    }

    public func processControl(for pid: Int32) -> ProcessControl {
        byPID[pid] ?? ProcessControl()
    }
}

/// Paired export-safe Snapshot and non-Encodable ControlIndex produced by SamplingEngine.
public struct SampleObservation: Equatable, Sendable {
    public let snapshot: Snapshot
    public let controls: ControlIndex

    public init(snapshot: Snapshot, controls: ControlIndex = .empty) {
        self.snapshot = snapshot
        self.controls = controls
    }

    /// Preferred contributors with their controls, in snapshot order.
    public var controlledContributors: [(contributor: Contributor, control: ContributorControl)] {
        let useTrees = !snapshot.treeContributors.isEmpty
        return ThermalAssessment.preferredContributors(in: snapshot).map {
            ($0, controls.contributorControl(for: $0.id, treeMode: useTrees))
        }
    }
}

extension Snapshot {
    /// CPU averages need about this many seconds of samples.
    static let warmUpSeconds = 14.5

    public var isWarmingUp: Bool { !(evidenceSeconds >= Self.warmUpSeconds) }
}

// MARK: Shared pure preference value types

public enum TemperatureUnit: String, CaseIterable, Equatable, Sendable {
    case celsius
    case fahrenheit

    public var label: String {
        switch self {
        case .celsius: return "°C"
        case .fahrenheit: return "°F"
        }
    }

    public func convert(_ celsius: Double) -> Double {
        switch self {
        case .celsius: return celsius
        case .fahrenheit: return celsius * 9.0 / 5.0 + 32.0
        }
    }

    public func format(_ celsius: Double, decimals: Int = 1, includeUnit: Bool = false) -> String {
        let suffix = includeUnit ? label : "°"
        guard celsius.isFinite else { return "—\(suffix)" }
        let value = convert(celsius)
        guard value.isFinite else { return "—\(suffix)" }
        let precision = max(0, min(6, decimals))
        if precision == 0 {
            let rounded = value.rounded()
            guard rounded >= Double(Int.min) && rounded < Double(Int.max) else {
                return "—\(suffix)"
            }
            let normalized = rounded == 0 ? 0.0 : rounded
            return "\(Int(normalized))\(suffix)"
        }
        let scale = pow(10.0, Double(precision))
        let normalized = abs(value) * scale < 0.5 ? 0.0 : value
        return String(format: "%.\(precision)f%@", normalized, suffix)
    }

    public func formatSlope(_ celsiusPerMinute: Double) -> String {
        guard celsiusPerMinute.isFinite else { return "—°/m" }
        let delta = self == .celsius ? celsiusPerMinute : celsiusPerMinute * 9.0 / 5.0
        guard delta.isFinite else { return "—°/m" }
        let normalized = abs(delta) < 0.05 ? 0.0 : delta
        return String(format: "%+.1f°/m", normalized)
    }
}

public enum MenuBarStyle: String, CaseIterable, Equatable, Sendable {
    case full
    case compact
    case iconOnly

    public var label: String {
        switch self {
        case .full: return "Full"
        case .compact: return "Compact"
        case .iconOnly: return "Icon"
        }
    }
}

public enum SamplingProfile: String, CaseIterable, Equatable, Sendable {
    case smart
    case balanced
    case fast
    case saver

    public var label: String {
        switch self {
        case .smart: return "Smart"
        case .balanced: return "5s"
        case .fast: return "2s"
        case .saver: return "10s"
        }
    }

    public var description: String {
        switch self {
        case .smart: return "5s when open or warm; 10s when cool and hidden."
        case .balanced: return "5s steady sampling."
        case .fast: return "2s when panel is open; 5s when hidden."
        case .saver: return "10s low-power sampling."
        }
    }

    public func interval(panelVisible: Bool, status: HeatStatus, warmingUp: Bool) -> TimeInterval {
        switch self {
        case .smart:
            if panelVisible || warmingUp { return 5 }
            switch status {
            case .ok: return 10
            default: return 5
            }
        case .balanced:
            return 5
        case .fast:
            return panelVisible ? 2 : 5
        case .saver:
            return panelVisible ? 5 : 10
        }
    }
}
