import SwiftUI
import HeatWatchCore

/// ColorScheme-adaptive tones so light-mode legend swatches never stay stuck on dark-mode tints.
enum LegendTone {
    case emerald, amber, coral, crimson, sky, lowBar, neutral

    static func memoryAlert(_ pressure: MemoryPressure) -> LegendTone? {
        switch pressure {
        case .warning: return .amber
        case .critical: return .crimson
        case .normal, .unavailable: return nil
        }
    }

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

    /// The brighter color that bars and lines use, so a legend mark matches the panel.
    func markColor(_ scheme: ColorScheme) -> Color {
        switch self {
        case .amber: return Theme.amberFill(scheme)
        case .coral: return Theme.coralFill(scheme)
        default: return color(scheme)
        }
    }

    var hue: SignalHue? {
        switch self {
        case .emerald: return .emerald
        case .amber: return .amber
        case .coral: return .coral
        case .crimson: return .crimson
        case .sky: return .sky
        case .lowBar, .neutral: return nil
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
    /// Tinted icon tag, as drawn on the chart and in the header chips.
    case icon(String, LegendTone)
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
    var memory: MemoryDetail?
    /// Shows the legend up front instead of inside Details.
    var legendUpFront = false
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

    static func state(_ snapshot: Snapshot) -> Explanation {
        var metrics: [LiveMetric] = [
            LiveMetric(label: "Thermal", value: snapshot.thermalState.rawValue, tone: thermalTone(snapshot.thermalState)),
            LiveMetric(label: "Memory", value: snapshot.memoryPressure.rawValue, tone: LegendTone.memoryAlert(snapshot.memoryPressure))
        ]
        if let watts = snapshot.systemPowerWatts, watts.isFinite {
            metrics.append(LiveMetric(label: "Power", value: String(format: "%.1f W", watts), tone: nil))
        }
        let current = snapshot.thermalState
        let states: [StateRow] = [
            StateRow(name: "Normal", detail: "No throttling.", tone: .emerald, isCurrent: current == .normal),
            StateRow(name: "Warm", detail: "Light throttling possible.", tone: .amber, isCurrent: current == .warm),
            StateRow(name: "High", detail: "Heavy tasks slow down.", tone: .coral, isCurrent: current == .high),
            StateRow(name: "Critical", detail: "Severe throttling.", tone: .crimson, isCurrent: current == .critical)
        ]
        let status = ThermalAssessment.status(for: snapshot)
        let body: String = {
            switch current {
            case .normal: return "macOS is not throttling the chip."
            case .warm: return "macOS may slow the chip a little."
            case .high: return "macOS is slowing the chip to cool it."
            case .critical: return "macOS is slowing the chip hard."
            case .unknown: return "macOS heat pressure is unavailable."
            }
        }()
        return Explanation(
            title: "System pressure",
            body: body,
            metrics: metrics,
            states: states,
            note: status.guidance
        )
    }

    /// Clock time of a sample, so every reading can say when it was taken.
    static func sampleTime(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .standard)
    }

    static func freshness(age: Int, sampleDate: Date) -> Explanation {
        Explanation(title: "Stale reading",
                    body: "No new reading for \(age)s. Right-click the menu-bar icon and choose Refresh now.",
                    metrics: [LiveMetric(label: "Sampled", value: sampleTime(sampleDate), tone: .amber)])
    }

    static func cpu(_ snapshot: Snapshot, unit: TemperatureUnit) -> Explanation {
        let cpuSensors = snapshot.sensors.filter { $0.group == "CPU" && ThermalAssessment.validTemperature($0.value) != nil }
        var note = snapshot.chip
        if snapshot.cpuCores > 0 {
            if snapshot.performanceCores > 0 || snapshot.efficiencyCores > 0 {
                note += " · \(snapshot.cpuCores) cores (\(snapshot.performanceCores)P+\(snapshot.efficiencyCores)E)"
            } else {
                note += " · \(snapshot.cpuCores) cores"
            }
        }
        return Explanation(title: "CPU temperature", body: "Average of the CPU core sensors.",
                           metrics: [LiveMetric(label: "Sampled", value: sampleTime(snapshot.date), tone: nil)],
                           note: note, scale: .cpu, value: ThermalAssessment.validTemperature(snapshot.cpuTemperature),
                           sensors: cpuSensors, temperatureUnit: unit)
    }

    static func peak(_ snapshot: Snapshot, unit: TemperatureUnit) -> Explanation {
        let hottest = snapshot.sensors
            .filter { $0.group == "CPU" && ThermalAssessment.validTemperature($0.value) != nil }
            .max { $0.value < $1.value }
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
        metrics.append(LiveMetric(label: "Sampled", value: sampleTime(snapshot.date), tone: nil))
        return Explanation(
            title: "Hottest core",
            body: "The hottest CPU sensor now, not a session high.",
            metrics: metrics,
            note: hottest.map { "Sensor key \($0.key)" }
        )
    }

    static func trend(minutes: Int, slope: Double?, unit: TemperatureUnit) -> Explanation {
        let metrics = slope.flatMap { $0.isFinite ? $0 : nil }
            .map { [LiveMetric(label: "Change per minute", value: unit.formatSlope($0), tone: nil)] } ?? []
        return Explanation(title: "Last \(minutes) minutes",
                           body: "Hover the chart to see past readings.",
                           metrics: metrics,
                           legend: [(.line(.amber, dashed: false), "CPU average"),
                                    (.line(.sky, dashed: true), "GPU average"),
                                    (.icon("thermometer.medium", .coral), "Heat pressure raised"),
                                    (.icon("memorychip", .amber), "Memory pressure raised")],
                           legendUpFront: true)
    }

    static func gpu(_ snapshot: Snapshot, unit: TemperatureUnit) -> Explanation {
        let gpuSensors = snapshot.sensors.filter { $0.group == "GPU" && ThermalAssessment.validTemperature($0.value) != nil }
        var notes: [String] = []
        if let usage = snapshot.gpuUsage, usage.isFinite {
            let pct = Int(max(0, min(100, usage)).rounded())
            notes.append("GPU load \(pct)%")
        }
        let topGPU = snapshot.contributors
            .filter { $0.gpuPercent.isFinite && $0.gpuPercent >= 1.0 }
            .sorted { $0.gpuPercent > $1.gpuPercent }
            .prefix(3)
        if !topGPU.isEmpty {
            let list = topGPU.map {
                let pct = Int(max(0, min(9999, $0.gpuPercent)).rounded())
                return "\($0.name) (\(pct)%)"
            }.joined(separator: ", ")
            notes.append("Likely contributors: \(list)")
        }
        return Explanation(title: "GPU temperature", body: "Average of the GPU sensors.",
                           note: notes.isEmpty ? nil : notes.joined(separator: " · "),
                           scale: .gpu, value: ThermalAssessment.validTemperature(snapshot.gpuTemperature),
                           sensors: gpuSensors, temperatureUnit: unit)
    }

    static func battery(_ snapshot: Snapshot, unit: TemperatureUnit) -> Explanation {
        var notes: [String] = []
        if snapshot.charging == true { notes.append("Charging") }
        if let watts = snapshot.systemPowerWatts, watts.isFinite {
            notes.append(String(format: "System power %.1f W", watts))
        }
        return Explanation(title: "Battery", body: "Battery cell temperature.",
                           note: notes.isEmpty ? nil : notes.joined(separator: " · "),
                           scale: .battery, value: ThermalAssessment.validTemperature(snapshot.batteryTemperature),
                           temperatureUnit: unit)
    }

    static func fan(value: Double?, minimum: Double?, maximum: Double?, count: Int?) -> Explanation {
        let safeValue = value.flatMap { $0.isFinite ? max(0, $0) : nil }
        if count == 0 && safeValue == nil {
            return Explanation(title: "Fanless", body: "This Mac cools without a fan.")
        }
        let boundsNote: String? = {
            guard let minimum, let maximum, minimum.isFinite, maximum.isFinite,
                  minimum >= 0, maximum >= minimum, maximum <= 100_000 else { return nil }
            return "Range \(Int(minimum.rounded()))–\(Int(maximum.rounded())) rpm"
        }()
        return Explanation(title: "Fan",
                           body: "macOS controls the fan.",
                           note: safeValue == 0 ? "0 rpm. macOS stops the fan in light use." : boundsNote,
                           scale: .fan(minimum: minimum, maximum: maximum),
                           value: safeValue)
    }

    static func contributors(_ snapshot: Snapshot, normalized: Bool) -> Explanation {
        let coreNote: String
        if normalized && snapshot.cpuCores > 0 {
            coreNote = "All \(snapshot.cpuCores) cores busy"
        } else if snapshot.cpuCores > 0 {
            coreNote = "One core busy (max \(snapshot.cpuCores * 100)%)"
        } else {
            coreNote = "One core busy"
        }
        let midLabel = normalized ? "20–60% of one core" : "20–60% CPU"
        let highLabel = normalized ? "60%+ of one core" : "60% CPU or more"
        return Explanation(title: "Likely contributors",
                           body: "Top CPU users. Likely heat sources, not proven causes.",
                           legend: [(.text("Apps"), "Apps with their helpers"),
                                    (.text("Trees"), "Tools under their launcher"),
                                    (.text("Procs"), "Single processes"),
                                    (.text("Agents"), "AI tools and local models"),
                                    (.swatch(.amber), midLabel),
                                    (.swatch(.coral), highLabel),
                                    (.swatch(.neutral), "macOS system"),
                                    (.text("100%"), coreNote)],
                           note: snapshot.explanation)
    }

    static let collecting = Explanation(title: "Collecting baseline",
                                        body: "Likely contributors appear after about 15 seconds.")

    static let about = Explanation(
        title: "About HeatWatch",
        body: "Reads chip sensors without admin rights. Never changes fans or reads command lines.",
        note: "Copy exports a JSON reading. Its menu has redacted and full options."
    )
}

enum PopoverID: Hashable {
    case cpu, peak, state, freshness, trend, gpu, battery, fan, contributors, collecting, about, settings, memory
    case agentAdvisor(String)
    case workload(String)
}

@MainActor
final class PopoverCoordinator: ObservableObject {
    static let skipRevealWindowSeconds: Double = 0.30

