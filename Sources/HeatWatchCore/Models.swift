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

/// Export-safe app or tree contributor. Contains no filesystem paths or kernel birth stamps.
public struct Contributor: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let cpu: Double
    public let averageCPU: Double
    public let processCount: Int
    public var memoryMB: Int
    public var diskMBPerSec: Double
    public var burnSeconds: Double

    public init(
        id: String,
        name: String,
        cpu: Double,
        averageCPU: Double,
        processCount: Int,
        memoryMB: Int = 0,
        diskMBPerSec: Double = 0,
        burnSeconds: Double = 0
    ) {
        self.id = id
        self.name = name
        self.cpu = cpu
        self.averageCPU = averageCPU
        self.processCount = processCount
        self.memoryMB = memoryMB
        self.diskMBPerSec = diskMBPerSec
        self.burnSeconds = burnSeconds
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
        self.isOrphaned = isOrphaned
    }
}

/// Export-safe point-in-time hardware and process telemetry snapshot.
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
    public var cpuCores: Int
    public var performanceCores: Int
    public var efficiencyCores: Int
    public var cpuTrendPerMinute: Double?
    public let thermalState: ThermalPressure
    public let contributors: [Contributor]
    public var treeContributors: [Contributor]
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
        cpuCores: Int = 0,
        performanceCores: Int = 0,
        efficiencyCores: Int = 0,
        cpuTrendPerMinute: Double? = nil,
        thermalState: ThermalPressure,
        contributors: [Contributor],
        treeContributors: [Contributor] = [],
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
        self.cpuCores = cpuCores
        self.performanceCores = performanceCores
        self.efficiencyCores = efficiencyCores
        self.cpuTrendPerMinute = cpuTrendPerMinute
        self.thermalState = thermalState
        self.contributors = contributors
        self.treeContributors = treeContributors
        self.processes = processes
        self.orphanedProcesses = orphanedProcesses
        self.observedProcesses = observedProcesses
        self.sampleSeconds = sampleSeconds
        self.evidenceSeconds = evidenceSeconds
        self.explanation = explanation
        self.notice = notice
    }
}

public struct HistoryPoint: Identifiable, Encodable, Equatable, Sendable {
    public let date: Date
    public let cpu: Double?
    public let gpu: Double?
    public var id: Date { date }

    public init(date: Date, cpu: Double?, gpu: Double?) {
        self.date = date
        self.cpu = cpu
        self.gpu = gpu
    }
}

// MARK: Local-only, non-Encodable control metadata (sealed off the export seam)

public struct ContributorControl: Equatable, Sendable {
    public let applicationPaths: [String]
    public let isSystem: Bool
    public let isOrphaned: Bool
    public let primaryPID: Int32?
    public let primaryBSDBirth: UInt64
    public let executablePath: String?
    public let isOwnUser: Bool
    public let isStopped: Bool

    public var singleApplicationPath: String? {
        applicationPaths.count == 1 ? applicationPaths.first : nil
    }

    public init(
        applicationPaths: [String] = [],
        isSystem: Bool = false,
        isOrphaned: Bool = false,
        primaryPID: Int32? = nil,
        primaryBSDBirth: UInt64 = 0,
        executablePath: String? = nil,
        isOwnUser: Bool = false,
        isStopped: Bool = false
    ) {
        self.applicationPaths = applicationPaths
        self.isSystem = isSystem
        self.isOrphaned = isOrphaned
        self.primaryPID = primaryPID
        self.primaryBSDBirth = primaryBSDBirth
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
}

/// Non-Encodable index of local process paths, bundle paths, and kernel birth stamps.
public struct ControlIndex: Equatable, Sendable {
    public let byApp: [String: ContributorControl]
    public let byTreeApp: [String: ContributorControl]
    public let byPID: [Int32: ProcessControl]

    public static let empty = ControlIndex(byApp: [:], byTreeApp: [:], byPID: [:])

    public init(
        byApp: [String: ContributorControl],
        byTreeApp: [String: ContributorControl],
        byPID: [Int32: ProcessControl]
    ) {
        self.byApp = byApp
        self.byTreeApp = byTreeApp
        self.byPID = byPID
    }

    public func contributorControl(for id: String, treeMode: Bool) -> ContributorControl {
        let map = treeMode && !byTreeApp.isEmpty ? byTreeApp : byApp
        return map[id] ?? byApp[id] ?? ContributorControl()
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
        let value = convert(celsius)
        let suffix = includeUnit ? label : "°"
        if decimals == 0 {
            return "\(Int(value.rounded()))\(suffix)"
        }
        return String(format: "%.\(decimals)f%@", value, suffix)
    }

    public func formatSlope(_ celsiusPerMinute: Double) -> String {
        let delta = self == .celsius ? celsiusPerMinute : celsiusPerMinute * 9.0 / 5.0
        return String(format: "%+.1f°/m", delta)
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
