import AppKit
import SwiftUI
import Charts
import HeatWatchCore

@MainActor
private enum TrendScrubClock {
    static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

@MainActor
final class ChartScrubState: ObservableObject {
    @Published private(set) var point: HistoryPoint?
    @Published private(set) var isPinned = false
    @Published private(set) var lastTransitionWasWarm = false

    private var intentTask: Task<Void, Never>?
    private var pendingPoint: HistoryPoint?
    private var lastLocation: CGPoint?
    private var lastSampleTime: Double = 0
    private var enteredAt: Double = 0
    private var lastEndedAt: Double = -.infinity
    private var lastHoverPoint: HistoryPoint?
    private var isPointerInside = false

    private static let dwellDelay: Duration = .milliseconds(75)
    private static let settledDelaySeconds: Double = 0.025
    private static let settledSpeedThreshold: Double = 180.0
    private static let verticalPassThroughSpeed: Double = 350.0
    private static let warmWindowSeconds: Double = 0.25

    var isActive: Bool { point != nil }

    /// Applies pointer hover with velocity/dwell intent (75ms dwell, or 25ms when speed < 180 pt/s,
    /// ignoring fast vertical pass-throughs) plus a 250ms warm skip-delay window.
    /// All point mutations disable SwiftUI animations so the crosshair tracks 1:1 with zero lag.
    func updateHover(at location: CGPoint, snapped: HistoryPoint?) {
        guard let snapped else {
            endHover()
            return
        }
        isPointerInside = true
        lastHoverPoint = snapped

        if isPinned {
            return
        }

        let now = MonotonicClock.nowSeconds()

        if point != nil {
            cancelIntent()
            lastLocation = location
            lastSampleTime = now
            setPoint(snapped)
            return
        }

        if now - lastEndedAt <= Self.warmWindowSeconds {
            cancelIntent()
            lastLocation = location
            lastSampleTime = now
            activate(snapped, warm: true)
            return
        }

        var speed: Double = .infinity
        var dx: Double = 0
        var dy: Double = 0
        if let prev = lastLocation {
            let dt = now - lastSampleTime
            if dt > 0.0005 {
                dx = abs(Double(location.x - prev.x))
                dy = abs(Double(location.y - prev.y))
                speed = hypot(dx, dy) / dt
            }
        }
        lastLocation = location
        lastSampleTime = now
        if enteredAt == 0 {
            enteredAt = now
        }
        pendingPoint = snapped

        // Ignore fast vertical cursor passes crossing the chart to reach controls above/below.
        if dy > dx * 1.5 && speed > Self.verticalPassThroughSpeed {
            intentTask?.cancel()
            intentTask = nil
            enteredAt = now
            return
        }

        // Deliberate slow arrival settles after 25ms instead of waiting the full 75ms dwell.
        if speed < Self.settledSpeedThreshold && (now - enteredAt) >= Self.settledDelaySeconds {
            cancelIntent()
            activate(snapped, warm: false)
            return
        }

        guard intentTask == nil else { return }
        intentTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.dwellDelay)
            guard let self, !Task.isCancelled, !self.isPinned, let candidate = self.pendingPoint else { return }
            self.intentTask = nil
            self.pendingPoint = nil
            self.activate(candidate, warm: false)
        }
    }

    func togglePin(at snapped: HistoryPoint? = nil) {
        if isPinned {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                isPinned = false
                if isPointerInside, let live = snapped ?? lastHoverPoint {
                    lastTransitionWasWarm = true
                    point = live
                } else {
                    lastEndedAt = MonotonicClock.nowSeconds()
                    lastTransitionWasWarm = false
                    point = nil
                }
            }
            return
        }

        guard let target = snapped ?? point ?? pendingPoint ?? lastHoverPoint else { return }
        cancelIntent()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            lastTransitionWasWarm = (point != nil)
            isPinned = true
            point = target
        }
    }

    func unpin() {
        cancelIntent()
        lastLocation = nil
        enteredAt = 0
        guard isPinned || point != nil else { return }
        lastEndedAt = MonotonicClock.nowSeconds()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            lastTransitionWasWarm = false
            isPinned = false
            point = nil
        }
    }

    func endHover() {
        isPointerInside = false
        lastHoverPoint = nil
        cancelIntent()
        lastLocation = nil
        enteredAt = 0
        if isPinned {
            return
        }
        guard point != nil else { return }
        lastEndedAt = MonotonicClock.nowSeconds()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            lastTransitionWasWarm = false
            point = nil
        }
    }

    /// Unconditionally clears scrub and pin state (e.g. when panel closes or time window changes).
    func reset() {
        isPointerInside = false
        lastHoverPoint = nil
        unpin()
        lastEndedAt = -.infinity
    }

    /// Keeps the scrubbed or pinned reading stable when live 5s samples arrive.
    func reconcile(with visibleHistory: [HistoryPoint]) {
        guard let current = point else { return }
        guard visibleHistory.count >= 2,
              let nearest = Self.nearestPoint(to: current.date, in: visibleHistory) else {
            reset()
            return
        }
        setPoint(nearest)
    }

    private func cancelIntent() {
        intentTask?.cancel()
        intentTask = nil
        pendingPoint = nil
    }

    private func activate(_ next: HistoryPoint, warm: Bool) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            lastTransitionWasWarm = warm
            point = next
        }
    }

    private func setPoint(_ next: HistoryPoint) {
        guard point != next else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            point = next
        }
    }

    static func nearestPoint(to target: Date, in points: [HistoryPoint]) -> HistoryPoint? {
        guard !points.isEmpty else { return nil }
        var low = 0
        var high = points.count - 1
        while low < high {
            let mid = (low + high) / 2
            if points[mid].date < target {
                low = mid + 1
            } else {
                high = mid
            }
        }
        if low == 0 { return points[0] }
        let after = points[low]
        let before = points[low - 1]
        let afterDist = abs(after.date.timeIntervalSince(target))
        let beforeDist = abs(target.timeIntervalSince(before.date))
        return beforeDist <= afterDist ? before : after
    }
}

