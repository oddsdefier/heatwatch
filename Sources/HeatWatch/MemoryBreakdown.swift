import AppKit
import SwiftUI
import HeatWatchCore

/// Byte formatting shared by memory views. Callers pass only real readings, never placeholder zeros.
enum MemoryFormat {
    static func bytes(_ value: UInt64) -> String {
        megabytes(Double(value) / 1_048_576)
    }

    static func megabytes(_ value: Double) -> String {
        guard value.isFinite else { return "Unavailable" }
        let mb = max(0, value)
        return mb >= 1023.5 ? String(format: "%.1f GB", mb / 1024) : String(format: "%.0f MB", mb)
    }
}

/// Memory section of an explanation: pressure and swap trends plus a grouped footprint ranking.
struct MemoryDetail {
    struct TrendPoint {
        let pressure: MemoryPressure
        let swapUsedBytes: UInt64?
    }

    let stats: MemoryStats
    let trend: [TrendPoint]
    let trendMinutes: Int
    let leaders: [MemoryLeader]

    /// Leaders shown up front. The rest wait behind Details.
    static let summaryLeaderCount = 5

    /// True when the Details section has more to show than the summary.
    var hasDetails: Bool {
        !trend.isEmpty || leaders.count > Self.summaryLeaderCount
    }
}

extension Explain {
    static func memory(_ snapshot: Snapshot, history: [HistoryPoint]) -> Explanation {
        let stats = snapshot.memory
        let swap = stats.swapUsedBytes.map(MemoryFormat.bytes) ?? "Unavailable"
        let tone = LegendTone.memoryAlert(snapshot.memoryPressure)
        let metrics = [
            LiveMetric(label: "Pressure", value: snapshot.memoryPressure.rawValue, tone: tone),
            LiveMetric(label: "Swap used", value: swap, tone: nil),
            LiveMetric(label: "Compressed", value: stats.compressedBytes.map(MemoryFormat.bytes) ?? "Unavailable", tone: nil)
        ]
        let rawSpan = history.first.map { snapshot.date.timeIntervalSince($0.date) } ?? 0
        let span = rawSpan.isFinite ? min(86_400, max(0, rawSpan)) : 0
        let detail = MemoryDetail(
            stats: stats,
            trend: history.map { MemoryDetail.TrendPoint(pressure: $0.memoryPressure, swapUsedBytes: $0.swapUsedBytes) },
            trendMinutes: max(1, Int((span / 60).rounded())),
            leaders: snapshot.memoryLeaders
        )
        let body: String = {
            switch snapshot.memoryPressure {
            case .normal: return "Apps fit in RAM."
            case .warning: return "RAM is low. macOS may swap more."
            case .critical: return "RAM is critically low. Quit unused apps."
            case .unavailable: return "Memory pressure is unavailable."
            }
        }()
        var totalsLine = stats.physicalBytes.map { "RAM \(MemoryFormat.bytes($0)). " } ?? ""
        if let total = stats.swapTotalBytes, total > 0 { totalsLine += "Swap file \(MemoryFormat.bytes(total)). " }
        return Explanation(
            title: "Memory",
            body: body,
            metrics: metrics,
            note: totalsLine + "Rows include helpers. Other users' processes may be missing. Large apps are likely contributors, not proven causes.",
            memory: detail
        )
    }
}

struct MemoryBreakdown: View {
    /// Details adds the trend and the remaining apps.
    enum Part { case summary, details }

    let detail: MemoryDetail
    var part: Part = .summary
    @Environment(\.colorScheme) private var scheme