    @Published var active: PopoverID? = nil
    private(set) var openedFromKeyboard = false
    private var lastClosedAt: Double = -.infinity
    private var switchingDirect = false

    var isAnyOpen: Bool { active != nil }

    func isPresented(_ id: PopoverID) -> Bool {
        active == id
    }

    var shouldSkipRevealAnimation: Bool {
        openedFromKeyboard
            || switchingDirect
            || (MonotonicClock.nowSeconds() - lastClosedAt) < Self.skipRevealWindowSeconds
    }

    func binding(for id: PopoverID) -> Binding<Bool> {
        Binding(
            get: { self.active == id },
            set: { isPresented in
                if isPresented {
                    self.open(id, fromKeyboard: false)
                } else if self.active == id {
                    self.closeCurrent()
                }
            }
        )
    }

    func open(_ id: PopoverID, fromKeyboard: Bool = false) {
        let wasOtherOpen = active != nil && active != id
        switchingDirect = wasOtherOpen
        openedFromKeyboard = fromKeyboard
        if wasOtherOpen {
            lastClosedAt = MonotonicClock.nowSeconds()
        }
        active = id
    }

    func toggle(_ id: PopoverID, fromKeyboard: Bool = false) {
        if active == id {
            closeCurrent()
        } else {
            open(id, fromKeyboard: fromKeyboard)
        }
    }