/// Interactive trend chart whose base Swift Charts canvas is completely decoupled from 120Hz scrub state.
struct InteractiveTrendScope<LiveControls: View>: View {
    let history: [HistoryPoint]
    let snapshot: Snapshot
    let panelVisible: Bool
    @ObservedObject var preferences: Preferences
    let scrub: ChartScrubState
    @ViewBuilder let liveControls: () -> LiveControls
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let windowMinutes = preferences.historyMinutes
        let unit = preferences.temperatureUnit
        let windowEnd = history.last?.date ?? snapshot.date
        let windowStart = windowEnd.addingTimeInterval(-Double(windowMinutes * 60))
        let summary = Self.windowSummary(history: history, start: windowStart, end: windowEnd, unit: unit)
        let visibleHistory = summary.visible
        let low = summary.minConverted.map { (($0 - 4) / 5).rounded(.down) * 5 } ?? unit.convert(30)
        let high = summary.maxConverted.map { (($0 + 4) / 5).rounded(.up) * 5 } ?? unit.convert(80)
        let cpuColor = (ThermalAssessment.validTemperature(snapshot.cpuTemperature) ?? 0) >= HeatStatus.hotThreshold
            ? Theme.coralFill(scheme)
            : Theme.amberFill(scheme)
        let gpuColor = Theme.sky(scheme)
        let latestCPU = summary.latestCPU
        let canScrub = visibleHistory.count >= 2
        let chartSummaryValue: String = {
            guard canScrub else { return "Collecting trend" }
            var parts: [String] = []
            if let cpu = ThermalAssessment.validTemperature(latestCPU?.cpu) {
                parts.append("Latest CPU \(unit.format(cpu, decimals: 1, includeUnit: true))")
            }
            if let gpu = visibleHistory.last(where: { ThermalAssessment.validTemperature($0.gpu) != nil })?.gpu {
                parts.append("GPU \(unit.format(gpu, decimals: 1, includeUnit: true))")
            }
            return parts.isEmpty ? "No temperature readings" : parts.joined(separator: ", ")
        }()

