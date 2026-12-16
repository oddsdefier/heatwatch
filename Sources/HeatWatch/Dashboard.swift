import AppKit
import SwiftUI
import Charts
import HeatWatchCore

@MainActor
final class PanelPresentation: ObservableObject {
    @Published var isOpen = true
    @Published var anchorX: CGFloat = 0.5
}

@MainActor
final class DashboardState: ObservableObject {
    @Published var viewMode: ContributorViewMode = .apps
    @Published var showSettings = false
    @Published var gearShortcutPressed = false
    private var gearPulseTask: Task<Void, Never>?

    /// Keyboard-triggered tab switch updates on the next frame with zero animation.
    func selectModeFromKeyboard(_ mode: ContributorViewMode) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            viewMode = mode
        }
    }

    /// Briefly shows pressed feedback (150ms) when Preferences is triggered via Cmd+, shortcut.
    func toggleSettingsFromKeyboard() {
        gearPulseTask?.cancel()
        gearShortcutPressed = true
        showSettings.toggle()
        gearPulseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            if !Task.isCancelled { self?.gearShortcutPressed = false }
        }
    }
}

@MainActor
private enum IconCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let store = NSCache<NSString, NSImage>()
        store.countLimit = 64
        return store
    }()

    static func icon(forFile path: String) -> NSImage {
        let key = path as NSString
        if let existing = cache.object(forKey: key) {
            return existing
        }
        let image = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(image, forKey: key)
        return image
    }
}

struct Dashboard: View {
    static let panelWidth: CGFloat = 416

    @ObservedObject var monitor: Monitor
    @ObservedObject var preferences: Preferences
    @ObservedObject var presentation: PanelPresentation
    @StateObject private var actions = AppActions()
    @StateObject var viewState: DashboardState
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(monitor: Monitor, viewState: DashboardState = DashboardState(),
         preferences: Preferences = .shared,
         presentation: PanelPresentation = PanelPresentation()) {
        self.monitor = monitor
        self.preferences = preferences
        self.presentation = presentation
        self._viewState = StateObject(wrappedValue: viewState)
    }