    private static let maxCells = 60

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch part {
            case .summary:
                rankingSection(
                    title: "Largest apps",
                    leaders: Array(detail.leaders.prefix(MemoryDetail.summaryLeaderCount))
                )
            case .details:
                if !detail.trend.isEmpty {
                    trendSection
                }
                let rest = Array(detail.leaders.dropFirst(MemoryDetail.summaryLeaderCount))
                if !rest.isEmpty {
                    rankingSection(title: "More apps", leaders: rest)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Trends

    private var trendSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(detail.trend.count >= 2 ? "Last \(detail.trendMinutes) min" : "Trend collecting…")
                .font(TypeRamp.popoverBody.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                Text("Pressure")
                    .font(TypeRamp.caption)
                    .foregroundStyle(Theme.mutedText(scheme))
                    .frame(width: 58, alignment: .leading)
                    .accessibilityHidden(true)
                pressureStrip
            }
            HStack(spacing: 8) {
                Text("Swap")
                    .font(TypeRamp.caption)
                    .foregroundStyle(Theme.mutedText(scheme))
                    .frame(width: 58, alignment: .leading)
                    .accessibilityHidden(true)
                swapSparkline
            }
        }
    }

    /// Worst pressure per bucket, so a short warning spike stays visible after downsampling.
    private var pressureBuckets: [MemoryPressure] {
        let points = detail.trend.map(\.pressure)
        guard points.count > Self.maxCells else { return points }
        let size = Double(points.count) / Double(Self.maxCells)
        return (0..<Self.maxCells).map { index in
            let lower = Int(Double(index) * size)
            let upper = min(points.count, max(lower + 1, Int(Double(index + 1) * size)))
            return points[lower..<upper].max { rank($0) < rank($1) } ?? .unavailable
        }
    }

    private func rank(_ pressure: MemoryPressure) -> Int {
        switch pressure {
        case .unavailable: return 0
        case .normal: return 1
        case .warning: return 2
        case .critical: return 3
        }
    }

    private func pressureColor(_ pressure: MemoryPressure) -> Color {
        if let alert = LegendTone.memoryAlert(pressure) { return alert.color(scheme) }
        return pressure == .normal ? Theme.lowBar(scheme) : Theme.track(scheme)
    }

    private var pressureStrip: some View {
        let buckets = pressureBuckets
        let latest = buckets.last ?? .unavailable
        let worst = buckets.max { rank($0) < rank($1) } ?? .unavailable
        let summary = worst == latest ? latest.rawValue : "Currently \(latest.rawValue), peak \(worst.rawValue)"
        return HStack(spacing: 0) {
            ForEach(buckets.indices, id: \.self) { index in
                Rectangle().fill(pressureColor(buckets[index]))
            }
        }
        .frame(height: 5)
        .clipShape(Capsule())
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Memory pressure trend")
        .accessibilityValue(summary)
    }

