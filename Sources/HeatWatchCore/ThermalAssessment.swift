import Foundation

/// Temperature bands provide context; only macOS thermal pressure produces warnings.
public enum HeatStatus: String, CaseIterable, Equatable, Sendable {
    case ok = "OK"
    case warm = "Warm"
    case hot = "Hot"
    case warning = "Warning"
    case critical = "Critical"
    case unavailable = "Unavailable"

    public static let warmThreshold = 50.0
    public static let hotThreshold = 80.0

    public static func evaluate(cpuTemperature: Double?, thermalState: ThermalPressure) -> HeatStatus {
        switch thermalState {
        case .critical: return .critical
        case .warm, .high: return .warning
        case .normal: break
        case .unknown: return .unavailable
        }
        guard let cpuTemperature = ThermalAssessment.validTemperature(cpuTemperature) else { return .unavailable }
        if cpuTemperature < warmThreshold { return .ok }
        if cpuTemperature < hotThreshold { return .warm }
        return .hot
    }

    public var guidance: String {
        switch self {
        case .ok: return "CPU is cool. Heat pressure is normal."
        case .warm: return "CPU is warm, as in active work. Heat pressure is normal."
        case .hot: return "CPU is hot. Heat pressure is normal. If it stays hot, check likely contributors."
        case .warning: return "Heat pressure is elevated. Reduce heavy tasks and keep vents clear."
        case .critical: return "Heat pressure is critical. Pause heavy tasks and keep vents clear."
        case .unavailable: return "CPU temperature or heat pressure is unavailable."
        }
    }
}

public enum BudgetLevel: String, Codable, Equatable, Sendable {
    case full
    case reduced
    case cooldown
    case stop
    case unknown
}

/// Deterministic thermal and compute budget recommendation for scripts and coding agents.
public struct ThermalBudget: Codable, Equatable, Sendable {
    public let level: BudgetLevel
    public let action: String
    public let concurrencyFactor: Double
    public let recommendedWorkers: Int?
    public let exitCode: Int32
    public let reason: String

    public init(
        level: BudgetLevel,
        action: String,
        concurrencyFactor: Double,
        recommendedWorkers: Int?,
        exitCode: Int32,
        reason: String
    ) {
        self.level = level
        self.action = action
        self.concurrencyFactor = concurrencyFactor
        self.recommendedWorkers = recommendedWorkers
        self.exitCode = exitCode
        self.reason = reason
    }
}

public struct GateResult: Codable, Equatable, Sendable {
    public let allowed: Bool
    public let waitSuggestedSeconds: Int
    public let budget: ThermalBudget
    public let cpuTemperature: Double?
    public let thermalState: ThermalPressure
    public let reason: String

    public init(
        allowed: Bool,
        waitSuggestedSeconds: Int,
        budget: ThermalBudget,
        cpuTemperature: Double?,
        thermalState: ThermalPressure,
        reason: String
    ) {
        self.allowed = allowed
        self.waitSuggestedSeconds = waitSuggestedSeconds
        self.budget = budget
        self.cpuTemperature = cpuTemperature
        self.thermalState = thermalState
        self.reason = reason
    }
}

/// Domain bands giving context; not hardware safety limits.
public struct Band: Identifiable, Equatable, Sendable {
    public enum Tone: Equatable, Sendable { case low, mid, high }
    public let name: String
    public let lower: Double
    public let upper: Double
    public let scenario: String
    public let tone: Tone
    public var id: String { name }

    public init(name: String, lower: Double, upper: Double, scenario: String, tone: Tone) {
        self.name = name
        self.lower = lower
        self.upper = upper
        self.scenario = scenario
        self.tone = tone
    }
}

public struct HeatScale: Equatable, Sendable {
    public let minimum: Double
    public let maximum: Double
    public let unit: String
    public let isTemperature: Bool
    public let bands: [Band]
    public let source: String

    public init(_ minimum: Double, _ maximum: Double, unit: String, isTemperature: Bool = false,
                source: String, _ specs: [(String, Double, String, Band.Tone)]) {
        self.minimum = minimum
        self.maximum = maximum
        self.unit = unit
        self.isTemperature = isTemperature
        self.source = source
        var lower = minimum
        bands = specs.map { name, upper, scenario, tone in
            defer { lower = upper }
            return Band(name: name, lower: lower, upper: upper, scenario: scenario, tone: tone)
        }
    }