    var body: some View {
        let openScale: CGFloat = (presentation.isOpen || reduceMotion) ? 1.0 : 0.945
        let panelAnim: Animation = reduceMotion
            ? Motion.reducedFade
            : (presentation.isOpen ? Motion.enter : Motion.exit)

        VStack(spacing: 0) {
            if let observation = monitor.observation {
                content(observation)
                    .padding(Metrics.inset)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                DashboardSkeleton(active: monitor.panelVisible)
                    .padding(Metrics.inset)
                    .accessibilityLabel("Reading sensors")
            }
            Rectangle()
                .fill(Theme.divider(scheme))
                .frame(height: Theme.hairline(displayScale))
            footer
                .padding(.horizontal, Metrics.inset)
                .padding(.vertical, 10)
        }
        .frame(width: Self.panelWidth)
        .background(
            RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous)
                .fill(Theme.canvas(scheme))
        )
        .clipShape(RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous)
                .strokeBorder(Theme.panelRing(scheme), lineWidth: Theme.hairline(displayScale))
        )
        .scaleEffect(openScale, anchor: UnitPoint(x: presentation.anchorX, y: 0))
        .opacity(presentation.isOpen ? 1 : 0)
        .animation(panelAnim, value: presentation.isOpen)
        .onAppear { actions.setPanelVisible(monitor.panelVisible) }
        .onChange(of: monitor.panelVisible) { _, visible in
            actions.setPanelVisible(visible)
        }
        .focusEffectDisabled()
    }

    // MARK: Content

    private func content(_ observation: SampleObservation) -> some View {
        let snapshot = observation.snapshot
        return VStack(alignment: .leading, spacing: 0) {
            hero(snapshot)

            if let notice = snapshot.notice {
                BannerRow(tone: .warning, text: notice)
                    .padding(.top, Metrics.heroGap)
            }

            instrumentBlock(snapshot)
                .padding(.top, Metrics.heroGap)

            contributorsSection(observation)
                .padding(.top, Metrics.sectionGap)

            if let actionNotice = actions.notice {
                BannerRow(tone: actionNotice.tone, text: actionNotice.text, onHoverChanged: { hovered in
                    actions.setNoticeHovered(hovered)
                })
                .padding(.top, Metrics.cardGap)
                .transition(reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }
        }
        .animation(reduceMotion ? Motion.reducedFade : Motion.enter, value: actions.notice)
    }

    // MARK: Hero

    private func hero(_ snapshot: Snapshot) -> some View {
        let status = ThermalAssessment.status(for: snapshot)
        let unit = preferences.temperatureUnit
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("CPU")
                    .font(TypeRamp.caption.weight(.medium))
                    .tracking(0.25)
                    .foregroundStyle(Theme.mutedText(scheme))
                if let watts = snapshot.systemPowerWatts {
                    Text(String(format: "%.1f W", watts))
                        .font(TypeRamp.monoSmall)
                        .foregroundStyle(Theme.mutedText(scheme))
                        .contentTransition(.numericText(value: watts))
                        .animation(reduceMotion ? nil : Motion.number, value: watts)
                }
                if snapshot.memoryPressure == .warning || snapshot.memoryPressure == .critical {
                    Text("Mem \(snapshot.memoryPressure.rawValue.lowercased())")
                        .font(TypeRamp.caption.weight(.medium))
                        .foregroundStyle(Theme.memoryColor(snapshot.memoryPressure, scheme))
                }
                Spacer(minLength: 4)
                if monitor.panelVisible {
                    TimelineView(.periodic(from: .now, by: 1)) { timeline in
                        let age = max(0, Int(timeline.date.timeIntervalSince(snapshot.date)))
                        if age > 15 {
                            Label("\(age)s", systemImage: "clock")
                                .font(TypeRamp.monoSmall)
                                .foregroundStyle(Theme.amber(scheme))
                                .explainer(Explain.freshness(age: age))
                        }
                    }
                }
                PressurePill(state: snapshot.thermalState)
                    .explainer(Explain.state(snapshot))
            }
            .lineLimit(1)

            HStack(alignment: .lastTextBaseline) {
                HStack(alignment: .lastTextBaseline, spacing: 9) {
                    if let cpu = snapshot.cpuTemperature {
                        let shownCPU = unit.convert(cpu)
                        Text(unit.format(cpu, decimals: 1))
                            .font(TypeRamp.display)
                            .tracking(TypeRamp.displayTracking)
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                            .contentTransition(.numericText(value: shownCPU))
                            .animation(reduceMotion ? nil : Motion.number, value: shownCPU)
                    } else {
                        Text("Unavailable")
                            .font(TypeRamp.value)
                            .tracking(TypeRamp.valueTracking)
                            .foregroundStyle(Theme.mutedText(scheme))
                    }
                    HStack(spacing: 4) {
                        if status == .warning || status == .critical {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(IconSize.micro)
                        }
                        Text(status.rawValue)
                            .font(TypeRamp.body.weight(.medium))
                    }
                    .foregroundStyle(statusTint(status))
                    .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: status)
                    if let slope = snapshot.cpuTrendPerMinute, abs(slope) >= 1.0 {
                        Text(unit.formatSlope(slope))
                            .font(TypeRamp.monoSmall)
                            .foregroundStyle(slope > 0 ? Theme.coral(scheme) : Theme.sky(scheme))
                            .contentTransition(.numericText(value: slope))
                            .animation(reduceMotion ? nil : Motion.number, value: slope)
                    }
                }
                .explainer(Explain.cpu(snapshot, unit: unit))

                Spacer()

                HStack(alignment: .lastTextBaseline, spacing: 5) {
                    Text("Peak")
                        .font(TypeRamp.caption)
                        .foregroundStyle(Theme.mutedText(scheme))
                    Text(snapshot.cpuPeak.map { unit.format($0, decimals: 1) } ?? "Unavailable")
                        .font(TypeRamp.mono)
                        .foregroundStyle(snapshot.cpuPeak == nil ? Theme.mutedText(scheme) : Color.primary)
                        .contentTransition(.numericText(value: snapshot.cpuPeak ?? 0))
                        .animation(reduceMotion ? nil : Motion.number, value: snapshot.cpuPeak)
                }
                .explainer(Explain.peak(snapshot, unit: unit))
            }
            .frame(minHeight: 46, alignment: .bottom)
            .padding(.top, 2)

            RangeBar(scale: .cpu, value: snapshot.cpuTemperature, thickness: 4, gaps: Theme.canvas(scheme), marker: true)
                .padding(.top, 10)
        }
        .accessibilityElement(children: .contain)
    }

    private func statusTint(_ status: HeatStatus) -> Color {
        switch status {
        case .warm: return Theme.amber(scheme)
        case .hot, .warning: return Theme.coral(scheme)
        case .critical: return Theme.crimson(scheme)
        case .ok, .unavailable: return Theme.mutedText(scheme)
        }
    }

    // MARK: Unified Thermal Instrument (Scope + Docked Sensor Readout Strip)

    private func instrumentBlock(_ snapshot: Snapshot) -> some View {
        let windowMinutes = preferences.historyMinutes
        let unit = preferences.temperatureUnit
        let cutoff = (monitor.history.last?.date ?? Date()).addingTimeInterval(-Double(windowMinutes * 60))
        let visibleHistory = monitor.history.filter { $0.date >= cutoff }
        let values = visibleHistory.flatMap { [$0.cpu, $0.gpu] }.compactMap { $0 }.map(unit.convert)
        let low = values.min().map { (($0 - 4) / 5).rounded(.down) * 5 } ?? unit.convert(30)
        let high = values.max().map { (($0 + 4) / 5).rounded(.up) * 5 } ?? unit.convert(80)
        let cpuColor = (snapshot.cpuTemperature ?? 0) >= HeatStatus.hotThreshold
            ? Theme.coral(scheme)
            : Theme.amber(scheme)
        let gpuColor = Theme.sky(scheme)
        let latestCPU = visibleHistory.last(where: { $0.cpu != nil })

        let isFanless = snapshot.fanCount == 0 && snapshot.fanRPM == nil
        let isStopped = snapshot.fanRPM == 0
        let fanValue: String?
        if isFanless { fanValue = "Fanless" }
        else if isStopped { fanValue = "Stopped" }
        else { fanValue = snapshot.fanRPM.map { "\(Int($0.rounded()))" } }
        let fanScale = HeatScale.fan(minimum: snapshot.fanMinimum, maximum: snapshot.fanMaximum)

        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("Trend")
                        .font(TypeRamp.caption.weight(.medium))
                        .foregroundStyle(Theme.mutedText(scheme))
                        .explainer(Explain.trend(minutes: windowMinutes,
                                                 slope: snapshot.cpuTrendPerMinute,
                                                 unit: unit))
                    Segmented(selection: $preferences.historyMinutes,
                              options: [("10m", 10), ("60m", 60)],
                              compact: true)
                    Spacer()
                    traceKey("CPU", color: cpuColor, dashed: false)
                    traceKey("GPU", color: gpuColor, dashed: true)
                }

                Chart {
                    ForEach(visibleHistory) { point in
                        if let gpu = point.gpu {
                            LineMark(x: .value("Time", point.date), y: .value("Temperature", unit.convert(gpu)),
                                     series: .value("Sensor", "GPU"))
                                .foregroundStyle(gpuColor.opacity(0.85))
                                .lineStyle(StrokeStyle(lineWidth: 1.3, lineCap: .round, dash: [3, 2.5]))
                                .interpolationMethod(.monotone)
                        }
                        if let cpu = point.cpu {
                            LineMark(x: .value("Time", point.date), y: .value("Temperature", unit.convert(cpu)),
                                     series: .value("Sensor", "CPU"))
                                .foregroundStyle(cpuColor)
                                .lineStyle(StrokeStyle(lineWidth: 1.85, lineCap: .round))
                                .interpolationMethod(.monotone)
                        }
                    }
                    if let latest = latestCPU, let cpu = latest.cpu {
                        PointMark(x: .value("Time", latest.date), y: .value("Temperature", unit.convert(cpu)))
                            .symbolSize(22)
                            .foregroundStyle(cpuColor)
                    }
                }
                .chartYScale(domain: low...max(high, low + 10))
                .chartXAxis(.hidden)
                .chartYAxis {
                    AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                        AxisGridLine().foregroundStyle(Theme.divider(scheme))
                        AxisValueLabel {
                            if let degrees = value.as(Double.self) {
                                Text("\(Int(degrees))°")
                                    .font(TypeRamp.monoSmall)
                            }
                        }
                        .foregroundStyle(Theme.mutedText(scheme))
                    }
                }
                .frame(height: 64)
                .accessibilityLabel("CPU and GPU temperatures over the last \(windowMinutes) minutes")
            }
            .padding(Metrics.cardPadding)

            Rectangle()
                .fill(Theme.divider(scheme))
                .frame(height: Theme.hairline(displayScale))

            HStack(spacing: 0) {
                SensorCell(label: "GPU",
                           uppercase: true,
                           icon: nil,
                           value: snapshot.gpuTemperature.map { unit.format($0, decimals: 1) },
                           detail: snapshot.gpuUsage.map { "\(Int($0.rounded()))%" },
                           scale: .gpu,
                           reading: snapshot.gpuTemperature)
                    .explainer(Explain.gpu(snapshot, unit: unit))

                Rectangle()
                    .fill(Theme.divider(scheme))
                    .frame(width: Theme.hairline(displayScale))

                SensorCell(label: "Battery",
                           uppercase: false,
                           icon: snapshot.charging == true ? "bolt.fill" : nil,
                           value: snapshot.batteryTemperature.map { unit.format($0, decimals: 1) },
                           detail: nil,
                           scale: .battery,
                           reading: snapshot.batteryTemperature)
                    .explainer(Explain.battery(snapshot, unit: unit))

                Rectangle()
                    .fill(Theme.divider(scheme))
                    .frame(width: Theme.hairline(displayScale))

                SensorCell(label: "Fan",
                           uppercase: false,
                           icon: nil,
                           value: fanValue,
                           detail: isFanless || isStopped ? nil : "rpm",
                           scale: isFanless ? nil : fanScale,
                           reading: snapshot.fanRPM)
                    .explainer(Explain.fan(value: snapshot.fanRPM,
                                           minimum: snapshot.fanMinimum,
                                           maximum: snapshot.fanMaximum,
                                           count: snapshot.fanCount))
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .clipShape(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        .modifier(SurfaceCard())
    }

    private func traceKey(_ name: String, color: Color, dashed: Bool) -> some View {
        HStack(spacing: 5) {
            Path { path in
                path.move(to: CGPoint(x: 0, y: 1))
                path.addLine(to: CGPoint(x: 10, y: 1))
            }
            .stroke(color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: dashed ? [2.5, 2] : []))
            .frame(width: 10, height: 2)
            Text(name)
                .font(TypeRamp.caption)
                .foregroundStyle(Theme.mutedText(scheme))
        }
    }

    // MARK: Contributors

    private func contributorsSection(_ observation: SampleObservation) -> some View {
        let snapshot = observation.snapshot
        let collecting = snapshot.evidenceSeconds < 14.5
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Likely contributors")
                    .font(TypeRamp.caption.weight(.medium))
                    .foregroundStyle(Theme.mutedText(scheme))
                    .explainer(Explain.contributors(snapshot, normalized: preferences.normalizeCPUByChip))
                Spacer()
                Segmented(selection: $viewState.viewMode,
                          options: [
                              ("Apps", ContributorViewMode.apps),
                              ("Trees", ContributorViewMode.trees),
                              ("Procs", ContributorViewMode.processes)
                          ])
            }

            Group {
                if collecting {
                    ProgressView(value: min(snapshot.evidenceSeconds, 15), total: 15)
                        .progressViewStyle(.linear)
                        .controlSize(.mini)
                        .tint(Theme.neutralBar(scheme))
                        .explainer(Explain.collecting)
                } else {
                    Color.clear
                }
            }
            .frame(height: 4)

            Group {
                if snapshot.sampleSeconds == 0 {
                    ContributorSkeleton(active: monitor.panelVisible)
                } else {
                    Group {
                        switch viewState.viewMode {
                        case .apps:
                            projectedContributorRows(observation, treeMode: false)
                        case .trees:
                            projectedContributorRows(observation, treeMode: true)
                        case .processes:
                            processRows(observation)
                        }
                    }
                    .padding(.horizontal, -Metrics.rowBleed)
                }
            }
            .frame(height: Metrics.listHeight, alignment: .top)
        }
    }

    private func projectedContributorRows(_ observation: SampleObservation, treeMode: Bool) -> some View {
        let projected = ThermalAssessment.projectContributors(
            from: observation,
            treeMode: treeMode,
            normalizeByChip: preferences.normalizeCPUByChip,
            limit: Metrics.rowLimit
        )
        return VStack(spacing: Metrics.rowSpacing) {
            if projected.rows.isEmpty {
                EmptyListNote(
                    title: "All apps are idle right now.",
                    detail: "Processes using CPU appear here automatically."
                )
            } else {
                ForEach(projected.rows) { row in
                    if row.isSystemSummary {
                        UsageRow(iconKind: .system,
                                 name: row.contributor.name,
                                 subtitle: row.subtitle,
                                 fraction: row.barFraction,
                                 value: row.displayedCPU,
                                 barTint: Theme.severityFill(row.severity, scheme),
                                 valueTint: Theme.mutedText(scheme),
                                 emphasized: false,
                                 dimmed: false,
                                 nudgeTrailingOnHover: true,
                                 onTap: { viewState.viewMode = .processes }) {
                            Image(systemName: "chevron.right")
                                .font(IconSize.micro)
                                .foregroundStyle(Theme.mutedText(scheme))
                        }
                        .help(row.tooltip)
                    } else {
                        let iconKind: RowIcon = row.control.singleApplicationPath.map(RowIcon.app) ?? .tool
                        UsageRow(iconKind: iconKind,
                                 name: row.contributor.name,
                                 subtitle: row.subtitle,
                                 fraction: row.barFraction,
                                 value: row.displayedCPU,
                                 barTint: Theme.severityFill(row.severity, scheme),
                                 valueTint: row.isDimmed ? Theme.mutedText(scheme)
                                     : (row.isEmphasized ? Color.primary : Theme.mutedText(scheme)),
                                 emphasized: row.isEmphasized,
                                 dimmed: row.isDimmed,
                                 onTap: nil) {
                            actionsMenu(row.contributor.name, control: row.control, snapshotDate: observation.snapshot.date)
                        }
                        .help(row.tooltip)
                    }
                }
            }
        }
    }

    private func processRows(_ observation: SampleObservation) -> some View {
        let snapshot = observation.snapshot
        let controls = observation.controls
        let shown = Array(snapshot.processes.prefix(Metrics.rowLimit))
        let rawScale = max(100, shown.map(\.cpu).max() ?? 0)
        let cores = snapshot.cpuCores
        return VStack(spacing: Metrics.rowSpacing) {
            if shown.isEmpty {
                EmptyListNote(
                    title: "No active processes above 0.1% CPU.",
                    detail: "System is quiet in this sampling window."
                )
            } else {
                ForEach(shown) { process in
                    let pCtrl = controls.processControl(for: process.pid)
                    let appCtrl = controls.contributorControl(for: process.app, treeMode: false)
                    let isSys = pCtrl.isSystem || appCtrl.isSystem || process.pid == 0
                    let iconKind: RowIcon = appCtrl.singleApplicationPath.map(RowIcon.app) ?? (isSys ? .system : .tool)
                    let sev = ThermalAssessment.severity(rawCPU: process.cpu, isSystem: isSys, isOrphaned: process.isOrphaned)
                    let notable = (process.cpu >= 25 && !isSys) || process.isOrphaned
                    let subtitle: String? = {
                        if pCtrl.isStopped { return "paused" }
                        if process.isOrphaned { return "detached" }
                        if let owner = process.treeApp, owner != process.name { return owner }
                        return process.name.hasPrefix(process.app) ? nil : process.app
                    }()
                    UsageRow(iconKind: iconKind,
                             name: process.name,
                             subtitle: subtitle,
                             fraction: process.cpu / rawScale,
                             value: ThermalAssessment.normalizedCPU(process.cpu, cores: cores, normalize: preferences.normalizeCPUByChip),
                             barTint: Theme.severityFill(sev, scheme),
                             valueTint: pCtrl.isStopped ? Theme.mutedText(scheme)
                                 : (notable ? Color.primary : Theme.mutedText(scheme)),
                             emphasized: !pCtrl.isStopped && notable,
                             dimmed: pCtrl.isStopped,
                             onTap: nil) {
                        processActionsMenu(process, control: pCtrl, isSystem: isSys)
                    }
                    .help(processTooltip(process, control: pCtrl))
                }
            }
        }
    }

    private func processTooltip(_ p: ProcessReading, control: ProcessControl) -> String {
        var parts = ["PID \(p.pid)", p.treeApp ?? p.app, String(format: "CPU %.1f%%", p.cpu)]
        if p.memoryMB > 0 { parts.append("\(p.memoryMB) MB RAM") }
        if p.diskMBPerSec >= 1.0 { parts.append(String(format: "%.1f MB/s disk", p.diskMBPerSec)) }
        if p.burnSeconds >= 30 { parts.append("sustained \(Int(p.burnSeconds))s") }
        if p.isOrphaned { parts.append("detached from parent") }
        if control.isStopped { parts.append("paused (SIGSTOP)") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func actionsMenu(_ name: String, control: ContributorControl, snapshotDate: Date) -> some View {
        let instances = actions.instances(for: control, snapshotDate: snapshotDate)
        if !instances.isEmpty {
            Menu {
                if actions.hasRegularWindowInstance(instances) {
                    Button("Show app") { actions.show(control) }
                    Button("Hide app") { actions.hide(control) }
                    Divider()
                }
                if instances.count == 1 {
                    Button("Quit app & helpers…") {
                        actions.confirmQuit(name, control: control) { monitor.refresh() }
                    }
                    Button("Force Quit app & helpers…", role: .destructive) {
                        actions.confirmForceQuit(name, control: control) { monitor.refresh() }
                    }
                } else {
                    ForEach(instances, id: \.processIdentifier) { instance in
                        Button("Quit instance \(instance.processIdentifier)…") {
                            actions.confirmQuit(name, control: control, onlyPID: instance.processIdentifier) {
                                monitor.refresh()
                            }
                        }
                    }
                    Button("Quit all \(instances.count) instances…") {
                        actions.confirmQuit(name, control: control) { monitor.refresh() }
                    }
                    Divider()
                    Button("Force Quit all \(instances.count) instances…", role: .destructive) {
                        actions.confirmForceQuit(name, control: control) { monitor.refresh() }
                    }
                }
            } label: {
                ellipsisLabel
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .focusEffectDisabled()
            .accessibilityLabel("Actions for \(name)")
            .help("Show, hide, or quit \(name) and all child/helper processes.")
        } else if let pid = control.primaryPID,
                  actions.canSignalProcess(pid: pid, birth: control.primaryBSDBirth,
                                           isOwnUser: control.isOwnUser,
                                           isSystem: control.isSystem) {
            Menu {
                if control.isStopped {
                    Button("Resume tree (PID \(pid))") {
                        actions.resumeProcess(pid: pid, birth: control.primaryBSDBirth, name: name) {
                            monitor.refresh()
                        }
                    }
                } else {
                    Button("Pause tree (PID \(pid))") {
                        actions.pauseProcess(pid: pid, birth: control.primaryBSDBirth, name: name) {
                            monitor.refresh()
                        }
                    }
                }
                Button("Copy PID (\(pid))") { actions.copyPID(pid) }
                if let exe = control.executablePath {
                    Button("Reveal binary in Finder") { actions.revealBinary(at: exe) }
                }
                Divider()
                Button("Stop & children…") {
                    actions.confirmStopProcess(pid: pid, birth: control.primaryBSDBirth,
                                               name: name, force: false) { monitor.refresh() }
                }
                Button("Force Stop & children…", role: .destructive) {
                    actions.confirmStopProcess(pid: pid, birth: control.primaryBSDBirth,
                                               name: name, force: true) { monitor.refresh() }
                }
            } label: {
                ellipsisLabel
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .focusEffectDisabled()
            .accessibilityLabel("Process actions for \(name)")
            .help("Pause, resume, inspect, or stop \(name) (PID \(pid)) and its child processes.")
        }
    }

    @ViewBuilder
    private func processActionsMenu(_ process: ProcessReading, control: ProcessControl, isSystem: Bool) -> some View {
        let canControl = actions.canSignalProcess(pid: process.pid, birth: control.bsdBirth,
                                                  isOwnUser: control.isOwnUser, isSystem: isSystem)
        if canControl || control.executablePath != nil {
            Menu {
                if canControl {
                    if control.isStopped {
                        Button("Resume tree") {
                            actions.resumeProcess(pid: process.pid, birth: control.bsdBirth, name: process.name) {
                                monitor.refresh()
                            }
                        }
                    } else {
                        Button("Pause tree") {
                            actions.pauseProcess(pid: process.pid, birth: control.bsdBirth, name: process.name) {
                                monitor.refresh()
                            }
                        }
                    }
                }
                Button("Copy PID (\(process.pid))") { actions.copyPID(process.pid) }
                if let exe = control.executablePath {
                    Button("Reveal binary in Finder") { actions.revealBinary(at: exe) }
                }
                if canControl {
                    Divider()
                    Button("Stop & children…") {
                        actions.confirmStopProcess(pid: process.pid, birth: control.bsdBirth,
                                                   name: process.name, force: false) { monitor.refresh() }
                    }
                    Button("Force Stop & children…", role: .destructive) {
                        actions.confirmStopProcess(pid: process.pid, birth: control.bsdBirth,
                                                   name: process.name, force: true) { monitor.refresh() }
                    }
                }
            } label: {
                ellipsisLabel
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .focusEffectDisabled()
            .accessibilityLabel("Actions for \(process.name) PID \(process.pid)")
            .help("Inspect, pause, or stop \(process.name) (PID \(process.pid)) and its child processes.")
        }
    }

    private var ellipsisLabel: some View {
        Image(systemName: "ellipsis")
            .font(IconSize.inline)
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 0) {
            CopyFooterMenu(
                copyState: monitor.copyState,
                tint: copyButtonTint,
                label: monitor.copyState.help,
                disabled: monitor.observation == nil
            ) { format in
                monitor.copyReadings(format: format)
            }

            FooterButton(symbol: "waveform.path.ecg",
                         tint: .primary,
                         label: "Open Activity Monitor") {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
            }

            Spacer()

            FooterButton(symbol: "gearshape",
                         tint: viewState.showSettings ? Color.primary : Theme.mutedText(scheme),
                         rotationDegrees: viewState.showSettings ? 24 : 0,
                         externalPressed: viewState.gearShortcutPressed,
                         label: "Preferences (⌘,)") {
                viewState.showSettings.toggle()
            }
            .popover(isPresented: $viewState.showSettings, arrowEdge: .top) {
                SettingsPopover(preferences: preferences)
                    .modifier(OriginPopoverReveal(edge: .top))
                    .presentationBackground(Theme.raised(scheme))
            }

            FooterIconSurface(symbol: "questionmark.circle", tint: Theme.mutedText(scheme))
                .accessibilityLabel("About these readings")
                .explainer(Explain.about, edge: .top)

            Rectangle()
                .fill(Theme.divider(scheme))
                .frame(width: Theme.hairline(displayScale), height: 14)
                .padding(.horizontal, 4)

            FooterButton(symbol: "power",
                         tint: Theme.mutedText(scheme),
                         hoverTint: Theme.coral(scheme),
                         label: "Quit HeatWatch") {
                NSApplication.shared.terminate(nil)
            }
        }
        .font(IconSize.footer)
        .focusEffectDisabled()
    }

    private var copyButtonTint: Color {
        switch monitor.copyState {
        case .idle: return .primary
        case .copied: return Theme.emerald(scheme)
        case .failed: return Theme.coral(scheme)
        }
    }
}

// MARK: Preferences Popover

private struct SettingsPopover: View {
    @ObservedObject var preferences: Preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Preferences")
                .font(TypeRamp.popoverTitle)
                .tracking(TypeRamp.popoverTitleTracking)

            VStack(alignment: .leading, spacing: 10) {
                settingRow("Units") {
                    Segmented(selection: $preferences.temperatureUnit,
                              options: TemperatureUnit.allCases.map { ($0.label, $0) },
                              compact: true)
                }
                settingRow("Menu bar") {
                    Segmented(selection: $preferences.menuBarStyle,
                              options: MenuBarStyle.allCases.map { ($0.label, $0) },
                              compact: true)
                }
                settingRow("Sampling") {
                    Segmented(selection: $preferences.samplingProfile,
                              options: SamplingProfile.allCases.map { ($0.label, $0) },
                              compact: true)
                }
                Text(preferences.samplingProfile.description)
                    .font(TypeRamp.caption)
                    .foregroundStyle(Theme.mutedText(scheme))
                    .lineSpacing(2.5)
                    .padding(.top, 1)
            }

            Rectangle()
                .fill(Theme.divider(scheme))
                .frame(height: Theme.hairline(displayScale))

            VStack(alignment: .leading, spacing: 10) {
                Toggle("Normalize CPU by chip cores", isOn: $preferences.normalizeCPUByChip)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(TypeRamp.popoverBody)

                Toggle("Heat & runaway alerts", isOn: $preferences.alertsEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(TypeRamp.popoverBody)

                if preferences.canConfigureLaunchAtLogin {
                    Toggle("Launch at login", isOn: $preferences.launchAtLogin)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(TypeRamp.popoverBody)
                }
            }
        }
        .padding(16)
        .frame(width: 288, alignment: .leading)
        .onAppear { preferences.syncLaunchAtLogin() }
    }

    private func settingRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            Text(title)
                .font(TypeRamp.popoverBody)
                .foregroundStyle(Theme.mutedText(scheme))
            Spacer()
            control()
        }
    }
}

