import Foundation

/// Single observed workload driver inferred from kernel rusage counters and IOKit GPU clients (never argv or URLs).
public struct WorkloadDriver: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    public let severity: ContributorSeverity

    public init(id: String, title: String, detail: String, severity: ContributorSeverity) {
        self.id = id
        self.title = title
        self.detail = detail
        self.severity = severity
    }
}

/// Complete privacy-safe workload breakdown explaining what likely drives an app's CPU, GPU, memory, and I/O heat.
public struct WorkloadReport: Equatable, Sendable {
    public let name: String
    public let headline: String
    public let metrics: [AgentMetric]
    public let extraMetrics: [AgentMetric]
    public let subsystems: [WorkloadSubsystem]
    public let drivers: [WorkloadDriver]
    public let topHelpers: [WorkloadHelperSample]
    public let browserTip: String?
    public let secondaryTip: String?
    public let hotPID: Int32?

    public init(
        name: String,
        headline: String,
        metrics: [AgentMetric],
        extraMetrics: [AgentMetric] = [],
        subsystems: [WorkloadSubsystem],
        drivers: [WorkloadDriver],
        topHelpers: [WorkloadHelperSample],
        browserTip: String?,
        secondaryTip: String? = nil,
        hotPID: Int32?
    ) {
        self.name = name
        self.headline = headline
        self.metrics = metrics
        self.extraMetrics = extraMetrics
        self.subsystems = subsystems
        self.drivers = drivers
        self.topHelpers = topHelpers
        self.browserTip = browserTip
        self.secondaryTip = secondaryTip
        self.hotPID = hotPID
    }
}