    func dismissIfActive(_ id: PopoverID) {
        guard active == id else { return }
        closeCurrent()
    }

    func dismissAll() {
        guard active != nil else { return }
        closeCurrent()
    }

    private func closeCurrent() {
        active = nil
        openedFromKeyboard = false
        switchingDirect = false
        lastClosedAt = MonotonicClock.nowSeconds()
    }
}

private struct ControlPressedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var isControlPressed: Bool {
        get { self[ControlPressedKey.self] }
        set { self[ControlPressedKey.self] = newValue }
    }
}

private struct StationaryPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .environment(\.isControlPressed, configuration.isPressed)
    }
}

@MainActor
final class HoverState: ObservableObject {
    @Published var hovering = false
}

@MainActor
private final class PopoverRevealState: ObservableObject {
    @Published var visible = false
}

struct OriginPopoverReveal: ViewModifier {
    let edge: Edge
    var skipAnimation = false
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
        let shown = skipAnimation || state.visible
        let scale: CGFloat = (shown || reduceMotion) ? 1.0 : 0.95
        let offset: CGSize = shown ? .zero : startOffset
        content
            .scaleEffect(scale, anchor: anchor)
            .offset(offset)
            .opacity(shown ? 1 : 0)
            .onAppear {
                if skipAnimation {
                    state.visible = true
                } else {
                    withAnimation(reduceMotion ? Motion.reducedFade : Motion.popover) {
                        state.visible = true
                    }
                }
            }
            .onDisappear {
                state.visible = false
            }
    }
}