        VStack(alignment: .leading, spacing: 10) {
            TrendScopeHeader(
                scrub: scrub,
                cpuCores: snapshot.cpuCores,
                unit: unit,
                normalizeByChip: preferences.normalizeCPUByChip,
                cpuColor: cpuColor,
                gpuColor: gpuColor,
                liveControls: liveControls
            )

            TrendChartCanvas(
                visibleHistory: visibleHistory,
                latestCPU: latestCPU,
                windowStart: windowStart,
                windowEnd: windowEnd,
                windowMinutes: windowMinutes,
                low: low,
                high: max(high, low + 10),
                canScrub: canScrub,
                unit: unit,
                cpuColor: cpuColor,
                gpuColor: gpuColor,
                dividerColor: Theme.divider(scheme),
                mutedTextColor: Theme.mutedText(scheme),
                hotGuideColor: Theme.coral(scheme).opacity(0.4),
                scrub: scrub
            )
            .equatable()
            // A new range replaces the chart, so old and new axis labels never share a frame.
            .id(windowMinutes)
            .transition(.contentSwap)
            .frame(height: 80)
            .overlay {
                if !canScrub {
                    Text("Collecting trend…")
                        .font(TypeRamp.caption)
                        .foregroundStyle(Theme.mutedText(scheme))
                        .padding(.bottom, 16)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel("CPU and GPU temperatures over the last \(windowMinutes) minutes")
            .accessibilityValue(chartSummaryValue)
            .onChange(of: panelVisible) { _, visible in
                if !visible { scrub.reset() }
            }
            .onChange(of: preferences.historyMinutes) { _, _ in
                scrub.reset()
            }
            .onChange(of: history.last?.date) { _, _ in
                if scrub.isActive {
                    scrub.reconcile(with: visibleHistory)
                }
            }
        }
    }

    private static func windowSummary(
        history: [HistoryPoint],
        start: Date,
        end: Date,
        unit: TemperatureUnit
    ) -> (visible: [HistoryPoint], minConverted: Double?, maxConverted: Double?, latestCPU: HistoryPoint?) {
        var visible: [HistoryPoint] = []
        visible.reserveCapacity(min(history.count, 720))
        var minVal = Double.infinity
        var maxVal = -Double.infinity
        var latestCPU: HistoryPoint?
        for point in history where point.date >= start && point.date <= end {
            visible.append(point)
            if let cpu = ThermalAssessment.validTemperature(point.cpu) {
                let converted = unit.convert(cpu)
                if converted.isFinite {
                    if converted < minVal { minVal = converted }
                    if converted > maxVal { maxVal = converted }
                }
                latestCPU = point
            }
            if let gpu = ThermalAssessment.validTemperature(point.gpu) {
                let converted = unit.convert(gpu)
                if converted.isFinite {
                    if converted < minVal { minVal = converted }
                    if converted > maxVal { maxVal = converted }
                }
            }
        }
        return (
            visible: visible,
            minConverted: minVal.isFinite ? minVal : nil,
            maxConverted: maxVal.isFinite ? maxVal : nil,
            latestCPU: latestCPU
        )
    }
}

@MainActor
private final class TrendHeaderPresentation: ObservableObject {
    @Published var displayedPoint: HistoryPoint?
    @Published var showingScrub = false
}

private struct TrendScopeHeader<LiveControls: View>: View {
    @ObservedObject var scrub: ChartScrubState
    let cpuCores: Int
    let unit: TemperatureUnit
    let normalizeByChip: Bool
    let cpuColor: Color
    let gpuColor: Color
    @ViewBuilder let liveControls: () -> LiveControls
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var presentation = TrendHeaderPresentation()

