import SwiftUI
import HeatWatchCore

/// ColorScheme-adaptive tones so light-mode legend swatches never stay stuck on dark-mode tints.
enum LegendTone {
    case emerald, amber, coral, crimson, sky, lowBar, neutral

    func color(_ scheme: ColorScheme) -> Color {
        switch self {
        case .emerald: return Theme.emerald(scheme)
        case .amber: return Theme.amber(scheme)
        case .coral: return Theme.coral(scheme)
        case .crimson: return Theme.crimson(scheme)
        case .sky: return Theme.sky(scheme)
        case .lowBar: return Theme.lowBar(scheme)
        case .neutral: return Theme.neutralBar(scheme)
        }
    }
}

/// A legend mark that matches what the panel draws.
enum LegendKey {
    case text(String)
    case swatch(LegendTone)
    case dot(LegendTone)
    case line(LegendTone, dashed: Bool)
    case tick
}

struct LiveMetric: Identifiable {
    let label: String
    let value: String
    let tone: LegendTone?
    var id: String { label }
}

struct StateRow: Identifiable {
    let name: String
    let detail: String
    let tone: LegendTone
    let isCurrent: Bool
    var id: String { name }
}

/// A reading explanation with optional structured metrics, states, scale, and per-sensor breakdown.
struct Explanation {
    var title: String
    var body: String
    var metrics: [LiveMetric] = []
    var states: [StateRow] = []
    var legend: [(LegendKey, String)] = []
    var note: String?
    var scale: HeatScale?
    var value: Double?
    var sensors: [SensorReading] = []
    var temperatureUnit: TemperatureUnit = .celsius
}

enum Explain {
    private static func thermalTone(_ state: ThermalPressure) -> LegendTone? {
        switch state {
        case .warm: return .amber
        case .high: return .coral
        case .critical: return .crimson
        case .normal, .unknown: return nil
        }
    }

    private static func memoryTone(_ pressure: MemoryPressure) -> LegendTone? {
        switch pressure {
        case .warning: return .amber
        case .critical: return .crimson
        case .normal, .unavailable: return nil
        }
    }

    static func state(_ snapshot: Snapshot) -> Explanation {
        var metrics: [LiveMetric] = [
            LiveMetric(label: "Thermal", value: snapshot.thermalState.rawValue, tone: thermalTone(snapshot.thermalState)),
            LiveMetric(label: "Memory", value: snapshot.memoryPressure.rawValue, tone: memoryTone(snapshot.memoryPressure))
        ]
        if let watts = snapshot.systemPowerWatts {
            metrics.append(LiveMetric(label: "Power", value: String(format: "%.1f W", watts), tone: nil))
        }
        let current = snapshot.thermalState
        let states: [StateRow] = [
            StateRow(name: "Normal", detail: "No thermal throttling.", tone: .emerald, isCurrent: current == .normal),
            StateRow(name: "Warm", detail: "Fans spin faster; light throttling possible.", tone: .amber, isCurrent: current == .warm),
            StateRow(name: "High", detail: "Clocks scale back; heavy tasks slow down.", tone: .coral, isCurrent: current == .high),
            StateRow(name: "Critical", detail: "Severe throttling; pause heavy work to cool.", tone: .crimson, isCurrent: current == .critical)
        ]
        let status = ThermalAssessment.status(for: snapshot)
        return Explanation(
            title: "System pressure",
            body: "Reported by macOS. Elevated thermal pressure overrides temperature bands.",
            metrics: metrics,
            states: states,
            note: status.guidance
        )
    }

    static func freshness(age: Int) -> Explanation {
        Explanation(title: "Stale reading",
                    body: "Last updated \(age)s ago. Normally refreshes every 5–10s.")
    }

    static func cpu(_ snapshot: Snapshot, unit: TemperatureUnit) -> Explanation {
        let cpuSensors = snapshot.sensors.filter { $0.group == "CPU" }
        var note = snapshot.chip
        if snapshot.cpuCores > 0 {
            if snapshot.performanceCores > 0 || snapshot.efficiencyCores > 0 {
                note += " · \(snapshot.cpuCores) cores (\(snapshot.performanceCores)P+\(snapshot.efficiencyCores)E)"
            } else {
                note += " · \(snapshot.cpuCores) cores"
            }
        }
        return Explanation(title: "CPU", body: "Mean of available curated CPU core sensors.",
                           note: note, scale: .cpu, value: snapshot.cpuTemperature,
                           sensors: cpuSensors, temperatureUnit: unit)
    }