// MARK: Skeletons & Empty States

@MainActor
private final class PulseState: ObservableObject {
    @Published var pulsing = false
}

private struct DashboardSkeleton: View {
    let active: Bool
    @StateObject private var pulse = PulseState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    skeletonPill(width: 34, height: 10)
                    Spacer()
                    skeletonPill(width: 96, height: 14)
                }
                HStack(alignment: .lastTextBaseline) {
                    skeletonPill(width: 118, height: 38)
                    Spacer()
                    skeletonPill(width: 68, height: 14)
                }
                .frame(minHeight: 46, alignment: .bottom)
                .padding(.top, 2)
                Capsule()
                    .fill(Theme.track(scheme))
                    .frame(height: 4)
                    .padding(.top, 10)
            }

            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        skeletonPill(width: 76, height: 14)
                        Spacer()
                        skeletonPill(width: 64, height: 10)
                    }
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Theme.skeletonFill(scheme))
                        .frame(height: 64)
                }
                .padding(Metrics.cardPadding)

                Rectangle()
                    .fill(Theme.divider(scheme))
                    .frame(height: Theme.hairline(displayScale))

                HStack(spacing: 0) {
                    ForEach(0..<3, id: \.self) { index in
                        if index > 0 {
                            Rectangle()
                                .fill(Theme.divider(scheme))
                                .frame(width: Theme.hairline(displayScale))
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            skeletonPill(width: 44, height: 10)
                            skeletonPill(width: 56, height: 18)
                            skeletonPill(width: 34, height: 9)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .clipShape(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
            .modifier(SurfaceCard())
            .padding(.top, Metrics.heroGap)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    skeletonPill(width: 100, height: 12)
                    Spacer()
                    skeletonPill(width: 118, height: 22)
                }
                Color.clear.frame(height: 4)
                ContributorSkeleton(active: active)
                    .frame(height: Metrics.listHeight, alignment: .top)
            }
            .padding(.top, Metrics.sectionGap)
        }
        .opacity(pulse.pulsing && active && !reduceMotion ? 0.62 : 1.0)
        .onAppear { startBreathIfNeeded() }
        .onChange(of: active) { _, _ in startBreathIfNeeded() }
    }

    private func startBreathIfNeeded() {
        guard active, !reduceMotion else {
            pulse.pulsing = false
            return
        }
        withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
            pulse.pulsing = true
        }
    }

    private func skeletonPill(width: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: height / 2, style: .continuous)
            .fill(Theme.skeletonFill(scheme))
            .frame(width: width, height: height)
    }
}