    public func band(for value: Double) -> Band {
        guard !bands.isEmpty else {
            return Band(name: "Unavailable", lower: minimum, upper: maximum, scenario: "", tone: .low)
        }
        guard value.isFinite else { return bands[0] }
        return bands.first { value < $0.upper } ?? bands[bands.count - 1]
    }

    public func fraction(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        let span = maximum - minimum
        guard span.isFinite && span > 0 else { return 0 }
        return min(1, max(0, (value - minimum) / max(1, span)))
    }

    public func formatValue(_ value: Double, temperatureUnit: TemperatureUnit = .celsius) -> String {
        if isTemperature {
            return temperatureUnit.format(value, decimals: 0, includeUnit: true)
        }
        guard let intValue = ThermalAssessment.safeInt(value) else { return "—\(unit)" }
        return "\(intValue)\(unit)"
    }

    public func rangeText(_ band: Band, temperatureUnit: TemperatureUnit = .celsius) -> String {
        let safeInt = { (value: Double) -> String in
            ThermalAssessment.safeInt(value).map(String.init) ?? "—"
        }
        let format = { (value: Double) -> String in
            if self.isTemperature {
                return "\(safeInt(temperatureUnit.convert(value))) \(temperatureUnit.label)"
            }
            return "\(safeInt(value))\(self.unit)"
        }
        let plain = { (value: Double) -> String in
            if self.isTemperature {
                return safeInt(temperatureUnit.convert(value))
            }
            return safeInt(value)
        }
        if band.id == bands.first?.id { return "below \(format(band.upper))" }
        if band.id == bands.last?.id { return "above \(format(band.lower))" }
        return "\(plain(band.lower))–\(format(band.upper))"
    }

    public static let cpu = HeatScale(20, 105, unit: " °C", isTemperature: true,
                                      source: "Rough guide, not Apple limits.", [
        ("OK", HeatStatus.warmThreshold, "Idle, light browsing", .low),
        ("Warm", HeatStatus.hotThreshold, "Calls, builds, many tabs", .mid),
        ("Hot", 105, "Games, exports, long compiles", .high)
    ])

    public static let gpu = HeatScale(20, 100, unit: " °C", isTemperature: true,
                                      source: "Rough guide, not Apple limits.", [
        ("Idle", 45, "Desktop, text", .low),
        ("Busy", 70, "Video, external displays", .mid),
        ("Heavy", 100, "Games, 3D, export", .high)
    ])

    public static let battery = HeatScale(15, 55, unit: " °C", isTemperature: true,
                                          source: "Li-ion guide. Apple advises a 10–35 °C room.", [
        ("Cool", 25, "Cool room, light use", .low),
        ("Typical", 40, "Normal use, charging", .mid),
        ("Warm", 55, "Heavy load or hot room. Ages the battery.", .high)
    ])

    public static func fan(minimum: Double?, maximum: Double?) -> HeatScale {
        let validMax = maximum.flatMap { $0.isFinite && $0 >= 1000 && $0 <= 20_000 ? $0 : nil }
        let validMin = minimum.flatMap { $0.isFinite && $0 >= 0 && $0 <= 20_000 ? $0 : nil }
        let top = max(3500, ((validMax ?? 6500) / 100).rounded(.up) * 100)
        let base = min(top * 0.5, max(0, validMin ?? 2200))
        let quietStop = max(1200, ((base + (top - base) * 0.28) / 100).rounded() * 100)
        let activeStop = max(quietStop + 800, ((base + (top - base) * 0.68) / 100).rounded() * 100)
        return HeatScale(0, max(top, activeStop + 500), unit: " rpm",
                         source: validMax != nil ? "Range from the fan sensors." : "Typical Mac range.", [
            ("Quiet", quietStop, "Idle, light work", .low),
            ("Active", activeStop, "Sustained load", .mid),
            ("High", max(top, activeStop + 500), "Heavy cooling", .high)
        ])
    }
}

public enum ContributorViewMode: String, CaseIterable, Hashable, Sendable {
    case apps
    case trees
    case processes
    case agents
}

public enum ContributorSeverity: Equatable, Sendable {
    case system
    case low
    case warm
    case hot
}