    static func peak(_ snapshot: Snapshot, unit: TemperatureUnit) -> Explanation {
        let hottest = snapshot.sensors.filter { $0.group == "CPU" }.max { $0.value < $1.value }
        var metrics: [LiveMetric] = []
        if let hottest {
            let tone: LegendTone = {
                switch HeatScale.cpu.band(for: hottest.value).tone {
                case .low: return .neutral
                case .mid: return .amber
                case .high: return .coral
                }
            }()
            metrics = [
                LiveMetric(label: "Sensor", value: hottest.name, tone: nil),
                LiveMetric(label: "Reading", value: unit.format(hottest.value, decimals: 1, includeUnit: true), tone: tone)
            ]
        }
        return Explanation(
            title: "Peak core",
            body: "Hottest individual CPU die sensor right now.",
            metrics: metrics,
            note: hottest.map { "SMC sensor key: \($0.key)" }
        )
    }

    static func trend(minutes: Int, slope: Double?, unit: TemperatureUnit) -> Explanation {
        let slopeNote = slope.map { "Recent 1-minute slope: \(unit.formatSlope($0))" }
        return Explanation(title: "Last \(minutes) minutes",
                           body: "In-memory temperature history. The vertical scale adapts to recent readings.",
                           legend: [(.line(.amber, dashed: false), "CPU average"),
                                    (.line(.sky, dashed: true), "GPU average")],
                           note: slopeNote)
    }

    static func gpu(_ snapshot: Snapshot, unit: TemperatureUnit) -> Explanation {
        let gpuSensors = snapshot.sensors.filter { $0.group == "GPU" }
        return Explanation(title: "GPU", body: "Mean GPU sensor temperature.",
                           note: snapshot.gpuUsage.map { "Driver utilization \(Int($0.rounded()))%" },
                           scale: .gpu, value: snapshot.gpuTemperature,
                           sensors: gpuSensors, temperatureUnit: unit)
    }

    static func battery(_ snapshot: Snapshot, unit: TemperatureUnit) -> Explanation {
        var notes: [String] = []
        if snapshot.charging == true { notes.append("Charging") }
        if let watts = snapshot.systemPowerWatts {
            notes.append(String(format: "System power %.1f W", watts))
        }
        return Explanation(title: "Battery", body: "Battery cell temperature.",
                           note: notes.isEmpty ? nil : notes.joined(separator: " · "),
                           scale: .battery, value: snapshot.batteryTemperature,
                           temperatureUnit: unit)
    }

    static func fan(value: Double?, minimum: Double?, maximum: Double?, count: Int?) -> Explanation {
        if count == 0 && value == nil {
            return Explanation(title: "Fanless", body: "Cools passively through the enclosure.")
        }
        let boundsNote = minimum.flatMap { minimum in
            maximum.map { "Range \(Int(minimum.rounded()))–\(Int($0.rounded())) rpm" }
        }
        return Explanation(title: "Fan",
                           body: "Controlled by macOS. HeatWatch only reads it.",
                           note: value == 0 ? "Reports 0 RPM. macOS stops the fan during light use." : boundsNote,
                           scale: .fan(minimum: minimum, maximum: maximum),
                           value: value)
    }

    static func contributors(_ snapshot: Snapshot, normalized: Bool) -> Explanation {
        let coreNote = normalized && snapshot.cpuCores > 0
            ? "100% = full \(snapshot.cpuCores)-core chip"
            : "One full core"
        return Explanation(title: "Likely contributors",
                           body: "Apps groups bundle helpers. Trees attributes CLI subprocesses to their launching app. Procs shows individual PIDs.",
                           legend: [(.swatch(.lowBar), "User app under 20%"),
                                    (.swatch(.amber), "20–60%"),
                                    (.swatch(.coral), "60% or more"),
                                    (.swatch(.neutral), "macOS system"),
                                    (.text("100%"), coreNote)],
                           note: snapshot.explanation)
    }

    static let collecting = Explanation(title: "Collecting baseline",
                                        body: "Needs about 15s of sustained CPU samples before naming likely contributors.")

    static let about = Explanation(
        title: "About HeatWatch",
        body: "Native macOS monitor using system frameworks only. Reads chip sensors without root, never changes fans, and never inspects command lines.",
        note: "Use the copy menu at the bottom-left to share compact AI, redacted, or full JSON."
    )
}

@MainActor
final class HoverState: ObservableObject {
    @Published var hovering = false
}

@MainActor
private final class ExplanationState: ObservableObject {
    @Published var shown = false
}

@MainActor
private final class PopoverRevealState: ObservableObject {
    @Published var visible = false
}

struct OriginPopoverReveal: ViewModifier {
    let edge: Edge
    @StateObject private var state = PopoverRevealState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var anchor: UnitPoint {
        switch edge {
        case .bottom: return .top
        case .top: return .bottom
        case .leading: return .trailing
        case .trailing: return .leading
        }
    }