    var body: some View {
        ZStack(alignment: .leading) {
            HStack(spacing: 8) {
                liveControls()
                Spacer()
                HStack(spacing: 10) {
                    traceKey("CPU", color: cpuColor, dashed: false)
                    traceKey("GPU", color: gpuColor, dashed: true)
                }
            }
            .opacity(presentation.showingScrub ? 0 : 1)
            .allowsHitTesting(!presentation.showingScrub)
            .accessibilityHidden(presentation.showingScrub)

            if let point = scrub.point ?? presentation.displayedPoint {
                scrubHeader(point, isPinned: scrub.isPinned)
                    .opacity(presentation.showingScrub ? 1 : 0)
                    .allowsHitTesting(presentation.showingScrub && scrub.isPinned)
                    .accessibilityHidden(!presentation.showingScrub)
            }
        }
        .frame(height: 22)
        .onAppear {
            presentation.displayedPoint = scrub.point
            presentation.showingScrub = scrub.isActive
        }
        .onChange(of: scrub.point) { _, next in
            if let next {
                presentation.displayedPoint = next
            }
        }
        .onChange(of: scrub.isActive) { _, active in
            let animation: Animation? = {
                if scrub.lastTransitionWasWarm { return nil }
                if reduceMotion { return Motion.reducedFade }
                return active ? Motion.scrubEnter : Motion.scrubExit
            }()
            withAnimation(animation) {
                presentation.showingScrub = active
            }
        }
    }

    /// Tags a hovered sample with heat and memory events so its contributors read in context.
    @ViewBuilder
    private func scrubEventTags(_ point: HistoryPoint) -> some View {
        let heatEvent = point.thermalState.isElevated
        let memoryHue = LegendTone.memoryAlert(point.memoryPressure)?.hue
        if heatEvent || memoryHue != nil {
            // Same icons and tints as the header chips, so a past event reads like the live one.
            HStack(spacing: 4) {
                if heatEvent {
                    eventTag("thermometer.medium", hue: Theme.thermalHue(point.thermalState) ?? .amber)
                        .help("Heat pressure was \(point.thermalState.rawValue.lowercased()).")
                        .accessibilityLabel("Heat pressure \(point.thermalState.rawValue.lowercased())")
                }
                if let memoryHue {
                    eventTag("memorychip", hue: memoryHue)
                        .help(Self.memoryEventHelp(point))
                        .accessibilityLabel("Memory pressure \(point.memoryPressure.rawValue.lowercased())")
                }
            }
            .fixedSize()
        }
    }

    private func eventTag(_ systemImage: String, hue: SignalHue) -> some View {
        Image(systemName: systemImage)
            .font(IconSize.micro)
            .foregroundStyle(Theme.ink(hue, scheme))
            .frame(width: 18, height: 15)
            .background(Theme.wash(hue, scheme), in: Capsule(style: .continuous))
    }

    private static func memoryEventHelp(_ point: HistoryPoint) -> String {
        let swap = point.swapUsedBytes.map { "Swap used: \(MemoryFormat.bytes($0))." } ?? "Swap: unavailable."
        return "Memory pressure was \(point.memoryPressure.rawValue.lowercased()). \(swap)"
    }