private struct ContributorSkeleton: View {
    let active: Bool
    @StateObject private var pulse = PulseState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let nameWidths: [CGFloat] = [118, 92, 134, 80, 106]

    var body: some View {
        VStack(spacing: Metrics.rowSpacing) {
            ForEach(0..<Metrics.rowLimit, id: \.self) { index in
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Theme.skeletonFill(scheme))
                        .frame(width: 18, height: 18)
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Theme.skeletonFill(scheme))
                        .frame(width: nameWidths[index % nameWidths.count], height: 11)
                    Spacer(minLength: 6)
                    Capsule()
                        .fill(Theme.track(scheme))
                        .frame(width: 56, height: 5)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Theme.skeletonFill(scheme))
                        .frame(width: 28, height: 11)
                    Color.clear.frame(width: 22, height: 22)
                }
                .padding(.vertical, 6)
                .frame(height: Metrics.rowHeight)
            }
        }
        .opacity(pulse.pulsing && active && !reduceMotion ? 0.62 : 1.0)
        .onAppear { startBreathIfNeeded() }
        .onChange(of: active) { _, _ in startBreathIfNeeded() }
    }

    private func startBreathIfNeeded() {
        guard active, !reduceMotion else {
            pulse.pulsing = false
            return
        }
        withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
            pulse.pulsing = true
        }
    }
}

