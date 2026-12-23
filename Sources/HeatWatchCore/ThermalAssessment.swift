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
        guard let cpuTemperature, cpuTemperature.isFinite,
              cpuTemperature >= 10, cpuTemperature < 150 else { return .unavailable }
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
        bands.first { value < $0.upper } ?? bands[bands.count - 1]
    }

    public func fraction(_ value: Double) -> Double {
        min(1, max(0, (value - minimum) / max(1, maximum - minimum)))
    }

    public func formatValue(_ value: Double, temperatureUnit: TemperatureUnit = .celsius) -> String {
        if isTemperature {
            return temperatureUnit.format(value, decimals: 0, includeUnit: true)
        }
        return "\(Int(value.rounded()))\(unit)"
    }

    public func rangeText(_ band: Band, temperatureUnit: TemperatureUnit = .celsius) -> String {
        let format = { (value: Double) -> String in
            if self.isTemperature {
                return "\(Int(temperatureUnit.convert(value).rounded())) \(temperatureUnit.label)"
            }
            return "\(Int(value))\(self.unit)"
        }
        let plain = { (value: Double) -> String in
            if self.isTemperature {
                return "\(Int(temperatureUnit.convert(value).rounded()))"
            }
            return "\(Int(value))"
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
        let top = max(3500, ((maximum ?? 6500) / 100).rounded(.up) * 100)
        let base = min(top * 0.5, max(0, minimum ?? 2200))
        let quietStop = max(1200, ((base + (top - base) * 0.28) / 100).rounded() * 100)
        let activeStop = max(quietStop + 800, ((base + (top - base) * 0.68) / 100).rounded() * 100)
        return HeatScale(0, max(top, activeStop + 500), unit: " rpm",
                         source: maximum != nil ? "Range from the fan sensors." : "Typical Mac range.", [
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
        let tempText = snapshot.cpuTemperature.map { String(format: "%.1f°C", $0) } ?? "unavailable"
        let slope = snapshot.cpuTrendPerMinute
        let slopeNote = slope.flatMap { abs($0) >= 0.8 ? String(format: " (%+.1f°C/min)", $0) : nil } ?? ""
        let hotBatteryCharging = (snapshot.charging == true) && ((snapshot.batteryTemperature ?? 0) >= 42)
        let highFan: Bool = {
            guard let rpm = snapshot.fanRPM, let maxRPM = snapshot.fanMaximum, maxRPM > 0 else { return false }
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
            if (snapshot.cpuTemperature ?? 0) >= 92 || (slope ?? 0) >= 2.0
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
            if (slope ?? 0) >= 4.0 || hotBatteryCharging || highFan
                || snapshot.memoryPressure == .warning || snapshot.memoryPressure == .critical {
                var reasons: [String] = ["CPU \(tempText)\(slopeNote)"]
                if (slope ?? 0) >= 4.0 { reasons.append("rising fast") }
                if hotBatteryCharging { reasons.append("battery warm while charging") }
                if highFan { reasons.append("fan near max") }
                if snapshot.memoryPressure == .warning || snapshot.memoryPressure == .critical {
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
        let roundedCPU = snapshot.cpuTemperature.map { ($0 * 10).rounded() / 10 }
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
        if let ceiling = maxTempC, ceiling.isFinite {
            guard let cpu = snapshot.cpuTemperature else {
                return GateResult(
                    allowed: false,
                    waitSuggestedSeconds: 15,
                    budget: evaluatedBudget,
                    cpuTemperature: nil,
                    thermalState: snapshot.thermalState,
                    reason: "CPU temperature is unavailable; cannot verify max-temp \(Int(ceiling.rounded()))°C."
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
        guard let latest = history.last else { return nil }
        let cutoff = latest.date.addingTimeInterval(-windowSeconds)
        let points: [(Double, Double)] = history.compactMap { point in
            guard point.date >= cutoff, let cpu = point.cpu, cpu.isFinite else { return nil }
            return (point.date.timeIntervalSince(cutoff), cpu)
        }
        guard points.count >= 3 else { return nil }
        let span = points.last!.0 - points.first!.0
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
        return (perMinute * 10).rounded() / 10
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

    /// Projects active apps or trees into fixed display rows with macOS system rollup.
    public static func projectContributors(
        from observation: SampleObservation,
        treeMode: Bool,
        normalizeByChip: Bool,
        limit: Int = 5
    ) -> ProjectedContributors {
        let snapshot = observation.snapshot
        let controls = observation.controls
        let source = treeMode ? preferredContributors(in: snapshot) : snapshot.contributors
        let userItems = source.filter { !controls.contributorControl(for: $0.id, treeMode: treeMode).isSystem }
        let systemItems = source.filter { controls.contributorControl(for: $0.id, treeMode: treeMode).isSystem }

        var combined: [(Contributor, ContributorControl, Bool, String?)] = userItems
            .prefix(max(0, limit - (systemItems.isEmpty ? 0 : 1)))
            .map { item in
                let ctrl = controls.contributorControl(for: item.id, treeMode: treeMode)
                return (item, ctrl, false, nil)
            }

        if !systemItems.isEmpty {
            let totalNow = systemItems.reduce(0) { $0 + $1.cpu }
            let totalAvg = systemItems.reduce(0) { $0 + $1.averageCPU }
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
                $0.0.averageCPU == $1.0.averageCPU ? $0.0.cpu > $1.0.cpu : $0.0.averageCPU > $1.0.averageCPU
            }
        }

        let rawScale = max(100, combined.map { $0.0.effectiveCPU }.max() ?? 0)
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
                else if item.gpuPercent >= 10 {
                    subtitle = "\(Int(item.gpuPercent.rounded()))% GPU"
                } else if item.burnSeconds >= 120 {
                    subtitle = "\(max(1, Int((item.burnSeconds / 60).rounded())))m hot"
                } else {
                    subtitle = nil
                }
                var parts = [
                    String(format: "Now %.1f%% · %.0fs avg %.1f%%", item.cpu, snapshot.evidenceSeconds, item.averageCPU)
                ]
                if item.gpuPercent >= 1.0 {
                    parts.append(String(format: "%.0f%% GPU (Metal)", item.gpuPercent))
                }
                if cores > 0 {
                    parts.append(String(format: "%.1f%% of %d-core chip", item.averageCPU / Double(cores), cores))
                }
                if item.memoryMB > 0 { parts.append("\(item.memoryMB) MB RAM") }
                if item.wakeupsPerSec >= 100 { parts.append("\(Int(item.wakeupsPerSec.rounded())) wakeups/s") }
                if item.diskMBPerSec >= 1.0 { parts.append(String(format: "%.1f MB/s disk", item.diskMBPerSec)) }
                if item.burnSeconds >= 30 { parts.append("sustained \(Int(item.burnSeconds))s") }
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
                barFraction: item.averageCPU / rawScale,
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
        let shown = Array(snapshot.agents.prefix(limit))
        let rawScale = max(100, shown.map { $0.effectiveCPU }.max() ?? 0)
        let cores = snapshot.cpuCores

        let rows: [ProjectedAgentRow] = shown.map { agent in
            let ctrl = controls.agentControl(for: agent.id)
            let isThrottled = RowActionPolicy(control: ctrl, throttledPIDs: throttledPIDs).isThrottled
            let subtitle: String? = {
                if ctrl.isStopped { return "paused" }
                if isThrottled { return "E-cores" }
                if agent.isOrphaned { return "detached" }
                if agent.burnSeconds >= 120 {
                    return "\(max(1, Int((agent.burnSeconds / 60).rounded())))m hot"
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
            if agent.diskMBPerSec >= 1.0 { parts.append(String(format: "%.1f MB/s disk", agent.diskMBPerSec)) }
            if agent.burnSeconds >= 30 { parts.append("sustained \(Int(agent.burnSeconds))s") }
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
                barFraction: agent.averageOrLiveCPU / rawScale,
                severity: sev,
                isThrottled: isThrottled,
                isEmphasized: emphasized,
                isDimmed: isDimmed
            )
        }

        let totalCPU = snapshot.agents.reduce(0) { $0 + $1.averageOrLiveCPU }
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
        let shown = snapshot.processes.prefix(limit)
        let rawScale = max(100, shown.map(\.cpu).max() ?? 0)

        return shown.map { process in
            let owner = observation.controls.contributorControl(for: process.app, treeMode: false)
            let own = observation.controls.processControl(for: process.pid)
            let control = ProcessControl(
                ppid: own.ppid,
                bsdBirth: own.bsdBirth,
                executablePath: own.executablePath,
                isOwnUser: own.isOwnUser,
                isStopped: own.isStopped,
                isSystem: own.isSystem || owner.isSystem || process.pid == 0
            )
            let subtitle: String? = {
                if control.isStopped { return "paused" }
                if process.isOrphaned { return "detached" }
                if let treeApp = process.treeApp, treeApp != process.name { return treeApp }
                return process.name.hasPrefix(process.app) ? nil : process.app
            }()

            var parts = ["PID \(process.pid)", process.treeApp ?? process.app, String(format: "CPU %.1f%%", process.cpu)]
            if process.gpuPercent >= 1.0 { parts.append(String(format: "GPU %.0f%%", process.gpuPercent)) }
            if process.memoryMB > 0 { parts.append("\(process.memoryMB) MB RAM") }
            if process.wakeupsPerSec >= 100 { parts.append("\(Int(process.wakeupsPerSec.rounded())) wakeups/s") }
            if process.diskMBPerSec >= 1.0 { parts.append(String(format: "%.1f MB/s disk", process.diskMBPerSec)) }
            if process.burnSeconds >= 30 { parts.append("sustained \(Int(process.burnSeconds))s") }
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
                barFraction: process.cpu / rawScale,
                severity: severity(rawCPU: process.cpu, isSystem: control.isSystem, isOrphaned: process.isOrphaned),
                isEmphasized: !control.isStopped
                    && ((process.cpu >= notableCPU && !control.isSystem) || process.isOrphaned),
                isDimmed: control.isStopped
            )
        }
    }
}