    private var startOffset: CGSize {
        guard !reduceMotion else { return .zero }
        switch edge {
        case .bottom: return CGSize(width: 0, height: -4)
        case .top: return CGSize(width: 0, height: 4)
        case .leading: return CGSize(width: 4, height: 0)
        case .trailing: return CGSize(width: -4, height: 0)
        }
    }

    func body(content: Content) -> some View {
        let scale: CGFloat = (state.visible || reduceMotion) ? 1.0 : 0.95
        let offset: CGSize = state.visible ? .zero : startOffset
        content
            .scaleEffect(scale, anchor: anchor)
            .offset(offset)
            .opacity(state.visible ? 1 : 0)
            .onAppear {
                withAnimation(reduceMotion ? Motion.reducedFade : Motion.popover) {
                    state.visible = true
                }
            }
            .onDisappear {
                state.visible = false
            }
    }
}

private struct Explainer: ViewModifier {
    let explanation: Explanation
    let edge: Edge
    @StateObject private var state = ExplanationState()

    func body(content: Content) -> some View {
        Button { state.shown.toggle() } label: {
            content.contentShape(Rectangle())
        }
        .buttonStyle(PressButtonStyle(pressedScale: 0.985))
        .accessibilityHint("Show \(explanation.title) details")
        .popover(isPresented: $state.shown, arrowEdge: edge) {
            ExplanationCard(explanation: explanation, edge: edge)
        }
    }
}

private struct ExplanationCard: View {
    let explanation: Explanation
    let edge: Edge
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ExplanationContent(explanation: explanation)
            .modifier(OriginPopoverReveal(edge: edge))
            .presentationBackground(Theme.raised(scheme))
    }
}

private struct ExplanationContent: View {
    let explanation: Explanation
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale

    private var legendKeyWidth: CGFloat {
        for (key, _) in explanation.legend {
            if case .text = key { return 38 }
        }
        for (key, _) in explanation.legend {
            switch key {
            case .line, .tick, .swatch: return 20
            case .dot, .text: break
            }
        }
        return 12
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(explanation.title)
                    .font(TypeRamp.popoverTitle)
                    .tracking(TypeRamp.popoverTitleTracking)
                    .foregroundStyle(.primary)
                Text(explanation.body)
                    .font(TypeRamp.popoverBody)
                    .foregroundStyle(Theme.mutedText(scheme))
                    .lineSpacing(3.5)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !explanation.metrics.isEmpty {
                MetricsStrip(metrics: explanation.metrics)
            }
            if !explanation.states.isEmpty {
                StateGuide(states: explanation.states)
            }
            if let scale = explanation.scale {
                ScaleGuide(scale: scale, value: explanation.value, unit: explanation.temperatureUnit)
            }
            if !explanation.sensors.isEmpty {
                SensorBreakdown(
                    sensors: explanation.sensors,
                    scale: explanation.scale ?? .cpu,
                    unit: explanation.temperatureUnit
                )
            }
            if !explanation.legend.isEmpty {
                let keyWidth = legendKeyWidth
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(explanation.legend.indices, id: \.self) { index in
                        let (key, meaning) = explanation.legend[index]
                        HStack(spacing: 9) {
                            keyView(key).frame(width: keyWidth, alignment: .center)
                            Text(meaning)
                                .font(TypeRamp.popoverBody)
                                .foregroundStyle(.primary)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.popoverWell(scheme),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            if explanation.scale?.source != nil || explanation.note != nil {
                VStack(alignment: .leading, spacing: 6) {
                    Rectangle()
                        .fill(Theme.divider(scheme))
                        .frame(height: Theme.hairline(displayScale))
                        .padding(.bottom, 4)
                    if let source = explanation.scale?.source {
                        Text(source)
                            .font(TypeRamp.caption)
                            .foregroundStyle(Theme.mutedText(scheme))
                    }
                    if let note = explanation.note {
                        Text(note)
                            .font(TypeRamp.caption)
                            .foregroundStyle(Theme.mutedText(scheme))
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 304, alignment: .leading)
        .padding(16)
    }

    @ViewBuilder
    private func keyView(_ key: LegendKey) -> some View {
        switch key {
        case .text(let label):
            Text(label)
                .font(TypeRamp.caption.monospaced().weight(.medium))
                .fixedSize()
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(Theme.hoverFill(scheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        case .swatch(let tone):
            RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(tone.color(scheme)).frame(width: 14, height: 8)
        case .dot(let tone):
            Circle().fill(tone.color(scheme)).frame(width: 7, height: 7)
        case .line(let tone, let dashed):
            Path { path in
                path.move(to: CGPoint(x: 0, y: 1))
                path.addLine(to: CGPoint(x: 18, y: 1))
            }
            .stroke(tone.color(scheme), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: dashed ? [3, 2] : []))
            .frame(width: 18, height: 2)
        case .tick:
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track(scheme)).frame(width: 18, height: 4)
                Rectangle().fill(Color.primary.opacity(0.6)).frame(width: 1.5, height: 8).offset(x: 9)
            }
        }
    }
}

private struct MetricsStrip: View {
    let metrics: [LiveMetric]
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(metrics.enumerated()), id: \.element.id) { index, metric in
                if index > 0 {
                    Rectangle()
                        .fill(Theme.divider(scheme))
                        .frame(width: Theme.hairline(displayScale))
                        .padding(.vertical, 2)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(metric.label)
                        .font(TypeRamp.caption)
                        .foregroundStyle(Theme.mutedText(scheme))
                    Text(metric.value)
                        .font(TypeRamp.mono)
                        .foregroundStyle(metric.tone?.color(scheme) ?? Color.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, index == 0 ? 0 : 10)
                .padding(.trailing, index == metrics.count - 1 ? 0 : 10)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.popoverWell(scheme),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct StateGuide: View {
    let states: [StateRow]
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(states) { row in
                HStack(alignment: .center, spacing: 10) {
                    Capsule()
                        .fill(row.isCurrent ? row.tone.color(scheme) : Theme.track(scheme))
                        .frame(width: 2.5, height: 26)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name)
                            .font(TypeRamp.popoverBody.weight(row.isCurrent ? .semibold : .medium))
                            .foregroundStyle(row.isCurrent ? Color.primary : Theme.mutedText(scheme))
                        Text(row.detail)
                            .font(TypeRamp.caption)
                            .foregroundStyle(Theme.mutedText(scheme))
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if row.isCurrent {
                        Text("Now")
                            .font(TypeRamp.monoSmall.weight(.semibold))
                            .foregroundStyle(.primary)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(row.isCurrent ? Theme.popoverHighlight(scheme) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
    }
}

private struct SensorBreakdown: View {
    let sensors: [SensorReading]
    let scale: HeatScale
    let unit: TemperatureUnit
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let sorted = sensors.sorted { $0.value > $1.value }
        let columns = [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)]
        VStack(alignment: .leading, spacing: 8) {
            Rectangle()
                .fill(Theme.divider(scheme))
                .frame(height: Theme.hairline(displayScale))
                .padding(.bottom, 2)
            Text("Live die sensors (\(sorted.count))")
                .font(TypeRamp.caption.weight(.medium))
                .foregroundStyle(Theme.mutedText(scheme))
            LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                ForEach(sorted) { sensor in
                    let tone = scale.band(for: sensor.value).tone
                    HStack(spacing: 4) {
                        Text(shortName(sensor))
                            .font(TypeRamp.caption)
                            .foregroundStyle(Theme.mutedText(scheme))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(unit.format(sensor.value, decimals: 0))
                            .font(TypeRamp.monoSmall.weight(tone == .high ? .semibold : .regular))
                            .foregroundStyle(tone == .high ? Theme.coral(scheme) : Color.primary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func shortName(_ sensor: SensorReading) -> String {
        sensor.name
            .replacingOccurrences(of: "Efficiency sensor ", with: "E")
            .replacingOccurrences(of: "Performance sensor ", with: "P")
            .replacingOccurrences(of: "Graphics sensor ", with: "GPU ")
            .replacingOccurrences(of: "CPU ", with: "")
    }
}

private struct ScaleGuide: View {
    let scale: HeatScale
    let value: Double?
    let unit: TemperatureUnit
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let current = value.map(scale.band(for:))
        VStack(alignment: .leading, spacing: 10) {
            RangeBar(scale: scale, value: value, labeled: true, thickness: 6)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(scale.bands) { band in
                    let isCurrent = band.id == current?.id
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(band.swatch(scheme))
                            .frame(width: 10, height: 10)
                            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(band.name)
                                    .font(TypeRamp.popoverBody.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(scale.rangeText(band, temperatureUnit: unit))
                                    .font(TypeRamp.monoSmall)
                                    .foregroundStyle(Theme.mutedText(scheme))
                            }
                            Text(band.scenario)
                                .font(TypeRamp.caption)
                                .foregroundStyle(Theme.mutedText(scheme))
                                .lineSpacing(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        if isCurrent, let value {
                            Text("Now \(scale.formatValue(value, temperatureUnit: unit))")
                                .font(TypeRamp.monoSmall.weight(.semibold))
                                .foregroundStyle(.primary)
                                .fixedSize()
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(isCurrent ? Theme.popoverHighlight(scheme) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
        }
    }
}

extension View {
    func explainer(_ explanation: Explanation, edge: Edge = .bottom) -> some View {
        modifier(Explainer(explanation: explanation, edge: edge))
    }
}