private struct EmptyListNote: View {
    let title: String
    let detail: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(TypeRamp.body.weight(.medium))
                .foregroundStyle(.secondary)
            Text(detail)
                .font(TypeRamp.caption)
                .foregroundStyle(Theme.mutedText(scheme))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Metrics.rowBleed)
        .padding(.vertical, 14)
    }
}

// MARK: Supporting Views

private enum Metrics {
    static let panelRadius: CGFloat = 26
    static let inset: CGFloat = 16
    static let cardRadius: CGFloat = panelRadius - inset
    static let controlRadius: CGFloat = 8
    static let cardPadding: CGFloat = 12
    static let cardGap: CGFloat = 8
    static let heroGap: CGFloat = 14
    static let sectionGap: CGFloat = 18
    static let rowBleed: CGFloat = 8
    static let rowHeight: CGFloat = 36
    static let rowSpacing: CGFloat = 2
    static let rowLimit = 5
    static let listHeight = CGFloat(rowLimit) * rowHeight + CGFloat(rowLimit - 1) * rowSpacing
    static let segmentPadding: CGFloat = 2
}

private struct PressurePill: View {
    let state: ThermalPressure
    @StateObject private var hover = HoverState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let labelColor: Color = state.isElevated
            ? Theme.thermalColor(state, scheme)
            : (hover.hovering ? Color.primary : Theme.mutedText(scheme))
        HStack(spacing: 4) {
            if state == .high || state == .critical {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(IconSize.micro)
            }
            Text("Pressure \(state.rawValue.lowercased())")
                .font(TypeRamp.caption.weight(state.isElevated ? .medium : .regular))
        }
        .foregroundStyle(labelColor)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(hover.hovering ? Theme.hoverFill(scheme) : Color.clear,
                    in: Capsule())
        .onHover { hover.hovering = $0 }
        .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: hover.hovering)
    }
}