public struct ProjectedContributorRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let contributor: Contributor
    public let control: ContributorControl
    public let isSystemSummary: Bool
    public let subtitle: String?
    public let tooltip: String
    public let displayedCPU: Double
    public let barFraction: Double
    public let severity: ContributorSeverity
    public let isEmphasized: Bool
    public let isDimmed: Bool
}

public struct ProjectedContributors: Equatable, Sendable {
    public let rows: [ProjectedContributorRow]
    public let scale: Double
}

public struct ProjectedAgentRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let agent: AgentContributor
    public let control: ContributorControl
    public let subtitle: String?
    public let tooltip: String
    public let displayedCPU: Double
    public let barFraction: Double
    public let severity: ContributorSeverity
    public let isThrottled: Bool
    public let isEmphasized: Bool
    public let isDimmed: Bool
}

/// One row of the process list, with its display rules applied.
public struct ProjectedProcessRow: Identifiable, Equatable, Sendable {
    public let process: ProcessReading
    public let control: ProcessControl
    public let applicationPath: String?
    public let policy: RowActionPolicy
    public let subtitle: String?
    public let tooltip: String
    public let displayedCPU: Double
    public let barFraction: Double
    public let severity: ContributorSeverity
    public let isEmphasized: Bool
    public let isDimmed: Bool

    public var id: String { "pid:\(process.pid)" }
    public var hasActions: Bool { policy.canSignal || control.executablePath != nil }
}

public struct ProjectedAgents: Equatable, Sendable {
    public let rows: [ProjectedAgentRow]
    public let scale: Double
    public let totalCPU: Double
    public let totalMemoryMB: Int
}

/// Deep in-process assessment module owning status, budget, gate, trend slope, and contributor display projection.
public enum ThermalAssessment {
    public static func status(for snapshot: Snapshot) -> HeatStatus {
        HeatStatus.evaluate(cpuTemperature: snapshot.cpuTemperature, thermalState: snapshot.thermalState)
    }

    /// Returns `value` when it lies in the plausible sensor range (10 to 150 °C); otherwise `nil`.
    public static func validTemperature(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 10, value < 150 else { return nil }
        return value
    }

    /// Safe worker count for job flags. The minimum is 1, because job flags reject 0.
    /// The budget can still advise 0 workers when it says stop.
    public static func sustainedWorkers(for snapshot: Snapshot) -> Int {
        let cores = snapshot.cpuCores > 0 ? snapshot.cpuCores : 4
        let pCores = snapshot.performanceCores > 0 ? snapshot.performanceCores : max(1, cores / 2)
        let budgetWorkers = budget(for: snapshot).recommendedWorkers ?? max(1, cores / 2)
        return max(1, min(budgetWorkers, max(2, pCores)))
    }