enum ExplainerHoverStyle {
    case none
    /// Tight fill for short text targets.
    case pill
    /// Faint, wider fill for large targets such as the hero reading.
    case soft
}

private struct CoordinatedExplainer: ViewModifier {
    let title: String
    let buildExplanation: () -> Explanation
    let id: PopoverID
    let edge: Edge
    let hoverStyle: ExplainerHoverStyle
    let pressedScale: CGFloat
    @EnvironmentObject private var popovers: PopoverCoordinator
    @StateObject private var hover = HoverState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let isOpen = popovers.isPresented(id)
        let trigger = Button {
            popovers.toggle(id, fromKeyboard: false)
        } label: {
            content
                .background {
                    switch hoverStyle {
                    case .pill:
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill((hover.hovering || isOpen) ? Theme.hoverFill(scheme) : Color.clear)
                            .padding(.horizontal, -6)
                            .padding(.vertical, -2)
                            .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: hover.hovering || isOpen)
                    case .soft:
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill((hover.hovering || isOpen) ? Theme.softHover(scheme) : Color.clear)
                            .padding(.horizontal, -8)
                            .padding(.vertical, -3)
                            .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: hover.hovering || isOpen)
                    case .none:
                        EmptyView()
                    }
                }
                .contentShape(Rectangle())
        }

        Group {
            if pressedScale < 1.0 {
                trigger.buttonStyle(PressButtonStyle(pressedScale: pressedScale))
            } else {
                trigger.buttonStyle(StationaryPressButtonStyle())
            }
        }
        .onHover { hovering in
            if hoverStyle != .none {
                hover.hovering = hovering
            }
        }
        .onDisappear {
            hover.hovering = false
            popovers.dismissIfActive(id)
        }
        .accessibilityHint(isOpen ? "Hide \(title) details" : "Show \(title) details")
        .popover(isPresented: popovers.binding(for: id), arrowEdge: edge) {
            ExplanationCard(
                explanation: buildExplanation(),
                edge: edge,
                skipAnimation: popovers.shouldSkipRevealAnimation
            )
        }
    }
}

private struct ExplanationCard: View {
    let explanation: Explanation
    let edge: Edge
    var skipAnimation = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ExplanationContent(explanation: explanation)
            .modifier(OriginPopoverReveal(edge: edge, skipAnimation: skipAnimation))
            .presentationBackground(Theme.raised(scheme))
    }
}

@MainActor
private final class DisclosureBox: ObservableObject {
    @Published var expanded = false
}

/// Popover layout: title, one-line summary, key numbers, and one primary visual.
/// Reference text, bands, sensor lists, and notes stay in a collapsed Details section.
private struct ExplanationContent: View {
    let explanation: Explanation
    @StateObject private var disclosure = DisclosureBox()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var legendKeyWidth: CGFloat {
        for (key, _) in explanation.legend {
            if case .text = key { return 50 }
        }
        for (key, _) in explanation.legend {
            switch key {
            case .line, .tick, .swatch, .icon: return 20
            case .dot, .text: break
            }
        }
        return 12
    }

    private var hasDetails: Bool {
        !explanation.states.isEmpty
            || explanation.scale != nil
            || !explanation.sensors.isEmpty
            || (!explanation.legend.isEmpty && !explanation.legendUpFront)
            || explanation.note != nil
            || explanation.memory?.hasDetails == true
    }