private struct Segmented<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(String, Value)]
    var compact = false
    @Namespace private var thumbNamespace
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let outerRadius = compact ? Metrics.controlRadius : Metrics.cardRadius
        let innerRadius = max(4, outerRadius - Metrics.segmentPadding)
        let thumbDepth = Theme.thumbElevation(scheme, displayScale: displayScale)
        HStack(spacing: 1) {
            ForEach(options, id: \.0) { title, value in
                let selected = selection == value
                Button {
                    withAnimation(reduceMotion ? Motion.reducedFade : Motion.segment) {
                        selection = value
                    }
                } label: {
                    Text(title)
                        .font(TypeRamp.caption.weight(selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.primary : Theme.mutedText(scheme))
                        .padding(.horizontal, compact ? 6 : 8)
                        .frame(height: compact ? 18 : 20)
                        .background {
                            if selected {
                                let thumbShape = RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                                thumbShape
                                    .fill(Theme.segmentThumb(scheme))
                                    .overlay(thumbShape.strokeBorder(thumbDepth.ring, lineWidth: thumbDepth.ringWidth))
                                    .shadow(color: thumbDepth.tightShadow, radius: thumbDepth.tightRadius, x: 0, y: thumbDepth.tightY)
                                    .shadow(color: thumbDepth.ambientShadow, radius: thumbDepth.ambientRadius, x: 0, y: thumbDepth.ambientY)
                                    .matchedGeometryEffect(id: "thumb", in: thumbNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressButtonStyle(pressedScale: 0.96))
                .focusable(false)
                .focusEffectDisabled()
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(Metrics.segmentPadding)
        .background(Theme.segmentTrack(scheme),
                    in: RoundedRectangle(cornerRadius: outerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                .strokeBorder(Theme.cardBorder(scheme), lineWidth: Theme.hairline(displayScale))
        )
        .fixedSize()
    }
}

private struct SurfaceCard: ViewModifier {
    var radius: CGFloat = Metrics.cardRadius
    var hovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let elevation = Theme.raisedElevation(scheme, displayScale: displayScale, hovered: hovered)
        content
            .background(hovered ? Theme.cardHover(scheme) : Theme.card(scheme), in: shape)
            .overlay(shape.strokeBorder(elevation.ring, lineWidth: elevation.ringWidth))
            .shadow(color: elevation.tightShadow, radius: elevation.tightRadius, x: 0, y: elevation.tightY)
            .shadow(color: elevation.ambientShadow, radius: elevation.ambientRadius, x: 0, y: elevation.ambientY)
    }
}

private struct BannerRow: View {
    let tone: BannerTone
    let text: String
    var onHoverChanged: ((Bool) -> Void)? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale

    private var symbol: String {
        switch tone {
        case .warning: return "exclamationmark.triangle.fill"
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle"
        }
    }

    private var iconTint: Color {
        switch tone {
        case .warning: return Theme.amber(scheme)
        case .success: return Theme.emerald(scheme)
        case .info: return Theme.mutedText(scheme)
        }
    }

    private var borderTint: Color {
        switch tone {
        case .warning: return Theme.warningBorder(scheme)
        case .success: return Theme.successBorder(scheme)
        case .info: return Theme.cardBorder(scheme)
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .font(IconSize.inline)
                .foregroundStyle(iconTint)
            Text(text)
                .foregroundStyle(.primary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(TypeRamp.body)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card(scheme), in: shape)
        .overlay(shape.strokeBorder(borderTint, lineWidth: Theme.hairline(displayScale)))
        .onHover { onHoverChanged?($0) }
    }
}

private struct CopyFooterMenu: View {
    let copyState: CopyState
    let tint: Color
    let label: String
    let disabled: Bool
    let onSelect: (ExportFormat) -> Void
    @StateObject private var hover = HoverState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Menu {
            Button("Copy Compact JSON (AI / Small Models)") { onSelect(.compact) }
            Button("Copy Redacted JSON (No PIDs)") { onSelect(.redacted) }
            Divider()
            Button("Copy Full JSON + History") { onSelect(.full) }
        } label: {
            ZStack {
                swapIcon("doc.on.doc", active: copyState == .idle,
                         color: disabled ? Theme.disabledText(scheme) : tint)
                swapIcon("checkmark", active: copyState == .copied, color: tint)
                swapIcon("exclamationmark.triangle", active: copyState == .failed, color: tint)
            }
            .frame(width: 28, height: 28)
            .background(hover.hovering && !disabled ? Theme.hoverFill(scheme) : Color.clear,
                        in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
            .padding(.horizontal, 2)
            .frame(width: 32, height: 28)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .disabled(disabled)
        .frame(width: 32, height: 28)
        .focusEffectDisabled()
        .onHover { hover.hovering = $0 }
        .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: hover.hovering)
        .accessibilityLabel(label)
        .help("Copy compact, redacted, or full JSON (⌘C)")
    }

    private func swapIcon(_ symbol: String, active: Bool, color: Color) -> some View {
        Image(systemName: symbol)
            .foregroundStyle(color)
            .opacity(active ? 1 : 0)
            .scaleEffect(active || reduceMotion ? 1.0 : 0.3)
            .blur(radius: active || reduceMotion ? 0 : 3)
            .animation(reduceMotion ? Motion.reducedFade : Motion.iconSwap, value: active)
    }
}

private struct FooterIconSurface: View {
    let symbol: String
    let tint: Color
    @StateObject private var hover = HoverState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: symbol)
            .foregroundStyle(hover.hovering ? Color.primary : tint)
            .frame(width: 28, height: 28)
            .background(hover.hovering ? Theme.hoverFill(scheme) : Color.clear,
                        in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
            .padding(.horizontal, 2)
            .frame(width: 32, height: 28)
            .contentShape(Rectangle())
            .onHover { hover.hovering = $0 }
            .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: hover.hovering)
    }
}

private struct FooterButton: View {
    let symbol: String
    let tint: Color
    var hoverTint: Color? = nil
    var rotationDegrees: Double = 0
    var externalPressed = false
    let label: String
    var disabled = false
    let action: () -> Void
    @StateObject private var hover = HoverState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let resolvedTint: Color = {
            if disabled { return Theme.disabledText(scheme) }
            if hover.hovering, let hoverTint { return hoverTint }
            return hover.hovering ? Color.primary : tint
        }()
        Button(action: action) {
            Image(systemName: symbol)
                .foregroundStyle(resolvedTint)
                .rotationEffect(.degrees(reduceMotion ? 0 : rotationDegrees))
                .animation(reduceMotion ? nil : Motion.segment, value: rotationDegrees)
                .frame(width: 28, height: 28)
                .background((hover.hovering || externalPressed) && !disabled ? Theme.hoverFill(scheme) : Color.clear,
                            in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
                .scaleEffect(externalPressed && !reduceMotion ? 0.96 : 1.0)
                .animation(reduceMotion ? Motion.reducedFade : Motion.press, value: externalPressed)
                .padding(.horizontal, 2)
                .frame(width: 32, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressButtonStyle(pressedScale: 0.96))
        .focusable(false)
        .focusEffectDisabled()
        .disabled(disabled)
        .onHover { hover.hovering = $0 }
        .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: hover.hovering)
        .accessibilityLabel(label)
        .help(label)
    }
}

private enum RowIcon {
    case app(String)
    case tool
    case system
}

private struct UsageRow<Trailing: View>: View {
    let iconKind: RowIcon
    let name: String
    let subtitle: String?
    let fraction: Double
    let value: Double
    let barTint: Color
    let valueTint: Color
    let emphasized: Bool
    let dimmed: Bool
    var nudgeTrailingOnHover = false
    let onTap: (() -> Void)?
    @ViewBuilder let trailing: () -> Trailing
    @StateObject private var hover = HoverState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let interactive = onTap != nil || Trailing.self != EmptyView.self
        let roundedPct = Int(value.rounded())
        let rowContent = HStack(spacing: 8) {
            icon.frame(width: 18, height: 18)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(name)
                    .font(TypeRamp.body.weight(emphasized ? .medium : .regular))
                    .foregroundStyle(dimmed ? Theme.mutedText(scheme) : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle {
                    Text(subtitle)
                        .font(TypeRamp.caption)
                        .foregroundStyle(Theme.mutedText(scheme))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 6)
            UsageBar(
                fraction: fraction,
                tint: dimmed ? Theme.neutralBar(scheme) : barTint,
                hovered: hover.hovering && interactive
            )
            .frame(width: 54)
            Text("\(roundedPct)%")
                .font(TypeRamp.mono)
                .foregroundStyle(valueTint)
                .contentTransition(.numericText(value: Double(roundedPct)))
                .animation(reduceMotion ? nil : Motion.number, value: roundedPct)
                .frame(width: 40, alignment: .trailing)
            ZStack {
                Color.clear
                trailing()
                    .offset(x: nudgeTrailingOnHover && hover.hovering && !reduceMotion ? 2 : 0)
                    .animation(reduceMotion ? nil : Motion.hover, value: hover.hovering)
            }
            .frame(width: 22, height: 22)
            .foregroundStyle(hover.hovering ? Color.primary : Theme.mutedText(scheme))
        }
        .padding(.horizontal, Metrics.rowBleed)
        .padding(.vertical, 6)
        .frame(height: Metrics.rowHeight)
        .background(hover.hovering && interactive ? Theme.rowHover(scheme) : Color.clear,
                    in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hover.hovering = $0 }

        if let onTap {
            Button(action: onTap) { rowContent }
                .buttonStyle(PressButtonStyle(pressedScale: 0.99))
                .focusable(false)
                .focusEffectDisabled()
        } else {
            rowContent
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch iconKind {
        case .app(let path):
            Image(nsImage: IconCache.icon(forFile: path))
                .resizable()
                .saturation(dimmed ? 0.35 : 1.0)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Theme.imageOutline(scheme), lineWidth: Theme.hairline(displayScale))
                )
        case .tool:
            Image(systemName: "terminal")
                .font(IconSize.badge)
                .foregroundStyle(Theme.mutedText(scheme))
                .frame(width: 18, height: 18)
                .background(Theme.popoverWell(scheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        case .system:
            Image(systemName: "cpu")
                .font(IconSize.badge)
                .foregroundStyle(Theme.mutedText(scheme))
                .frame(width: 18, height: 18)
                .background(Theme.popoverWell(scheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
    }
}

private struct SensorCell: View {
    let label: String
    let uppercase: Bool
    let icon: String?
    let value: String?
    let detail: String?
    let scale: HeatScale?
    let reading: Double?
    @StateObject private var hover = HoverState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let band = scale.flatMap { s in reading.map { s.band(for: $0) } }
        let bandColor: Color = {
            guard let band else { return Theme.mutedText(scheme) }
            switch band.tone {
            case .high: return Theme.coral(scheme)
            case .mid: return Theme.amber(scheme)
            case .low: return Theme.mutedText(scheme)
            }
        }()

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(label)
                    .font(TypeRamp.caption.weight(.medium))
                    .tracking(uppercase ? 0.25 : 0)
                    .foregroundStyle(Theme.mutedText(scheme))
                    .lineLimit(1)
                if let icon {
                    Image(systemName: icon)
                        .font(IconSize.micro)
                        .foregroundStyle(Theme.amber(scheme))
                }
                Spacer(minLength: 2)
            }
            HStack(alignment: .lastTextBaseline, spacing: 4) {
                if let value {
                    Text(value)
                        .font(TypeRamp.value)
                        .tracking(TypeRamp.valueTracking)
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .contentTransition(.numericText(value: reading ?? 0))
                        .animation(reduceMotion ? nil : Motion.number, value: value)
                    if let detail {
                        Text(detail)
                            .font(TypeRamp.monoSmall)
                            .foregroundStyle(Theme.mutedText(scheme))
                            .contentTransition(.numericText())
                            .animation(reduceMotion ? nil : Motion.number, value: detail)
                    }
                } else {
                    Text("Unavailable")
                        .font(TypeRamp.body)
                        .foregroundStyle(Theme.mutedText(scheme))
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(height: 22, alignment: .leading)

            Text(band?.name ?? " ")
                .font(TypeRamp.caption.weight(band?.tone == .high ? .medium : .regular))
                .foregroundStyle(bandColor)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hover.hovering ? Theme.cardHover(scheme) : Color.clear)
        .contentShape(Rectangle())
        .onHover { hover.hovering = $0 }
        .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: hover.hovering)
    }
}

private struct UsageBar: View {
    let fraction: Double
    let tint: Color
    var hovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let clamped = max(0, min(1, fraction))
        ZStack(alignment: .leading) {
            Capsule().fill(hovered ? Theme.trackOnHover(scheme) : Theme.track(scheme))
            Rectangle()
                .fill(tint)
                .scaleEffect(x: clamped, y: 1, anchor: .leading)
                .animation(reduceMotion ? Motion.reducedFade : Motion.meter, value: clamped)
        }
        .frame(height: 5)
        .clipShape(Capsule())
    }
}