    public static func budget(for snapshot: Snapshot) -> ThermalBudget {
        let currentStatus = status(for: snapshot)
        let cores = snapshot.cpuCores
        func workers(_ factor: Double) -> Int? {
            guard cores > 0 else { return nil }
            if factor <= 0 { return 0 }
            return max(1, Int((Double(cores) * factor).rounded(.down)))
        }
        let validTemp = validTemperature(snapshot.cpuTemperature)
        let tempText = validTemp.map { String(format: "%.1f°C", $0) } ?? "unavailable"
        let slope = snapshot.cpuTrendPerMinute.flatMap { $0.isFinite ? $0 : nil }
        let slopeNote = slope.flatMap { abs($0) >= 0.8 ? String(format: " (%+.1f°C/min)", $0) : nil } ?? ""
        let validBatt = validTemperature(snapshot.batteryTemperature)
        let hotBatteryCharging = (snapshot.charging == true) && ((validBatt ?? 0) >= 42)
        let highFan: Bool = {
            guard let rpm = snapshot.fanRPM, rpm.isFinite, rpm >= 0,
                  let maxRPM = snapshot.fanMaximum, maxRPM.isFinite, maxRPM > 0 else { return false }
            return rpm / maxRPM >= 0.90
        }()

        switch currentStatus {
        case .critical:
            return ThermalBudget(
                level: .stop,
                action: "stop_and_cool",
                concurrencyFactor: 0.0,
                recommendedWorkers: workers(0.0),
                exitCode: 30,
                reason: "macOS reports critical heat pressure (CPU \(tempText)). Pause heavy tasks to cool."
            )
        case .warning:
            return ThermalBudget(
                level: .cooldown,
                action: "pause_heavy_tasks",
                concurrencyFactor: 0.25,
                recommendedWorkers: workers(0.25),
                exitCode: 20,
                reason: "macOS reports elevated heat pressure (\(snapshot.thermalState.rawValue), CPU \(tempText)). Reduce workload."
            )
        case .unavailable:
            return ThermalBudget(
                level: .unknown,
                action: "check_sensors",
                concurrencyFactor: 0.5,
                recommendedWorkers: workers(0.5),
                exitCode: 40,
                reason: "CPU temperature or heat pressure is unavailable. Proceed conservatively."
            )
        case .hot:
            if (validTemp ?? 0) >= 92 || (slope ?? 0) >= 2.0
                || hotBatteryCharging || snapshot.memoryPressure == .critical {
                var detail = "CPU \(tempText)\(slopeNote)"
                if hotBatteryCharging { detail += ", hot battery while charging" }
                if snapshot.memoryPressure == .critical { detail += ", critical memory pressure" }
                return ThermalBudget(
                    level: .cooldown,
                    action: "pause_heavy_tasks",
                    concurrencyFactor: 0.25,
                    recommendedWorkers: workers(0.25),
                    exitCode: 20,
                    reason: "\(detail). Pause heavy parallel jobs briefly."
                )
            }
            return ThermalBudget(
                level: .reduced,
                action: "limit_parallelism",
                concurrencyFactor: 0.5,
                recommendedWorkers: workers(0.5),
                exitCode: 10,
                reason: "CPU \(tempText)\(slopeNote) is hot. Cut parallel workers in half."
            )
        case .warm:
            if (slope ?? 0) >= 4.0 || hotBatteryCharging || highFan || snapshot.memoryPressure.isElevated {
                var reasons: [String] = ["CPU \(tempText)\(slopeNote)"]
                if (slope ?? 0) >= 4.0 { reasons.append("rising fast") }
                if hotBatteryCharging { reasons.append("battery warm while charging") }
                if highFan { reasons.append("fan near max") }
                if snapshot.memoryPressure.isElevated {
                    reasons.append("memory pressure \(snapshot.memoryPressure.rawValue.lowercased())")
                }
                return ThermalBudget(
                    level: .reduced,
                    action: "limit_parallelism",
                    concurrencyFactor: 0.5,
                    recommendedWorkers: workers(0.5),
                    exitCode: 10,
                    reason: reasons.joined(separator: ", ") + ". Limit concurrent heavy jobs."
                )
            }
            return ThermalBudget(
                level: .full,
                action: "proceed",
                concurrencyFactor: 1.0,
                recommendedWorkers: workers(1.0),
                exitCode: 0,
                reason: "CPU \(tempText)\(slopeNote), macOS pressure normal."
            )
        case .ok:
            if snapshot.memoryPressure == .critical {
                return ThermalBudget(
                    level: .reduced,
                    action: "limit_parallelism",
                    concurrencyFactor: 0.5,
                    recommendedWorkers: workers(0.5),
                    exitCode: 10,
                    reason: "CPU \(tempText) is cool, but macOS memory pressure is critical. Avoid large memory spawns."
                )
            }
            return ThermalBudget(
                level: .full,
                action: "proceed",
                concurrencyFactor: 1.0,
                recommendedWorkers: workers(1.0),
                exitCode: 0,
                reason: "CPU \(tempText)\(slopeNote), macOS pressure normal."
            )
        }
    }