    private func scrubHeader(_ point: HistoryPoint, isPinned: Bool) -> some View {
        let top = point.likelyContributors.first
        let extraCount = max(0, point.likelyContributors.count - 1)
        let validCPU = ThermalAssessment.validTemperature(point.cpu)
        let validGPU = ThermalAssessment.validTemperature(point.gpu)
        let cpuReadingColor = (validCPU ?? 0) >= HeatStatus.hotThreshold
            ? Theme.coral(scheme)
            : Theme.amber(scheme)

        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(TrendScrubClock.formatter.string(from: point.date))
                    .font(TypeRamp.readoutSmall)
                    .monospacedDigit()
                    .foregroundStyle(Theme.mutedText(scheme))
                    .fixedSize()

                Text("·")
                    .font(TypeRamp.caption)
                    .foregroundStyle(Theme.mutedText(scheme).opacity(0.7))
                    .accessibilityHidden(true)

                if let cpu = validCPU {
                    Text(unit.format(cpu, decimals: 1))
                        .font(TypeRamp.readoutSmall.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(cpuReadingColor)
                        .frame(minWidth: 40, alignment: .trailing)
                        .fixedSize()
                } else {
                    Text("Unavailable")
                        .font(TypeRamp.caption)
                        .foregroundStyle(Theme.mutedText(scheme))
                        .fixedSize()
                }

                if let gpu = validGPU {
                    Text("/")
                        .font(TypeRamp.readoutSmall)
                        .foregroundStyle(Theme.mutedText(scheme).opacity(0.7))
                        .accessibilityHidden(true)
                    Text(unit.format(gpu, decimals: 1))
                        .font(TypeRamp.readoutSmall)
                        .monospacedDigit()
                        .foregroundStyle(gpuColor)
                        .frame(minWidth: 40, alignment: .trailing)
                        .fixedSize()
                }
            }
            .layoutPriority(1)

            scrubEventTags(point)

            Spacer(minLength: 6)

            if let top {
                let rawNormalized = ThermalAssessment.normalizedCPU(
                    top.cpu,
                    cores: cpuCores,
                    normalize: normalizeByChip
                )
                let shownCPU = rawNormalized.isFinite
                    ? Int(max(0, min(99_999, rawNormalized)).rounded())
                    : 0
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("Likely")
                        .font(TypeRamp.caption)
                        .foregroundStyle(Theme.mutedText(scheme))
                        .fixedSize()
                    Text(top.name)
                        .font(TypeRamp.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text("\(shownCPU)%")
                        .font(TypeRamp.readoutSmall)
                        .monospacedDigit()
                        .foregroundStyle(Theme.mutedText(scheme))
                        .frame(minWidth: 28, alignment: .trailing)
                        .fixedSize()
                    if extraCount > 0 {
                        Text("+\(extraCount)")
                            .font(TypeRamp.readoutSmall)
                            .monospacedDigit()
                            .foregroundStyle(Theme.mutedText(scheme))
                            .fixedSize()
                    }
                }
            } else {
                Text("Idle")
                    .font(TypeRamp.caption)
                    .foregroundStyle(Theme.mutedText(scheme))
                    .fixedSize()
            }

            if isPinned {
                Button {
                    scrub.unpin()
                } label: {
                    Image(systemName: "xmark")
                        .font(IconSize.micro)
                        .foregroundStyle(Theme.mutedText(scheme))
                        .frame(width: 16, height: 16)
                        .background(Theme.hoverFill(scheme),
                                    in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressButtonStyle(pressedScale: 0.96))
                .focusable(false)
                .focusEffectDisabled()
                .accessibilityLabel("Unpin timestamp")
                .help("Unpin (Esc)")
            }
        }
        .lineLimit(1)
    }

    private func traceKey(_ name: String, color: Color, dashed: Bool) -> some View {
        HStack(spacing: 5) {
            Path { path in
                path.move(to: CGPoint(x: 0, y: 1))
                path.addLine(to: CGPoint(x: 10, y: 1))
            }
            .stroke(color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: dashed ? [2.5, 2] : []))
            .frame(width: 10, height: 2)
            .accessibilityHidden(true)
            Text(name)
                .font(TypeRamp.caption)
                .foregroundStyle(Theme.mutedText(scheme))
        }
    }
}

/// Static Swift Charts traces and axes; never observes `ChartScrubState` so pointer moves do zero chart diffing.
private struct TrendChartCanvas: View, Equatable {
    let visibleHistory: [HistoryPoint]
    let latestCPU: HistoryPoint?
    let windowStart: Date
    let windowEnd: Date
    let windowMinutes: Int
    let low: Double
    let high: Double
    let canScrub: Bool
    let unit: TemperatureUnit
    let cpuColor: Color
    let gpuColor: Color
    let dividerColor: Color
    let mutedTextColor: Color
    let hotGuideColor: Color
    let scrub: ChartScrubState

    nonisolated static func == (lhs: TrendChartCanvas, rhs: TrendChartCanvas) -> Bool {
        lhs.visibleHistory == rhs.visibleHistory
            && lhs.latestCPU == rhs.latestCPU
            && lhs.windowStart == rhs.windowStart
            && lhs.windowEnd == rhs.windowEnd
            && lhs.windowMinutes == rhs.windowMinutes
            && lhs.low == rhs.low
            && lhs.high == rhs.high
            && lhs.canScrub == rhs.canScrub
            && lhs.unit == rhs.unit
            && lhs.cpuColor == rhs.cpuColor
            && lhs.gpuColor == rhs.gpuColor
            && lhs.dividerColor == rhs.dividerColor
            && lhs.mutedTextColor == rhs.mutedTextColor
            && lhs.hotGuideColor == rhs.hotGuideColor
            && lhs.scrub === rhs.scrub
    }