/// Pure workload analyzer translating per-PID GPU time, wakeups/s, page-ins/s, kernel CPU share,
/// disk write bursts, and helper process roles into calm, plain-language heat explanations.
public enum WorkloadInspector {
    public static func analyze(
        contributor: Contributor,
        workload: ContributorWorkload?,
        snapshot: Snapshot,
        isThrottled: Bool = false
    ) -> WorkloadReport {
        let subsystems = workload?.subsystems ?? []
        let topHelpers = workload?.topHelpers ?? []
        let effectiveCPU = contributor.effectiveCPU
        let gpuPct = contributor.gpuPercent
        let wakeups = contributor.wakeupsPerSec
        let pageins = contributor.pageinsPerSec
        let sysShare = contributor.cpu >= 15.0 ? min(1.0, max(0.0, contributor.systemCPUPercent / contributor.cpu)) : 0.0

        let gpuSub = subsystems.first { $0.role == .gpuCompositor }
        let rendererSub = subsystems.first { $0.role == .renderer }
        let hotPID = topHelpers.first?.pid

        // Primary 3-stat strip kept calm and scannable.
        let memText: String = {
            if contributor.memoryMB >= 1024 {
                return String(format: "%.1f GB", Double(contributor.memoryMB) / 1024.0)
            }
            if contributor.memoryMB > 0 { return "\(contributor.memoryMB) MB" }
            return "—"
        }()
        let metrics: [AgentMetric] = [
            AgentMetric(label: "CPU", value: String(format: "%.0f%%", effectiveCPU)),
            AgentMetric(label: "GPU", value: gpuPct >= 0.5 ? String(format: "%.0f%%", gpuPct) : (gpuSub != nil ? "Idle" : "—")),
            AgentMetric(label: "Memory", value: memText)
        ]

        // Deeper telemetry tucked inside the expandable Details section.
        var extraMetrics: [AgentMetric] = [
            AgentMetric(label: "Processes", value: "\(contributor.processCount)")
        ]
        if wakeups >= 20 {
            extraMetrics.append(AgentMetric(label: "Wakeups", value: "\(Int(wakeups.rounded()))/s"))
        }
        if contributor.diskWriteMBPerSec >= 0.5 || contributor.diskReadMBPerSec >= 0.5 {
            extraMetrics.append(AgentMetric(
                label: "Disk W/R",
                value: String(format: "%.1f / %.1f MB/s", contributor.diskWriteMBPerSec, contributor.diskReadMBPerSec)
            ))
        }
        if sysShare >= 0.25 {
            extraMetrics.append(AgentMetric(label: "System CPU", value: "\(Int((sysShare * 100).rounded()))%"))
        }
        if pageins >= 5.0 {
            extraMetrics.append(AgentMetric(label: "Page-ins", value: "\(Int(pageins.rounded()))/s"))
        }

        var drivers: [WorkloadDriver] = []

        if gpuPct >= 10.0 {
            drivers.append(WorkloadDriver(
                id: "gpu_metal",
                title: "Graphics load (\(Int(gpuPct.rounded()))% GPU)",
                detail: "Likely video playback, page animations, or 3D web content.",
                severity: gpuPct >= 30.0 ? .hot : .warm
            ))
        } else if let gpuSub, gpuSub.cpu >= 15.0 {
            drivers.append(WorkloadDriver(
                id: "gpu_helper_cpu",
                title: "Graphics helper active (\(Int(gpuSub.cpu.rounded()))% CPU)",
                detail: "Likely video decoding or software graphics rendering.",
                severity: gpuSub.cpu >= 40.0 ? .hot : .warm
            ))
        }

        if let rendererSub, rendererSub.cpu >= 20.0 || rendererSub.processCount >= 12 {
            let memNote = rendererSub.memoryMB >= 1024
                ? String(format: " · %.1f GB", Double(rendererSub.memoryMB) / 1024.0)
                : ""
            drivers.append(WorkloadDriver(
                id: "renderers",
                title: "\(rendererSub.processCount) active tab processes\(memNote)",
                detail: "Likely busy scripts, streaming media, or extensions across open tabs.",
                severity: rendererSub.cpu >= 60.0 ? .hot : .warm
            ))
        }

        if wakeups >= 350 {
            drivers.append(WorkloadDriver(
                id: "wakeups",
                title: "Constant background activity",
                detail: "Frequent timers or media keep the chip from resting.",
                severity: wakeups >= 1000 ? .hot : .warm
            ))
        }

        if pageins >= 10.0 || (snapshot.memoryPressure != .normal && contributor.memoryMB >= 2048) {
            drivers.append(WorkloadDriver(
                id: "memory_paging",
                title: "Memory pressure",
                detail: "Swapping memory to storage adds extra CPU and SSD heat.",
                severity: snapshot.memoryPressure == .critical || pageins >= 40 ? .hot : .warm
            ))
        }

        if sysShare >= 0.35 && contributor.cpu >= 25.0 {
            drivers.append(WorkloadDriver(
                id: "kernel_ipc",
                title: "Heavy system work",
                detail: "Graphics, audio, or network traffic is keeping macOS busy.",
                severity: .warm
            ))
        }

        if contributor.diskWriteMBPerSec >= 3.0 {
            drivers.append(WorkloadDriver(
                id: "disk_writes",
                title: String(format: "Heavy disk writes (%.1f MB/s)", contributor.diskWriteMBPerSec),
                detail: "Likely cache, site storage, or memory swap writes.",
                severity: contributor.diskWriteMBPerSec >= 15.0 ? .hot : .warm
            ))
        }

        if drivers.isEmpty {
            drivers.append(WorkloadDriver(
                id: "baseline",
                title: isThrottled ? "Running on Efficiency cores" : "Light activity right now",
                detail: "No single GPU, tab, or memory spike detected.",
                severity: .low
            ))
        }

        let headline: String = {
            if isThrottled {
                return "Shifted to Efficiency cores to reduce heat without quitting."
            }
            if gpuPct >= 15.0 && effectiveCPU >= 40.0 {
                return "Likely driving both CPU and graphics heat right now."
            }
            if gpuPct >= 15.0 {
                return "Graphics activity is likely driving most of this load."
            }
            if let rendererSub, rendererSub.cpu >= 40.0 {
                return "Open tabs are likely driving most of this CPU load."
            }
            if wakeups >= 500 {
                return "Frequent background activity is keeping the chip awake."
            }
            if effectiveCPU >= 50.0 {
                return "Sustained CPU activity across \(contributor.processCount) process(es)."
            }
            return "Light activity across \(contributor.processCount) process(es). No URLs or arguments read."
        }()

        let (primaryTip, secondaryTip) = browserGuidance(for: contributor.name, hotPID: hotPID, gpuPct: gpuPct)

        return WorkloadReport(
            name: contributor.name,
            headline: headline,
            metrics: metrics,
            extraMetrics: extraMetrics,
            subsystems: Array(subsystems.prefix(4)),
            drivers: Array(drivers.prefix(3)),
            topHelpers: Array(topHelpers.prefix(4)),
            browserTip: primaryTip,
            secondaryTip: secondaryTip,
            hotPID: hotPID
        )
    }

    private static func browserGuidance(for appName: String, hotPID: Int32?, gpuPct: Double) -> (String?, String?) {
        let lower = appName.lowercased()
        let pidHint = hotPID.map { "match PID \($0)" } ?? "find the busy tab"

        if lower.contains("brave") {
            let primary = "Brave ⇧Esc → \(pidHint)"
            let secondary = gpuPct >= 10
                ? "brave://settings/system → Graphics Acceleration"
                : "brave://settings/system → Memory Saver"
            return (primary, secondary)
        }
        if lower.contains("chrome") || lower.contains("chromium") || lower.contains("arc")
            || lower.contains("edge") || lower.contains("vivaldi") || lower.contains("opera") {
            let primary = "\(appName) ⇧Esc → \(pidHint)"
            let secondary = gpuPct >= 10
                ? "Settings → System → Graphics Acceleration"
                : "Settings → Performance → Memory Saver"
            return (primary, secondary)
        }
        if lower.contains("safari") {
            return ("Safari → Window → Tab Overview", nil)
        }
        if lower.contains("firefox") || lower.contains("zen") {
            return ("\(appName) about:processes → \(pidHint)", nil)
        }
        return (nil, nil)
    }
}