    public static func gate(
        for snapshot: Snapshot,
        maxTempC: Double? = nil,
        allowReduced: Bool = true
    ) -> GateResult {
        let evaluatedBudget = budget(for: snapshot)
        let validCPU = validTemperature(snapshot.cpuTemperature)
        let roundedCPU = validCPU.map { ($0 * 10).rounded() / 10 }
        if evaluatedBudget.level == .stop || evaluatedBudget.level == .cooldown {
            return GateResult(
                allowed: false,
                waitSuggestedSeconds: evaluatedBudget.level == .stop ? 45 : 20,
                budget: evaluatedBudget,
                cpuTemperature: roundedCPU,
                thermalState: snapshot.thermalState,
                reason: evaluatedBudget.reason
            )
        }
        if let ceiling = maxTempC {
            guard ceiling.isFinite && ceiling > 0 else {
                return GateResult(
                    allowed: false,
                    waitSuggestedSeconds: 15,
                    budget: evaluatedBudget,
                    cpuTemperature: roundedCPU,
                    thermalState: snapshot.thermalState,
                    reason: "Invalid max-temp ceiling."
                )
            }
            guard let cpu = validCPU else {
                return GateResult(
                    allowed: false,
                    waitSuggestedSeconds: 15,
                    budget: evaluatedBudget,
                    cpuTemperature: nil,
                    thermalState: snapshot.thermalState,
                    reason: String(format: "CPU temperature is unavailable; cannot verify max-temp %.0f°C.", ceiling)
                )
            }
            if cpu > ceiling {
                return GateResult(
                    allowed: false,
                    waitSuggestedSeconds: cpu - ceiling >= 10 ? 30 : 15,
                    budget: evaluatedBudget,
                    cpuTemperature: roundedCPU,
                    thermalState: snapshot.thermalState,
                    reason: String(format: "CPU %.1f°C exceeds gate limit %.1f°C.", cpu, ceiling)
                )
            }
        }
        if !allowReduced && evaluatedBudget.level == .reduced {
            return GateResult(
                allowed: false,
                waitSuggestedSeconds: 15,
                budget: evaluatedBudget,
                cpuTemperature: roundedCPU,
                thermalState: snapshot.thermalState,
                reason: evaluatedBudget.reason
            )
        }
        return GateResult(
            allowed: true,
            waitSuggestedSeconds: 0,
            budget: evaluatedBudget,
            cpuTemperature: roundedCPU,
            thermalState: snapshot.thermalState,
            reason: evaluatedBudget.reason
        )
    }

    /// Computes linear temperature slope in °C per minute over the recent 60s window.
    public static func trendSlopePerMinute(history: [HistoryPoint], windowSeconds: Double = 60) -> Double? {
        guard windowSeconds.isFinite && windowSeconds > 0,
              let latestDate = history.map(\.date).max() else { return nil }
        let cutoff = latestDate.addingTimeInterval(-windowSeconds)
        var points: [(Double, Double)] = []
        points.reserveCapacity(history.count)
        var minX = Double.infinity
        var maxX = -Double.infinity
        for point in history {
            guard point.date >= cutoff, point.date <= latestDate,
                  let cpu = point.cpu, cpu.isFinite else { continue }
            let x = point.date.timeIntervalSince(cutoff)
            points.append((x, cpu))
            if x < minX { minX = x }
            if x > maxX { maxX = x }
        }
        guard points.count >= 3 else { return nil }
        let span = maxX - minX
        guard span >= 15 else { return nil }
        let n = Double(points.count)
        let meanX = points.reduce(0) { $0 + $1.0 } / n
        let meanY = points.reduce(0) { $0 + $1.1 } / n
        var numerator = 0.0
        var denominator = 0.0
        for (x, y) in points {
            let dx = x - meanX
            numerator += dx * (y - meanY)
            denominator += dx * dx
        }
        guard denominator > 0 else { return nil }
        let perMinute = (numerator / denominator) * 60.0
        guard perMinute.isFinite else { return nil }
        let rounded = (perMinute * 10).rounded() / 10
        return rounded == 0 ? 0 : rounded
    }

    /// Single source of truth for selecting tree-attributed contributors when available.
    public static func preferredContributors(in snapshot: Snapshot) -> [Contributor] {
        snapshot.treeContributors.isEmpty ? snapshot.contributors : snapshot.treeContributors
    }

    public static func normalizedCPU(_ raw: Double, cores: Int, normalize: Bool) -> Double {
        if normalize && cores > 0 {
            return raw / Double(cores)
        }
        return raw
    }

    /// CPU percent that makes a contributor notable.
    public static let notableCPU = 20.0
    /// `heatwatch run` moves work to E-cores at this CPU temperature.
    public static let throttleTemperature = 78.0
    /// `heatwatch run` pauses work at this CPU temperature.
    public static let pauseTemperature = 88.0

    public static func severity(rawCPU: Double, isSystem: Bool, isOrphaned: Bool = false) -> ContributorSeverity {
        if isSystem { return .system }
        if isOrphaned || rawCPU >= 60 { return .hot }
        if rawCPU >= notableCPU { return .warm }
        return .low
    }

    internal static func safeInt(_ value: Double, rounded: Bool = true) -> Int? {
        guard value.isFinite else { return nil }
        let v = rounded ? value.rounded() : value
        guard v >= Double(Int.min) && v < Double(Int.max) else { return nil }
        return Int(v == 0 ? 0.0 : v)
    }