    private var swapSparkline: some View {
        let values = detail.trend.map(\.swapUsedBytes)
        let known = values.compactMap { $0 }
        let ceiling = max(known.max() ?? 0, detail.stats.swapTotalBytes ?? 0)
        return Group {
            if known.isEmpty {
                Text("Unavailable")
                    .font(TypeRamp.caption)
                    .foregroundStyle(Theme.mutedText(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if known.count < 2 {
                Text("Collecting…")
                    .font(TypeRamp.caption)
                    .foregroundStyle(Theme.mutedText(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if ceiling == 0 {
                Text("No swap used")
                    .font(TypeRamp.caption)
                    .foregroundStyle(Theme.mutedText(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let latestSwap = known.last ?? 0
                let peakSwap = known.max() ?? 0
                let swapSummary = peakSwap == latestSwap
                    ? MemoryFormat.bytes(latestSwap)
                    : "Now \(MemoryFormat.bytes(latestSwap)), peak \(MemoryFormat.bytes(peakSwap))"
                Canvas { context, size in
                    guard size.width > 0, size.height > 2 else { return }
                    var path = Path()
                    var started = false
                    let step = values.count > 1 ? size.width / CGFloat(values.count - 1) : 0
                    for (index, value) in values.enumerated() {
                        // Gaps stay gaps; a missing reading never draws as zero.
                        guard let value else { started = false; continue }
                        let ratio = min(1.0, max(0.0, Double(value) / Double(ceiling)))
                        let point = CGPoint(
                            x: CGFloat(index) * step,
                            y: 1 + (1 - CGFloat(ratio)) * (size.height - 2)
                        )
                        if started { path.addLine(to: point) } else { path.move(to: point); started = true }
                    }
                    context.stroke(path, with: .color(Theme.sky(scheme)), lineWidth: 1.5)
                }
                .frame(height: 16)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Swap used trend")
                .accessibilityValue(swapSummary)
            }
        }
    }

    // MARK: Ranking

    private func displayName(for leader: MemoryLeader) -> String {
        leader.isSystem ? String(leader.name.trimmingPrefix("com.apple.")) : leader.name
    }

    private func leaderSpoken(_ leader: MemoryLeader) -> String {
        var parts = [displayName(for: leader), MemoryFormat.megabytes(leader.memoryMB)]
        if leader.processCount > 1 { parts.append("\(leader.processCount) processes") }
        if leader.isSystem { parts.append("macOS") }
        return parts.joined(separator: ", ")
    }

    private func openActivityMonitor() {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor")
            ?? URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.open(url)
    }

    private func rankingSection(title: String, leaders: [MemoryLeader]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(TypeRamp.popoverBody.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if part == .summary {
                    Spacer()
                    Button {
                        openActivityMonitor()
                    } label: {
                        HStack(spacing: 3) {
                            Text("Activity Monitor")
                            Image(systemName: "arrow.up.right")
                                .font(IconSize.micro)
                                .accessibilityHidden(true)
                        }
                        .font(TypeRamp.caption)
                        .foregroundStyle(Theme.sky(scheme))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open Activity Monitor")
                    .accessibilityLabel("Open Activity Monitor")
                }
            }
            if leaders.isEmpty {
                Text("App memory unavailable")
                    .font(TypeRamp.caption)
                    .foregroundStyle(Theme.mutedText(scheme))
            } else {
                let rawScaleMB = detail.stats.physicalBytes.map { Double($0) / 1_048_576 }
                    ?? (detail.leaders.first?.memoryMB ?? 1)
                let scaleMB = rawScaleMB.isFinite && rawScaleMB > 0 ? rawScaleMB : 1
                ForEach(leaders) { leader in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(displayName(for: leader))
                                .font(TypeRamp.popoverBody.weight(.medium))
                                .foregroundStyle(leader.isSystem ? Theme.mutedText(scheme) : Color.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(leader.name)
                            if leader.processCount > 1 {
                                Text("×\(leader.processCount)")
                                    .font(TypeRamp.readoutSmall)
                                    .foregroundStyle(Theme.mutedText(scheme))
                                    .fixedSize()
                            }
                            if leader.isSystem {
                                Text("macOS")
                                    .font(TypeRamp.caption)
                                    .foregroundStyle(Theme.mutedText(scheme))
                                    .fixedSize()
                            }
                            Spacer(minLength: 6)
                            Text(MemoryFormat.megabytes(leader.memoryMB))
                                .font(TypeRamp.readout)
                                .monospacedDigit()
                                .fixedSize()
                        }
                        GeometryReader { proxy in
                            let tint = leader.isSystem ? Theme.lowBar(scheme) : Theme.sky(scheme)
                            let ratio = leader.memoryMB.isFinite ? max(0, min(1, leader.memoryMB / max(scaleMB, 1))) : 0
                            let width = proxy.size.width > 0 ? min(proxy.size.width, max(2, proxy.size.width * ratio)) : 0
                            Capsule()
                                .fill(Theme.track(scheme))
                                .overlay(alignment: .leading) {
                                    Capsule()
                                        .fill(LinearGradient(colors: [tint.opacity(0.72), tint],
                                                             startPoint: .leading, endPoint: .trailing))
                                        .frame(width: width)
                                }
                        }
                        .frame(height: 4)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(leaderSpoken(leader))
                }
            }
        }
    }
}