    var body: some View {
        let windowMid = windowStart.addingTimeInterval(Double(windowMinutes * 30))
        let hotValue = unit.convert(HeatStatus.hotThreshold)

        Chart {
            if canScrub && high >= hotValue && low < hotValue {
                RuleMark(y: .value("Hot", hotValue))
                    .foregroundStyle(hotGuideColor)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            ForEach(visibleHistory) { point in
                if let gpu = ThermalAssessment.validTemperature(point.gpu) {
                    LineMark(x: .value("Time", point.date), y: .value("Temperature", unit.convert(gpu)),
                             series: .value("Sensor", "GPU"))
                        .foregroundStyle(gpuColor)
                        .lineStyle(StrokeStyle(lineWidth: 1.3, lineCap: .round, dash: [3, 2.5]))
                        .interpolationMethod(.monotone)
                }
                if let cpu = ThermalAssessment.validTemperature(point.cpu) {
                    LineMark(x: .value("Time", point.date), y: .value("Temperature", unit.convert(cpu)),
                             series: .value("Sensor", "CPU"))
                        .foregroundStyle(cpuColor)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        .interpolationMethod(.monotone)
                }
            }
        }
        .chartXScale(domain: windowStart...windowEnd)
        .chartYScale(domain: low...high)
        .chartXAxis {
            AxisMarks(position: .bottom, values: [windowStart, windowMid, windowEnd]) { value in
                if let date = value.as(Date.self) {
                    let isStart = abs(date.timeIntervalSince(windowStart)) < 1
                    let isEnd = abs(date.timeIntervalSince(windowEnd)) < 1
                    let label = isEnd ? "Now" : (isStart ? "-\(windowMinutes)m" : "-\(windowMinutes / 2)m")
                    let anchor: UnitPoint = isStart ? .topLeading : (isEnd ? .topTrailing : .top)
                    AxisValueLabel(anchor: anchor) {
                        Text(label)
                            .font(TypeRamp.readoutSmall)
                            .foregroundStyle(mutedTextColor)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(dividerColor)
                AxisValueLabel {
                    if let degrees = value.as(Double.self), degrees.isFinite {
                        Text("\(Int(degrees.rounded()))°")
                            .font(TypeRamp.readoutSmall)
                            .frame(width: 28, alignment: .trailing)
                    }
                }
                .foregroundStyle(mutedTextColor)
            }
        }
        .chartOverlay { proxy in
            TrendScrubOverlay(
                proxy: proxy,
                visibleHistory: visibleHistory,
                latestCPU: latestCPU,
                canScrub: canScrub,
                unit: unit,
                cpuColor: cpuColor,
                gpuColor: gpuColor,
                scrub: scrub
            )
        }
    }
}

/// Lightweight 120Hz overlay that draws live/scrub dots and the vertical-fade crosshair using O(1) ChartProxy lookups.
private struct TrendScrubOverlay: View {
    let proxy: ChartProxy
    let visibleHistory: [HistoryPoint]
    let latestCPU: HistoryPoint?
    let canScrub: Bool
    let unit: TemperatureUnit
    let cpuColor: Color
    let gpuColor: Color
    @ObservedObject var scrub: ChartScrubState
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            let plotFrame = proxy.plotFrame.map { geo[$0] } ?? .zero
            let cardColor = Theme.card(scheme)
            let mutedColor = Theme.mutedText(scheme)
            let coralColor = Theme.coralFill(scheme)
            let amberColor = Theme.amberFill(scheme)

            ZStack {
                Canvas { context, _ in
                    guard plotFrame.width > 0, plotFrame.height > 0 else { return }

                    if let latest = latestCPU, let cpu = latest.cpu, cpu.isFinite,
                       let x = proxy.position(forX: latest.date),
                       let y = proxy.position(forY: unit.convert(cpu)),
                       x.isFinite, y.isFinite,
                       x >= 0, x <= plotFrame.width,
                       y >= 0, y <= plotFrame.height {
                        let pt = CGPoint(x: plotFrame.minX + x, y: plotFrame.minY + y)
                        let r: CGFloat = 2.65
                        context.fill(
                            Path(ellipseIn: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)),
                            with: .color(cpuColor.opacity(scrub.isActive ? 0.30 : 1.0))
                        )
                    }

                    guard let scrubbed = scrub.point,
                          let rawX = proxy.position(forX: scrubbed.date),
                          rawX.isFinite else { return }

                    let lineX = plotFrame.minX + min(max(rawX, 0), plotFrame.width)
                    let top = CGPoint(x: lineX, y: plotFrame.minY)
                    let bottom = CGPoint(x: lineX, y: plotFrame.maxY)
                    var line = Path()
                    line.move(to: top)
                    line.addLine(to: bottom)
                    let baseAlpha: Double = scrub.isPinned ? 0.65 : 0.48
                    let gradient = Gradient(stops: [
                        .init(color: mutedColor.opacity(0), location: 0.0),
                        .init(color: mutedColor.opacity(baseAlpha), location: 0.14),
                        .init(color: mutedColor.opacity(baseAlpha), location: 0.86),
                        .init(color: mutedColor.opacity(0), location: 1.0)
                    ])
                    context.stroke(
                        line,
                        with: .linearGradient(gradient, startPoint: top, endPoint: bottom),
                        lineWidth: 1
                    )

                    if let gpu = scrubbed.gpu, gpu.isFinite,
                       let gy = proxy.position(forY: unit.convert(gpu)),
                       gy.isFinite, gy >= 0, gy <= plotFrame.height {
                        let pt = CGPoint(x: lineX, y: plotFrame.minY + gy)
                        let outerR: CGFloat = 3.65
                        let innerR: CGFloat = 2.5
                        context.fill(
                            Path(ellipseIn: CGRect(x: pt.x - outerR, y: pt.y - outerR, width: outerR * 2, height: outerR * 2)),
                            with: .color(cardColor)
                        )
                        context.fill(
                            Path(ellipseIn: CGRect(x: pt.x - innerR, y: pt.y - innerR, width: innerR * 2, height: innerR * 2)),
                            with: .color(gpuColor)
                        )
                    }

                    if let cpu = scrubbed.cpu, cpu.isFinite,
                       let cy = proxy.position(forY: unit.convert(cpu)),
                       cy.isFinite, cy >= 0, cy <= plotFrame.height {
                        let pt = CGPoint(x: lineX, y: plotFrame.minY + cy)
                        let dotColor = cpu >= HeatStatus.hotThreshold ? coralColor : amberColor
                        if scrub.isPinned {
                            let pinR: CGFloat = 6.5
                            context.stroke(
                                Path(ellipseIn: CGRect(x: pt.x - pinR, y: pt.y - pinR, width: pinR * 2, height: pinR * 2)),
                                with: .color(dotColor.opacity(0.45)),
                                lineWidth: 1.25
                            )
                        }
                        let outerR: CGFloat = 4.3
                        let innerR: CGFloat = 3.0
                        context.fill(
                            Path(ellipseIn: CGRect(x: pt.x - outerR, y: pt.y - outerR, width: outerR * 2, height: outerR * 2)),
                            with: .color(cardColor)
                        )
                        context.fill(
                            Path(ellipseIn: CGRect(x: pt.x - innerR, y: pt.y - innerR, width: innerR * 2, height: innerR * 2)),
                            with: .color(dotColor)
                        )
                    }
                }
                .allowsHitTesting(false)
                .transaction { $0.animation = nil }

                ChartHoverTracker(
                    enabled: canScrub && plotFrame.width > 0 && plotFrame.height > 0,
                    plotFrame: plotFrame,
                    onMove: { location in
                        let clampedX = min(max(location.x - plotFrame.minX, 0), plotFrame.width)
                        guard let date = proxy.value(atX: clampedX, as: Date.self) else {
                            scrub.endHover()
                            return
                        }
                        let nearest = ChartScrubState.nearestPoint(to: date, in: visibleHistory)
                        scrub.updateHover(at: location, snapped: nearest)
                    },
                    onExit: {
                        scrub.endHover()
                    },
                    onClick: { location in
                        let clampedX = min(max(location.x - plotFrame.minX, 0), plotFrame.width)
                        let nearest = proxy.value(atX: clampedX, as: Date.self)
                            .flatMap { ChartScrubState.nearestPoint(to: $0, in: visibleHistory) }
                        scrub.togglePin(at: nearest)
                    }
                )
            }
        }
    }
}