    private static func clampedFraction(_ value: Double, scale: Double) -> Double {
        guard value.isFinite, scale.isFinite, scale > 0 else { return 0 }
        return min(1, max(0, value / scale))
    }

    /// Projects active apps or trees into fixed display rows with macOS system rollup.
    public static func projectContributors(
        from observation: SampleObservation,
        treeMode: Bool,
        normalizeByChip: Bool,
        limit: Int = 5
    ) -> ProjectedContributors {
        guard limit > 0 else { return ProjectedContributors(rows: [], scale: 100) }
        let snapshot = observation.snapshot
        let controls = observation.controls
        let source = treeMode ? preferredContributors(in: snapshot) : snapshot.contributors
        var userItems: [(Contributor, ContributorControl)] = []
        var systemItems: [Contributor] = []
        userItems.reserveCapacity(source.count)
        for item in source {
            let ctrl = controls.contributorControl(for: item.id, treeMode: treeMode)
            if ctrl.isSystem {
                systemItems.append(item)
            } else {
                userItems.append((item, ctrl))
            }
        }

        var combined: [(Contributor, ContributorControl, Bool, String?)] = userItems
            .prefix(max(0, limit - (systemItems.isEmpty ? 0 : 1)))
            .map { item, ctrl in (item, ctrl, false, nil) }

        if !systemItems.isEmpty {
            let totalNow = systemItems.reduce(0) { $0 + ($1.cpu.isFinite ? max(0, $1.cpu) : 0) }
            let totalAvg = systemItems.reduce(0) { $0 + ($1.averageCPU.isFinite ? max(0, $1.averageCPU) : 0) }
            let totalProcs = systemItems.reduce(0) { $0 + $1.processCount }
            let totalMem = systemItems.reduce(0) { $0 + $1.memoryMB }
            let topNames = systemItems.prefix(3).map(\.name).joined(separator: ", ")
            let extra = systemItems.count > 3 ? " +\(systemItems.count - 3)" : ""
            let summaryTooltip = "System services (\(topNames)\(extra)) · Now \(String(format: "%.1f%%", totalNow))"
            let summary = Contributor(
                id: "__macos_system__",
                name: "macOS system",
                cpu: totalNow,
                averageCPU: totalAvg,
                processCount: totalProcs,
                memoryMB: totalMem
            )
            let summaryControl = ContributorControl(isSystem: true)
            combined.append((summary, summaryControl, true, summaryTooltip))
            combined.sort {
                if $0.0.averageCPU != $1.0.averageCPU { return $0.0.averageCPU > $1.0.averageCPU }
                if $0.0.cpu != $1.0.cpu { return $0.0.cpu > $1.0.cpu }
                return $0.0.name < $1.0.name
            }
        }

        let maxEffective = combined.reduce(0.0) { best, entry in
            let v = entry.0.effectiveCPU
            return v.isFinite ? max(best, v) : best
        }
        let rawScale = max(100, maxEffective)
        let cores = snapshot.cpuCores
        let rows = combined.map { item, ctrl, isSummary, customTooltip -> ProjectedContributorRow in
            let subtitle: String?
            let tooltip: String
            if isSummary {
                subtitle = systemItems.first.map { "incl. \($0.name)" }
                tooltip = customTooltip ?? "macOS system services"
            } else {
                if ctrl.isStopped { subtitle = "paused" }
                else if ctrl.isOrphaned { subtitle = "detached" }
                else if item.gpuPercent >= 10, let pct = safeInt(item.gpuPercent) {
                    subtitle = "\(pct)% GPU"
                } else if item.burnSeconds >= 120, let mins = safeInt(item.burnSeconds / 60) {
                    subtitle = "\(max(1, mins))m hot"
                } else {
                    subtitle = nil
                }
                var parts = [
                    String(format: "Now %.1f%% · %.0fs avg %.1f%%", item.cpu, snapshot.evidenceSeconds, item.averageCPU)
                ]
                if item.gpuPercent.isFinite && item.gpuPercent >= 1.0 {
                    parts.append(String(format: "%.0f%% GPU (Metal)", item.gpuPercent))
                }
                if cores > 0 {
                    parts.append(String(format: "%.1f%% of %d-core chip", item.averageCPU / Double(cores), cores))
                }
                if item.memoryMB > 0 { parts.append("\(item.memoryMB) MB RAM") }
                if item.wakeupsPerSec >= 100, let wkups = safeInt(item.wakeupsPerSec) {
                    parts.append("\(wkups) wakeups/s")
                }
                if item.diskMBPerSec.isFinite && item.diskMBPerSec >= 1.0 {
                    parts.append(String(format: "%.1f MB/s disk", item.diskMBPerSec))
                }
                if item.burnSeconds >= 30, let secs = safeInt(item.burnSeconds, rounded: false) {
                    parts.append("sustained \(secs)s")
                }
                parts.append(item.processCount == 0 ? "recently exited"
                             : (item.processCount == 1 ? "1 process" : "\(item.processCount) processes"))
                tooltip = parts.joined(separator: " · ")
            }
            let isDimmed = !isSummary && (item.processCount == 0 || ctrl.isStopped)
            let sev = severity(rawCPU: item.averageCPU, isSystem: isSummary || ctrl.isSystem, isOrphaned: ctrl.isOrphaned)
            let emphasized = !isSummary && !isDimmed && (item.averageCPU >= notableCPU || ctrl.isOrphaned)
            return ProjectedContributorRow(
                id: item.id,
                contributor: item,
                control: ctrl,
                isSystemSummary: isSummary,
                subtitle: subtitle,
                tooltip: tooltip,
                displayedCPU: normalizedCPU(item.averageCPU, cores: cores, normalize: normalizeByChip),
                barFraction: clampedFraction(item.averageCPU, scale: rawScale),
                severity: sev,
                isEmphasized: emphasized,
                isDimmed: isDimmed
            )
        }
        return ProjectedContributors(rows: rows, scale: rawScale)
    }