    var body: some View {
        let isMemory = explanation.memory != nil
        VStack(alignment: .leading, spacing: isMemory ? 16 : 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(explanation.title)
                    .font(TypeRamp.popoverTitle)
                    .tracking(TypeRamp.popoverTitleTracking)
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
                if !explanation.body.isEmpty {
                    wrapping(Text(explanation.body))
                        .font(TypeRamp.popoverBody)
                        .monospacedDigit()
                        .foregroundStyle(Theme.mutedText(scheme))
                        .lineSpacing(2.5)
                }
            }

            if !explanation.metrics.isEmpty {
                MetricsStrip(metrics: explanation.metrics)
            }
            if let memory = explanation.memory {
                MemoryBreakdown(detail: memory, part: .summary)
            }
            if let scale = explanation.scale {
                RangeBar(scale: scale, value: explanation.value, labeled: true, thickness: 6)
            }
            if !explanation.legend.isEmpty && explanation.legendUpFront {
                legendWell
            }

            if hasDetails {
                detailsToggle
                if disclosure.expanded {
                    details
                        .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(isMemory ? 16 : 14)
        .popoverOverflow(width: isMemory ? 348 : 308)
    }

    /// Wraps text to the fixed popover width. It never truncates with an ellipsis.
    private func wrapping(_ text: Text) -> some View {
        text
            .lineLimit(nil)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var detailsToggle: some View {
        Button {
            withAnimation(reduceMotion ? nil : Motion.enter) {
                disclosure.expanded.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right")
                    .font(IconSize.disclosure)
                    .rotationEffect(.degrees(disclosure.expanded ? 90 : 0))
                    .accessibilityHidden(true)
                Text(disclosure.expanded ? "Hide details" : "Details")
                    .font(TypeRamp.caption.weight(.medium))
            }
            .foregroundStyle(Theme.mutedText(scheme))
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(disclosure.expanded ? "Hide details" : "Show details")
        .accessibilityValue(disclosure.expanded ? "Expanded" : "Collapsed")
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let memory = explanation.memory, memory.hasDetails {
                MemoryBreakdown(detail: memory, part: .details)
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
            if !explanation.legend.isEmpty && !explanation.legendUpFront {
                legendWell
            }
            if explanation.scale?.source != nil || explanation.note != nil {
                VStack(alignment: .leading, spacing: 5) {
                    if let source = explanation.scale?.source {
                        wrapping(Text(source))
                            .font(TypeRamp.caption)
                            .foregroundStyle(Theme.mutedText(scheme))
                            .textSelection(.enabled)
                    }
                    if let note = explanation.note {
                        wrapping(Text(note))
                            .font(TypeRamp.caption)
                            .foregroundStyle(Theme.mutedText(scheme))
                            .lineSpacing(2)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    private var legendWell: some View {
        let keyWidth = legendKeyWidth
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(explanation.legend.enumerated()), id: \.offset) { _, entry in
                let (key, meaning) = entry
                let isTextKey: Bool = {
                    if case .text = key { return true }
                    return false
                }()
                HStack(spacing: 9) {
                    keyView(key)
                        .frame(width: keyWidth, alignment: .center)
                        .accessibilityHidden(!isTextKey)
                    wrapping(Text(meaning))
                        .font(TypeRamp.caption)
                        .foregroundStyle(.primary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.popoverWell(scheme),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private func keyView(_ key: LegendKey) -> some View {
        switch key {
        case .text(let label):
            Text(label)
                .font(TypeRamp.readoutSmall.weight(.medium))
                .fixedSize()
                .padding(.horizontal, 5).padding(.vertical, 1.5)
                .background(Theme.hoverFill(scheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        case .swatch(let tone):
            RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(tone.markColor(scheme)).frame(width: 14, height: 8)
        case .dot(let tone):
            Circle().fill(tone.markColor(scheme)).frame(width: 7, height: 7)
        case .line(let tone, let dashed):
            Path { path in
                path.move(to: CGPoint(x: 0, y: 1))
                path.addLine(to: CGPoint(x: 18, y: 1))
            }
            .stroke(tone.markColor(scheme), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: dashed ? [3, 2] : []))
            .frame(width: 18, height: 2)
        case .icon(let systemImage, let tone):
            Image(systemName: systemImage)
                .font(IconSize.micro)
                .foregroundStyle(tone.color(scheme))
                .frame(width: 18, height: 15)
                .background(tone.hue.map { Theme.wash($0, scheme) } ?? Theme.hoverFill(scheme), in: Capsule(style: .continuous))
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
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(metric.label)
                        .font(TypeRamp.caption)
                        .foregroundStyle(Theme.mutedText(scheme))
                    Text(metric.value)
                        .font(TypeRamp.readout)
                        .foregroundStyle(metric.tone?.color(scheme) ?? Color.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, index == 0 ? 0 : 10)
                .padding(.trailing, index == metrics.count - 1 ? 0 : 10)
                .accessibilityElement(children: .combine)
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
                        .frame(width: 2.5)
                        .padding(.vertical, 2)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name)
                            .font(TypeRamp.popoverBody.weight(.medium))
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
                            .font(TypeRamp.readoutSmall.weight(.semibold))
                            .foregroundStyle(.primary)
                            .fixedSize()
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(row.isCurrent ? Theme.popoverHighlight(scheme) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(row.isCurrent ? .isSelected : [])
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
        let entries = sensors
            .filter { ThermalAssessment.validTemperature($0.value) != nil }
            .map { (sensor: $0, short: shortName($0)) }
            .sorted { lhs, rhs in
                let comparison = lhs.short.localizedStandardCompare(rhs.short)
                if comparison != .orderedSame {
                    return comparison == .orderedAscending
                }
                return lhs.sensor.key < rhs.sensor.key
            }
        let hottestKey = entries.max { $0.sensor.value < $1.sensor.value }?.sensor.key
        let columns = [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)]
        VStack(alignment: .leading, spacing: 8) {
            Text("Sensors (\(entries.count))")
                .font(TypeRamp.caption.weight(.medium))
                .foregroundStyle(Theme.mutedText(scheme))
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                ForEach(entries, id: \.sensor.id) { entry in
                    let sensor = entry.sensor
                    let tone = scale.band(for: sensor.value).tone
                    let isHottest = entries.count > 1 && sensor.key == hottestKey
                    let valueColor: Color = {
                        if tone == .high { return Theme.coral(scheme) }
                        if isHottest && tone == .mid { return Theme.amber(scheme) }
                        return Color.primary
                    }()
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(entry.short)
                            .font(isHottest ? TypeRamp.caption.weight(.medium) : TypeRamp.caption)
                            .foregroundStyle(isHottest ? Color.primary : Theme.mutedText(scheme))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 6)
                        Text(unit.format(sensor.value, decimals: 0))
                            .font(TypeRamp.readoutSmall.weight(isHottest ? .semibold : .medium))
                            .foregroundStyle(valueColor)
                            .fixedSize()
                    }
                    .accessibilityElement(children: .combine)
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
        let validValue = value.flatMap { $0.isFinite ? $0 : nil }
        let current = validValue.map(scale.band(for:))
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(scale.bands) { band in
                    let isCurrent = band.id == current?.id
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(band.swatch(scheme))
                            .frame(width: 10, height: 10)
                            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(band.name)
                                    .font(TypeRamp.popoverBody.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(scale.rangeText(band, temperatureUnit: unit))
                                    .font(TypeRamp.readoutSmall)
                                    .foregroundStyle(Theme.mutedText(scheme))
                            }
                            Text(band.scenario)
                                .font(TypeRamp.caption)
                                .foregroundStyle(Theme.mutedText(scheme))
                                .lineSpacing(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        if isCurrent, let validValue {
                            Text("Now \(scale.formatValue(validValue, temperatureUnit: unit))")
                                .font(TypeRamp.readoutSmall.weight(.semibold))
                                .foregroundStyle(.primary)
                                .fixedSize()
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(isCurrent ? Theme.popoverHighlight(scheme) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(isCurrent ? .isSelected : [])
                }
            }
        }
    }
}

extension View {
    func explainer(_ title: String,
                   id: PopoverID,
                   edge: Edge = .bottom,
                   hover: ExplainerHoverStyle = .none,
                   pressedScale: CGFloat = 0.985,
                   content: @escaping () -> Explanation) -> some View {
        modifier(CoordinatedExplainer(
            title: title,
            buildExplanation: content,
            id: id,
            edge: edge,
            hoverStyle: hover,
            pressedScale: pressedScale
        ))
    }
}