/// AppKit NSTrackingArea pointer + click tracker (`.activeAlways`) with forgiving plot edge slop (+6pt H / +4pt V)
/// so chart scrubbing never drops inside `.nonactivatingPanel` or flickers on the `Now` / `-10m` boundaries.
private struct ChartHoverTracker: NSViewRepresentable {
    let enabled: Bool
    let plotFrame: CGRect
    let onMove: (CGPoint) -> Void
    let onExit: () -> Void
    let onClick: (CGPoint) -> Void

    func makeNSView(context: Context) -> TrackingNSView {
        let view = TrackingNSView()
        view.configure(enabled: enabled, plotFrame: plotFrame, onMove: onMove, onExit: onExit, onClick: onClick)
        return view
    }

    func updateNSView(_ nsView: TrackingNSView, context: Context) {
        nsView.configure(enabled: enabled, plotFrame: plotFrame, onMove: onMove, onExit: onExit, onClick: onClick)
    }

    static func dismantleNSView(_ nsView: TrackingNSView, coordinator: ()) {
        nsView.teardown(clearCallbacks: true)
    }

    @MainActor
    final class TrackingNSView: NSView {
        private var enabled = false
        private var plotFrame: CGRect = .zero
        private var onMove: ((CGPoint) -> Void)?
        private var onExit: (() -> Void)?
        private var onClick: ((CGPoint) -> Void)?
        private var trackingArea: NSTrackingArea?
        private var pointerInside = false