    /// Projects detected AI agents and local model trees into fixed display rows.
    public static func projectAgents(
        from observation: SampleObservation,
        normalizeByChip: Bool,
        throttledPIDs: Set<Int32> = [],
        limit: Int = 5
    ) -> ProjectedAgents {
        let snapshot = observation.snapshot
        let controls = observation.controls
        let shown = snapshot.agents.prefix(max(0, limit))
        let maxEffective = shown.reduce(0.0) { best, agent in
            let v = agent.effectiveCPU
            return v.isFinite ? max(best, v) : best
        }
        let rawScale = max(100, maxEffective)
        let cores = snapshot.cpuCores

        let rows: [ProjectedAgentRow] = shown.map { agent in
            let ctrl = controls.agentControl(for: agent.id)
            let isThrottled = RowActionPolicy(control: ctrl, throttledPIDs: throttledPIDs).isThrottled
            let subtitle: String? = {
                if ctrl.isStopped { return "paused" }
                if isThrottled { return "E-cores" }
                if agent.isOrphaned { return "detached" }
                if agent.burnSeconds >= 120, let mins = safeInt(agent.burnSeconds / 60) {
                    return "\(max(1, mins))m hot"
                }
                if agent.processCount > 1 {
                    return "\(agent.kind.shortLabel) · \(agent.processCount) procs"
                }
                return agent.kind.shortLabel
            }()

            var parts: [String] = [
                agent.kind.rawValue,
                String(format: "Now %.1f%% · %.0fs avg %.1f%%", agent.cpu, snapshot.evidenceSeconds, agent.averageCPU)
            ]
            if cores > 0 {
                parts.append(String(format: "%.1f%% of %d-core chip", agent.averageCPU / Double(cores), cores))
            }
            if agent.memoryMB > 0 { parts.append("\(agent.memoryMB) MB RAM") }
            if agent.diskMBPerSec.isFinite && agent.diskMBPerSec >= 1.0 {
                parts.append(String(format: "%.1f MB/s disk", agent.diskMBPerSec))
            }
            if agent.burnSeconds >= 30, let secs = safeInt(agent.burnSeconds, rounded: false) {
                parts.append("sustained \(secs)s")
            }
            parts.append(agent.processCount == 1 ? "1 process" : "\(agent.processCount) processes")
            if !agent.workerNames.isEmpty {
                parts.append("workers: \(agent.workerNames.joined(separator: ", "))")
            }
            if isThrottled { parts.append("on E-cores") }
            if ctrl.isStopped { parts.append("paused") }

            let effectiveCPU = agent.effectiveCPU
            let isDimmed = ctrl.isStopped || effectiveCPU < SamplingEngine.activeCPUThreshold
            let sev = severity(rawCPU: effectiveCPU, isSystem: false, isOrphaned: agent.isOrphaned)
            let emphasized = !isDimmed && (agent.averageCPU >= notableCPU || agent.isOrphaned)

            return ProjectedAgentRow(
                id: "agent:\(agent.id)",
                agent: agent,
                control: ctrl,
                subtitle: subtitle,
                tooltip: parts.joined(separator: " · "),
                displayedCPU: normalizedCPU(agent.averageOrLiveCPU, cores: cores, normalize: normalizeByChip),
                barFraction: clampedFraction(agent.averageOrLiveCPU, scale: rawScale),
                severity: sev,
                isThrottled: isThrottled,
                isEmphasized: emphasized,
                isDimmed: isDimmed
            )
        }

        let totalCPU = snapshot.agents.reduce(0.0) { sum, agent in
            let v = agent.averageOrLiveCPU
            return v.isFinite && v > 0 ? sum + v : sum
        }
        let totalMem = snapshot.agents.reduce(0) { $0 + $1.memoryMB }
        return ProjectedAgents(rows: rows, scale: rawScale, totalCPU: totalCPU, totalMemoryMB: totalMem)
    }