        private static let horizontalSlop: CGFloat = 6
        private static let verticalSlop: CGFloat = 4

        override var isFlipped: Bool { true }

        private var paddedPlotFrame: CGRect {
            plotFrame.insetBy(dx: -Self.horizontalSlop, dy: -Self.verticalSlop)
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            enabled
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard enabled else { return nil }
            let local = convert(point, from: superview)
            return paddedPlotFrame.contains(local) ? self : nil
        }

        func configure(
            enabled: Bool,
            plotFrame: CGRect,
            onMove: @escaping (CGPoint) -> Void,
            onExit: @escaping () -> Void,
            onClick: @escaping (CGPoint) -> Void
        ) {
            let wasEnabled = self.enabled
            self.enabled = enabled
            self.plotFrame = plotFrame
            self.onMove = onMove
            self.onExit = onExit
            self.onClick = onClick
            if wasEnabled && !enabled && pointerInside {
                pointerInside = false
                let exit = onExit
                DispatchQueue.main.async { exit() }
            }
        }

        func teardown(clearCallbacks: Bool) {
            if let existing = trackingArea {
                removeTrackingArea(existing)
                trackingArea = nil
            }
            let exit = pointerInside ? onExit : nil
            pointerInside = false
            if clearCallbacks {
                onMove = nil
                onExit = nil
                onClick = nil
            }
            if let exit {
                DispatchQueue.main.async { exit() }
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                teardown(clearCallbacks: false)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            handlePointer(event)
        }

        override func mouseMoved(with event: NSEvent) {
            handlePointer(event)
        }

        override func mouseExited(with event: NSEvent) {
            if pointerInside {
                pointerInside = false
                onExit?()
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard enabled else {
                super.mouseDown(with: event)
                return
            }
            let point = convert(event.locationInWindow, from: nil)
            if paddedPlotFrame.contains(point) {
                onClick?(point)
            } else {
                super.mouseDown(with: event)
            }
        }

        private func handlePointer(_ event: NSEvent) {
            guard enabled else {
                if pointerInside {
                    pointerInside = false
                    onExit?()
                }
                return
            }
            let point = convert(event.locationInWindow, from: nil)
            if paddedPlotFrame.contains(point) {
                pointerInside = true
                onMove?(point)
            } else if pointerInside {
                pointerInside = false
                onExit?()
            }
        }
    }
}