    public static func projectProcesses(
        from observation: SampleObservation,
        normalizeByChip: Bool,
        throttledPIDs: Set<Int32> = [],
        limit: Int = 5
    ) -> [ProjectedProcessRow] {
        let snapshot = observation.snapshot
        let shown = snapshot.processes.prefix(max(0, limit))
        let maxCPU = shown.reduce(0.0) { best, proc in
            proc.cpu.isFinite ? max(best, proc.cpu) : best
        }
        let rawScale = max(100, maxCPU)

        return shown.map { process in
            let owner = observation.controls.contributorControl(for: process.app, treeMode: false)
            let own = observation.controls.processControl(for: process.pid)
            let control = ProcessControl(
                ppid: own.ppid,
                bsdBirth: own.bsdBirth,
                executablePath: own.executablePath,
                isOwnUser: own.isOwnUser,
                isStopped: own.isStopped,
                isSystem: own.isSystem || owner.isSystem || process.pid <= 1
            )
            let subtitle: String? = {
                if control.isStopped { return "paused" }
                if process.isOrphaned { return "detached" }
                if let treeApp = process.treeApp, treeApp != process.name { return treeApp }
                return process.name.hasPrefix(process.app) ? nil : process.app
            }()

            var parts = ["PID \(process.pid)", process.treeApp ?? process.app, String(format: "CPU %.1f%%", process.cpu)]
            if process.gpuPercent.isFinite && process.gpuPercent >= 1.0 {
                parts.append(String(format: "GPU %.0f%%", process.gpuPercent))
            }
            if process.memoryMB > 0 { parts.append("\(process.memoryMB) MB RAM") }
            if process.wakeupsPerSec >= 100, let wkups = safeInt(process.wakeupsPerSec) {
                parts.append("\(wkups) wakeups/s")
            }
            if process.diskMBPerSec.isFinite && process.diskMBPerSec >= 1.0 {
                parts.append(String(format: "%.1f MB/s disk", process.diskMBPerSec))
            }
            if process.burnSeconds >= 30, let secs = safeInt(process.burnSeconds, rounded: false) {
                parts.append("sustained \(secs)s")
            }
            if process.isOrphaned { parts.append("detached from parent") }
            if control.isStopped { parts.append("paused") }

            return ProjectedProcessRow(
                process: process,
                control: control,
                applicationPath: owner.primaryApplicationPath,
                policy: RowActionPolicy(control: control.treeControl(pid: process.pid), throttledPIDs: throttledPIDs),
                subtitle: subtitle,
                tooltip: parts.joined(separator: " · "),
                displayedCPU: normalizedCPU(process.cpu, cores: snapshot.cpuCores, normalize: normalizeByChip),
                barFraction: clampedFraction(process.cpu, scale: rawScale),
                severity: severity(rawCPU: process.cpu, isSystem: control.isSystem, isOrphaned: process.isOrphaned),
                isEmphasized: !control.isStopped
                    && ((process.cpu >= notableCPU && !control.isSystem) || process.isOrphaned),
                isDimmed: control.isStopped
            )
        }
    }
}
