import AppKit
import SwiftUI
import HeatWatchCore

@MainActor
final class PanelPresentation: ObservableObject {
    @Published var isOpen = true
    @Published var anchorX: CGFloat = 0.5
}

@MainActor
final class DashboardState: ObservableObject {
    @Published var viewMode: ContributorViewMode = .apps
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
    func pulseGearShortcut() {
        gearPulseTask?.cancel()
        gearShortcutPressed = true
        gearPulseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            if !Task.isCancelled { self?.gearShortcutPressed = false }
        }
    }
}

@MainActor
private final class RefreshFeedbackState: ObservableObject {
    @Published var pulsing = false
    private var pulseTask: Task<Void, Never>?

    func trigger() {
        pulseTask?.cancel()
        pulsing = true
        pulseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            if !Task.isCancelled { self?.pulsing = false }
        }
    }
}

struct Dashboard: View {
    static let panelWidth: CGFloat = 416

    @ObservedObject var monitor: Monitor
    @ObservedObject var preferences: Preferences
    @ObservedObject var presentation: PanelPresentation
    @StateObject private var actions: AppActions
    @StateObject private var chartScrub = ChartScrubState()
    @StateObject private var rowOrder = RowOrderState()
    @StateObject private var refreshFeedback = RefreshFeedbackState()
    @StateObject var viewState: DashboardState
    @StateObject private var popovers: PopoverCoordinator
    @StateObject private var shortcutsBridge: PanelShortcutsBridge
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        monitor: Monitor,
        viewState: DashboardState = DashboardState(),
        preferences: Preferences = .shared,
        presentation: PanelPresentation = PanelPresentation(),
        popovers: PopoverCoordinator = PopoverCoordinator(),
        shortcutsBridge: PanelShortcutsBridge = PanelShortcutsBridge()
    ) {
        self.monitor = monitor
        self.preferences = preferences
        self.presentation = presentation
        self._actions = StateObject(wrappedValue: AppActions(controller: monitor.controller))
        self._viewState = StateObject(wrappedValue: viewState)
        self._popovers = StateObject(wrappedValue: popovers)
        self._shortcutsBridge = StateObject(wrappedValue: shortcutsBridge)
    }

    var body: some View {
        let openScale: CGFloat = (presentation.isOpen || reduceMotion) ? 1.0 : 0.96
        let openOffsetY: CGFloat = (presentation.isOpen || reduceMotion) ? 0 : -5
        let panelAnim: Animation = reduceMotion
            ? Motion.reducedFade
            : (presentation.isOpen ? Motion.enter : Motion.exit)

        VStack(spacing: 0) {
            Group {
                if let observation = monitor.observation {
                    content(observation)
                        .padding(Metrics.inset)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                } else {
                    DashboardSkeleton(active: monitor.panelVisible)
                        .padding(Metrics.inset)
                        .accessibilityLabel("Reading sensors")
                        .transition(.opacity)
                }
            }
            .animation(Motion.reducedFade, value: monitor.observation != nil)

            Rectangle()
                .fill(Theme.divider(scheme))
                .frame(height: Theme.hairline(displayScale))
                .accessibilityHidden(true)
            footer
                .padding(.horizontal, Metrics.inset - 6)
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
        .offset(y: openOffsetY)
        .opacity(presentation.isOpen ? 1 : 0)
        .animation(panelAnim, value: presentation.isOpen)
        .environmentObject(popovers)
        .onAppear {
            configureBridge()
            actions.setPanelVisible(monitor.panelVisible)
        }
        .onChange(of: monitor.panelVisible) { _, visible in
            actions.setPanelVisible(visible)
            if !visible {
                popovers.dismissAll()
                rowOrder.reset()
                chartScrub.reset()
                actions.disarmInlineAction()
            }
        }
        .onChange(of: viewState.viewMode) { _, _ in
            popovers.dismissAll()
            rowOrder.reset()
            actions.disarmInlineAction()
        }
        .onChange(of: shortcutsBridge.refreshPulseToken) { _, _ in
            refreshFeedback.trigger()
        }
        .focusEffectDisabled()
    }

    private func configureBridge() {
        shortcutsBridge.dismissTransientInteraction = { [weak actions, weak chartScrub] in
            if let actions, actions.hasArmedInlineAction {
                actions.disarmInlineAction()
                return true
            }
            if let chartScrub, chartScrub.isPinned {
                chartScrub.unpin()
                return true
            }
            return false
        }
        shortcutsBridge.shouldSuppressAutoDismiss = { [weak actions] in
            actions?.isActivatingTargetForSavePrompt ?? false
        }
        shortcutsBridge.onToggleSettingsShortcut = { [weak popovers, weak viewState] in
            viewState?.pulseGearShortcut()
            popovers?.toggle(.settings, fromKeyboard: true)
        }
    }

    // MARK: Content

    private func content(_ observation: SampleObservation) -> some View {
        let snapshot = observation.snapshot
        return VStack(alignment: .leading, spacing: 0) {
            hero(snapshot)

            if let notice = snapshot.notice {
                InteractiveBannerRow(tone: .warning, text: notice)
                    .padding(.top, Metrics.heroGap)
            }

            instrumentBlock(snapshot)
                .padding(.top, Metrics.heroGap)

            contributorsSection(observation)
                .padding(.top, Metrics.sectionGap)

            if let actionNotice = actions.notice {
                InteractiveBannerRow(
                    tone: actionNotice.tone,
                    text: actionNotice.text,
                    actionTitle: actionNotice.action?.title,
                    actionDestructive: actionNotice.action?.destructive ?? false,
                    dismissible: actionNotice.dismissible,
                    onAction: actionNotice.action != nil ? { actions.triggerNoticeAction() } : nil,
                    onDismiss: actionNotice.dismissible ? { actions.dismissNotice() } : nil,
                    onHoverChanged: { actions.setNoticeHovered($0) },
                    onPressChanged: { actions.setNoticePressed($0) }
                )
                .padding(.top, Metrics.cardGap)
                .transition(reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }
        }
        .animation(
            reduceMotion
                ? Motion.reducedFade
                : (actions.notice != nil ? Motion.enter : Motion.exit),
            value: actions.notice
        )
    }

    // MARK: Hero

    private func hero(_ snapshot: Snapshot) -> some View {
        let status = ThermalAssessment.status(for: snapshot)
        let unit = preferences.temperatureUnit
        let validCPU = ThermalAssessment.validTemperature(snapshot.cpuTemperature)
        let validPeak = ThermalAssessment.validTemperature(snapshot.cpuPeak)
        let validSlope = snapshot.cpuTrendPerMinute.flatMap { $0.isFinite ? $0 : nil }
        let cpuSpoken: String = {
            let temp = validCPU.map { unit.format($0, decimals: 1, includeUnit: true) } ?? "Unavailable"
            var parts = ["CPU \(temp)"]
            if validCPU != nil || status != .unavailable {
                parts.append(status.rawValue)
            }
            if let slope = validSlope, abs(slope) >= 1.0 {
                parts.append(unit.formatSlope(slope))
            }
            return parts.joined(separator: ", ")
        }()
        let peakSpoken = "Hottest core \(validPeak.map { unit.format($0, decimals: 1, includeUnit: true) } ?? "Unavailable")"

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                Text("CPU")
                    .font(TypeRamp.title)
                    .tracking(0.4)
                    .opacity(refreshFeedback.pulsing ? 0.55 : 1.0)

                if !snapshot.thermalState.isElevated {
                    Circle()
                        .fill(Theme.mutedText(scheme))
                        .frame(width: 2, height: 2)
                        .accessibilityHidden(true)
                    pressureLabel(snapshot)
                    if let clock = snapshot.cpuFrequencyGHz, clock.isFinite, clock > 0 {
                        ClockLabel(gigahertz: clock)
                    }
                }
                Spacer(minLength: 6)
                if monitor.panelVisible {
                    StaleBadge(sampleDate: snapshot.date)
                }
                if let hue = LegendTone.memoryAlert(snapshot.memoryPressure)?.hue {
                    MemoryChip(snapshot: snapshot, hue: hue, isActive: popovers.isPresented(.memory))
                        .explainer("Memory", id: .memory, pressedScale: 0.97) {
                            Explain.memory(snapshot, history: monitor.history)
                        }
                }
                if snapshot.thermalState.isElevated {
                    pressureLabel(snapshot)
                }
            }
            .lineLimit(1)
            .frame(height: 20)

            HStack(spacing: 8) {
                HStack(spacing: 12) {
                    if let cpu = validCPU {
                        Text(unit.format(cpu, decimals: 1))
                            .font(TypeRamp.display)
                            .tracking(TypeRamp.displayTracking)
                            .foregroundStyle(.primary)
                    } else {
                        Text("Unavailable")
                            .font(TypeRamp.value)
                            .tracking(TypeRamp.valueTracking)
                            .foregroundStyle(Theme.mutedText(scheme))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        if validCPU != nil || status != .unavailable {
                            HStack(spacing: 4) {
                                if status == .warning || status == .critical {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(IconSize.micro)
                                        .accessibilityHidden(true)
                                }
                                Text(status.rawValue)
                                    .font(TypeRamp.statusValue)
                            }
                            .foregroundStyle(statusTint(status))
                            .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: status)
                        }
                        if let slope = validSlope, abs(slope) >= 1.0 {
                            Text(unit.formatSlope(slope))
                                .font(TypeRamp.readoutSmall)
                                .foregroundStyle(Theme.mutedText(scheme))
                        }
                    }
                }
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(cpuSpoken)
                .explainer("CPU temperature", id: .cpu, hover: .soft, pressedScale: 0.995) {
                    Explain.cpu(snapshot, unit: unit)
                }
                .help("CPU sensor details")

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 2) {
                    Text("Hottest core")
                        .font(TypeRamp.caption)
                        .foregroundStyle(Theme.mutedText(scheme))
                    Text(validPeak.map { unit.format($0, decimals: 1) } ?? "Unavailable")
                        .font(validPeak == nil ? TypeRamp.readout : TypeRamp.value)
                        .foregroundStyle(validPeak == nil ? Theme.mutedText(scheme) : Color.primary)
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(peakSpoken)
                .explainer("Hottest core", id: .peak, hover: .soft, pressedScale: 0.995) {
                    Explain.peak(snapshot, unit: unit)
                }
                .help("Hottest CPU sensor now")
            }
            .frame(height: Metrics.readingHeight)
            .padding(.top, 4)

            RangeBar(scale: .cpu, value: validCPU, thickness: Metrics.meterHeight, gaps: Theme.canvas(scheme), marker: true)
                .padding(.top, 8)
        }
        .accessibilityElement(children: .contain)
    }

    private func pressureLabel(_ snapshot: Snapshot) -> some View {
        PressurePill(
            state: snapshot.thermalState,
            chip: snapshot.chip,
            isActive: popovers.isPresented(.state)
        )
        .explainer("System pressure", id: .state, pressedScale: 0.97) {
            Explain.state(snapshot)
        }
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
        let unit = preferences.temperatureUnit
        let validGPU = ThermalAssessment.validTemperature(snapshot.gpuTemperature)
        let validGPUUsage = snapshot.gpuUsage.flatMap { $0.isFinite ? max(0, min(100, $0)) : nil }
        let validBattery = ThermalAssessment.validTemperature(snapshot.batteryTemperature)
        let validFanRPM = snapshot.fanRPM.flatMap { $0.isFinite ? max(0, $0) : nil }
        let isFanless = snapshot.fanCount == 0 && validFanRPM == nil
        let isStopped = validFanRPM == 0
        let fanValue: String?
        if isFanless { fanValue = "Fanless" }
        else if isStopped { fanValue = "Stopped" }
        else { fanValue = validFanRPM.map { "\(Int(min(99_999, $0).rounded()))" } }
        let fanScale = HeatScale.fan(minimum: snapshot.fanMinimum, maximum: snapshot.fanMaximum)
        let hairline = Theme.hairline(displayScale)

        return VStack(spacing: 0) {
            InteractiveTrendScope(
                history: monitor.history,
                snapshot: snapshot,
                panelVisible: monitor.panelVisible,
                preferences: preferences,
                scrub: chartScrub
            ) {
                Text("Trend")
                    .font(TypeRamp.title)
                    .explainer("Trend", id: .trend, hover: .pill) {
                        Explain.trend(
                            minutes: preferences.historyMinutes,
                            slope: snapshot.cpuTrendPerMinute,
                            unit: unit
                        )
                    }
                Segmented(
                    selection: $preferences.historyMinutes,
                    options: [
                        ("10m", 10, "Last 10 minutes"),
                        ("60m", 60, "Last 60 minutes")
                    ]
                )
            }
            .padding(Metrics.cardPadding)

            Rectangle()
                .fill(Theme.divider(scheme))
                .frame(height: hairline)
                .accessibilityHidden(true)

            HStack(spacing: 0) {
                SensorCell(
                    label: "GPU",
                    uppercase: true,
                    value: validGPU.map { unit.format($0, decimals: 1) },
                    isNumeric: validGPU != nil,
                    detail: validGPUUsage.map { "\(Int($0.rounded()))%" },
                    scale: .gpu,
                    reading: validGPU,
                    isActive: popovers.isPresented(.gpu)
                )
                .explainer("GPU temperature", id: .gpu, pressedScale: 1.0) {
                    Explain.gpu(snapshot, unit: unit)
                }
                .help("GPU sensors")

                SensorCell(
                    label: "Battery",
                    uppercase: false,
                    charging: snapshot.charging == true,
                    value: validBattery.map { unit.format($0, decimals: 1) },
                    isNumeric: validBattery != nil,
                    detail: nil,
                    scale: .battery,
                    reading: validBattery,
                    isActive: popovers.isPresented(.battery)
                )
                .explainer("Battery", id: .battery, pressedScale: 1.0) {
                    Explain.battery(snapshot, unit: unit)
                }
                .help("Battery temperature")

                SensorCell(
                    label: "Fan",
                    uppercase: false,
                    value: fanValue,
                    isNumeric: !isFanless && !isStopped && validFanRPM != nil,
                    detail: isFanless || isStopped ? nil : "rpm",
                    scale: isFanless ? nil : fanScale,
                    reading: validFanRPM,
                    isActive: popovers.isPresented(.fan)
                )
                .explainer("Fan", id: .fan, pressedScale: 1.0) {
                    Explain.fan(
                        value: validFanRPM,
                        minimum: snapshot.fanMinimum,
                        maximum: snapshot.fanMaximum,
                        count: snapshot.fanCount
                    )
                }
                .help("Fan sensors")
            }
            .overlay {
                HStack(spacing: 0) {
                    Color.clear.frame(maxWidth: .infinity)
                    Rectangle()
                        .fill(Theme.divider(scheme))
                        .frame(width: hairline)
                    Color.clear.frame(maxWidth: .infinity)
                    Rectangle()
                        .fill(Theme.divider(scheme))
                        .frame(width: hairline)
                    Color.clear.frame(maxWidth: .infinity)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .clipShape(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        .modifier(SurfaceCard())
    }

    // MARK: Contributors

    private func contributorsSection(_ observation: SampleObservation) -> some View {
        let snapshot = observation.snapshot
        let collecting = snapshot.isWarmingUp
        let warmProgress = snapshot.evidenceSeconds.isFinite ? max(0, min(snapshot.evidenceSeconds, 15)) : 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Likely contributors")
                    .font(TypeRamp.title)
                    .explainer("Likely contributors", id: .contributors, hover: .pill) {
                        Explain.contributors(snapshot, normalized: preferences.normalizeCPUByChip)
                    }
                Spacer()
                Segmented(
                    selection: $viewState.viewMode,
                    options: [
                        ("Apps", ContributorViewMode.apps, "Apps (⌘1)"),
                        ("Trees", ContributorViewMode.trees, "Process trees (⌘2)"),
                        ("Procs", ContributorViewMode.processes, "Processes (⌘3)"),
                        ("Agents", ContributorViewMode.agents, "AI agents & models (⌘4)")
                    ]
                )
            }

            Group {
                if collecting {
                    ProgressView(value: warmProgress, total: 15)
                        .progressViewStyle(.linear)
                        .controlSize(.mini)
                        .tint(Theme.neutralBar(scheme))
                        .accessibilityLabel("Collecting baseline")
                        .accessibilityValue("\(Int((warmProgress / 15 * 100).rounded()))%")
                        .explainer("Collecting baseline", id: .collecting) {
                            Explain.collecting
                        }
                } else {
                    Color.clear
                }
            }
            .frame(height: 2)

            Group {
                if snapshot.sampleSeconds == 0 {
                    ContributorSkeleton(active: monitor.panelVisible)
                } else {
                    OverflowScroll(maxHeight: Metrics.listHeight, fixedHeight: true) {
                        Group {
                            switch viewState.viewMode {
                            case .apps:
                                projectedContributorRows(observation, treeMode: false)
                            case .trees:
                                projectedContributorRows(observation, treeMode: true)
                            case .processes:
                                processRows(observation)
                            case .agents:
                                agentRows(observation)
                            }
                        }
                        .padding(.trailing, Metrics.scrollGutter)
                    }
                    // On the scroll view, because its content does not run transitions by itself.
                    .id(viewState.viewMode)
                    .transition(.contentSwap)
                    .padding(.horizontal, -Metrics.rowBleed)
                    .padding(.trailing, -Metrics.scrollGutter)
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
            limit: Metrics.rowCapacity
        )
        let rowLocked = actions.hasArmedInlineAction || actions.hasActiveRowAction
        let displayedRows = rowOrder.ordered(projected.rows, id: \.id, locked: rowLocked)
        let displayedIDs = displayedRows.map(\.id)

        return VStack(spacing: Metrics.rowSpacing) {
            if displayedRows.isEmpty {
                EmptyListNote(
                    title: "All apps are idle",
                    detail: "Apps that use CPU appear here."
                )
            } else {
                ForEach(displayedRows) { row in
                    let rowID = row.id
                    let isHovered = rowOrder.hoveredRowID == rowID
                    let armed = actions.armedRowAction?.id == rowID ? actions.armedRowAction : nil
                    let active = actions.activeRowAction?.id == rowID ? actions.activeRowAction : nil

                    if row.isSystemSummary {
                        InteractiveUsageRow(
                            iconKind: .system,
                            name: row.contributor.name,
                            subtitle: row.subtitle,
                            fraction: row.barFraction,
                            value: row.displayedCPU,
                            barTint: Theme.severityFill(row.severity, scheme),
                            valueTint: Theme.mutedText(scheme),
                            dimmed: false,
                            hovered: isHovered,
                            hasTrailingActions: false,
                            onTap: {
                                viewState.viewMode = .processes
                            }
                        ) {
                            Image(systemName: "chevron.right")
                                .font(IconSize.micro)
                                .accessibilityHidden(true)
                        }
                        .help(row.tooltip)
                    } else {
                        let iconKind: ContributorRowIcon = row.control.primaryApplicationPath.map(ContributorRowIcon.app) ?? .tool
                        let instances = actions.instances(for: row.control, snapshotDate: observation.snapshot.date)
                        let policy = RowActionPolicy(
                            control: row.control,
                            instancePIDs: instances.map(\.processIdentifier),
                            throttledPIDs: monitor.throttledPIDs
                        )
                        let hasActions = !instances.isEmpty || policy.canSignal
                        let primaryAction = contributorPrimaryAction(
                            rowID: rowID,
                            name: row.contributor.name,
                            control: row.control,
                            instances: instances,
                            canSignalCLI: policy.canSignal
                        )
                        let workloadPopoverID = PopoverID.workload(rowID)
                        let onInspectWorkload: () -> Void = {
                            popovers.toggle(workloadPopoverID, fromKeyboard: false)
                        }

                        InteractiveUsageRow(
                            iconKind: iconKind,
                            name: row.contributor.name,
                            subtitle: row.subtitle,
                            fraction: row.barFraction,
                            value: row.displayedCPU,
                            barTint: policy.isThrottled ? Theme.emerald(scheme) : Theme.severityFill(row.severity, scheme),
                            valueTint: row.isDimmed ? Theme.mutedText(scheme)
                                : (row.isEmphasized ? Color.primary : Theme.mutedText(scheme)),
                            dimmed: row.isDimmed,
                            hovered: isHovered,
                            hasTrailingActions: hasActions,
                            primaryAction: primaryAction,
                            armedAction: armed,
                            activeAction: active,
                            onConfirmArmed: { actions.confirmArmedAction() },
                            onCancelArmed: { actions.disarmInlineAction() },
                            onForceEscalateActive: { actions.forceEscalateActiveAction() },
                            onTap: onInspectWorkload
                        ) {
                            actionsMenu(
                                rowID: rowID,
                                name: row.contributor.name,
                                control: row.control,
                                instances: instances,
                                policy: policy,
                                onInspectWorkload: onInspectWorkload,
                                rowHovered: isHovered
                            )
                        }
                        .help(row.tooltip)
                        .popover(isPresented: popovers.binding(for: workloadPopoverID), arrowEdge: .trailing) {
                            WorkloadInspectorPopover(
                                report: WorkloadInspector.analyze(
                                    contributor: row.contributor,
                                    workload: observation.snapshot.workloads[row.contributor.id],
                                    snapshot: observation.snapshot,
                                    isThrottled: policy.isThrottled
                                ),
                                isThrottled: policy.isThrottled,
                                canThrottle: policy.canThrottle,
                                onThrottleToggle: {
                                    if policy.isThrottled {
                                        actions.unthrottleTree(name: row.contributor.name, control: row.control) {
                                            monitor.refreshAndSyncThrottle()
                                        }
                                    } else {
                                        actions.throttleTree(name: row.contributor.name, control: row.control) {
                                            monitor.refreshAndSyncThrottle()
                                        }
                                    }
                                    popovers.dismissAll()
                                },
                                onCopyPID: { pid in
                                    actions.copyPID(pid)
                                }
                            )
                            .modifier(OriginPopoverReveal(edge: .trailing, skipAnimation: popovers.shouldSkipRevealAnimation))
                            .presentationBackground(Theme.raised(scheme))
                        }
                        .onDisappear { popovers.dismissIfActive(workloadPopoverID) }
                    }
                }
            }
        }
        .background(
            InlineRowHoverTracker(
                rowCount: displayedRows.count,
                rowHeight: Metrics.rowHeight,
                rowSpacing: Metrics.rowSpacing,
                onHoverIndex: { index in
                    rowOrder.updateHover(index: index, orderedIDs: displayedIDs, locked: rowLocked)
                },
                onOptionHeld: { held in
                    rowOrder.setOptionHeld(held)
                }
            )
        )
        .onChange(of: rowLocked) { _, locked in
            rowOrder.syncLock(locked: locked, orderedIDs: displayedIDs)
        }
    }

    private func contributorPrimaryAction(
        rowID: String,
        name: String,
        control: ContributorControl,
        instances: [NSRunningApplication],
        canSignalCLI: Bool
    ) -> InlineRowPrimaryAction {
        if !instances.isEmpty {
            return .quitApp(
                optionHeld: rowOrder.optionHeld,
                onQuit: {
                    actions.requestQuitApp(rowID: rowID, name: name, control: control) {
                        monitor.refreshAndSyncThrottle()
                    }
                },
                onForceQuit: {
                    actions.executeForceQuitApp(rowID: rowID, name: name, control: control) {
                        monitor.refreshAndSyncThrottle()
                    }
                }
            )
        }
        if let pid = control.primaryPID, canSignalCLI {
            return .processControls(
                isPaused: control.isStopped,
                optionHeld: rowOrder.optionHeld,
                onPauseToggle: {
                    if control.isStopped {
                        actions.resumeProcess(pid: pid, birth: control.primaryBSDBirth, name: name) {
                            monitor.refreshAndSyncThrottle()
                        }
                    } else {
                        actions.pauseProcess(pid: pid, birth: control.primaryBSDBirth, name: name) {
                            monitor.refreshAndSyncThrottle()
                        }
                    }
                },
                onStop: {
                    actions.armStopProcess(
                        rowID: rowID,
                        pid: pid,
                        birth: control.primaryBSDBirth,
                        name: name,
                        bundlePath: control.primaryApplicationPath,
                        force: false
                    ) { monitor.refreshAndSyncThrottle() }
                },
                onForceStop: {
                    actions.executeStopProcess(
                        rowID: rowID,
                        pid: pid,
                        birth: control.primaryBSDBirth,
                        name: name,
                        bundlePath: control.primaryApplicationPath,
                        force: true
                    ) { monitor.refreshAndSyncThrottle() }
                }
            )
        }
        return .none
    }

    private func processRows(_ observation: SampleObservation) -> some View {
        let shown = ThermalAssessment.projectProcesses(
            from: observation,
            normalizeByChip: preferences.normalizeCPUByChip,
            throttledPIDs: monitor.throttledPIDs,
            limit: Metrics.rowCapacity
        )
        let rowLocked = actions.hasArmedInlineAction || actions.hasActiveRowAction
        let displayedProcesses = rowOrder.ordered(shown, id: \.id, locked: rowLocked)
        let displayedIDs = displayedProcesses.map(\.id)

        return VStack(spacing: Metrics.rowSpacing) {
            if displayedProcesses.isEmpty {
                EmptyListNote(
                    title: "No processes above 0.1% CPU",
                    detail: "Busy processes appear here."
                )
            } else {
                ForEach(displayedProcesses) { row in
                    let rowID = row.id
                    let process = row.process
                    let pCtrl = row.control
                    let isHovered = rowOrder.hoveredRowID == rowID
                    let armed = actions.armedRowAction?.id == rowID ? actions.armedRowAction : nil
                    let active = actions.activeRowAction?.id == rowID ? actions.activeRowAction : nil
                    let iconKind: ContributorRowIcon = row.applicationPath.map(ContributorRowIcon.app) ?? (pCtrl.isSystem ? .system : .tool)
                    let primaryAction: InlineRowPrimaryAction = row.policy.canSignal
                        ? .processControls(
                            isPaused: pCtrl.isStopped,
                            optionHeld: rowOrder.optionHeld,
                            onPauseToggle: {
                                if pCtrl.isStopped {
                                    actions.resumeProcess(pid: process.pid, birth: pCtrl.bsdBirth, name: process.name) {
                                        monitor.refreshAndSyncThrottle()
                                    }
                                } else {
                                    actions.pauseProcess(pid: process.pid, birth: pCtrl.bsdBirth, name: process.name) {
                                        monitor.refreshAndSyncThrottle()
                                    }
                                }
                            },
                            onStop: {
                                actions.armStopProcess(
                                    rowID: rowID,
                                    pid: process.pid,
                                    birth: pCtrl.bsdBirth,
                                    name: process.name,
                                    force: false
                                ) { monitor.refreshAndSyncThrottle() }
                            },
                            onForceStop: {
                                actions.executeStopProcess(
                                    rowID: rowID,
                                    pid: process.pid,
                                    birth: pCtrl.bsdBirth,
                                    name: process.name,
                                    force: true
                                ) { monitor.refreshAndSyncThrottle() }
                            }
                        )
                        : .none

                    InteractiveUsageRow(
                        iconKind: iconKind,
                        name: process.name,
                        subtitle: row.subtitle,
                        fraction: row.barFraction,
                        value: row.displayedCPU,
                        barTint: row.policy.isThrottled ? Theme.emerald(scheme) : Theme.severityFill(row.severity, scheme),
                        valueTint: row.isEmphasized ? Color.primary : Theme.mutedText(scheme),
                        dimmed: row.isDimmed,
                        hovered: isHovered,
                        hasTrailingActions: row.hasActions,
                        primaryAction: primaryAction,
                        armedAction: armed,
                        activeAction: active,
                        onConfirmArmed: { actions.confirmArmedAction() },
                        onCancelArmed: { actions.disarmInlineAction() },
                        onForceEscalateActive: { actions.forceEscalateActiveAction() },
                        onTap: nil
                    ) {
                        processActionsMenu(
                            rowID: rowID,
                            row: row,
                            rowHovered: isHovered
                        )
                    }
                    .help(row.tooltip)
                }
            }
        }
        .background(
            InlineRowHoverTracker(
                rowCount: displayedProcesses.count,
                rowHeight: Metrics.rowHeight,
                rowSpacing: Metrics.rowSpacing,
                onHoverIndex: { index in
                    rowOrder.updateHover(index: index, orderedIDs: displayedIDs, locked: rowLocked)
                },
                onOptionHeld: { held in
                    rowOrder.setOptionHeld(held)
                }
            )
        )
        .onChange(of: rowLocked) { _, locked in
            rowOrder.syncLock(locked: locked, orderedIDs: displayedIDs)
        }
    }

    private func agentRows(_ observation: SampleObservation) -> some View {
        let projected = ThermalAssessment.projectAgents(
            from: observation,
            normalizeByChip: preferences.normalizeCPUByChip,
            throttledPIDs: monitor.throttledPIDs,
            limit: Metrics.rowCapacity
        )
        let rowLocked = actions.hasArmedInlineAction || actions.hasActiveRowAction
        let displayedRows = rowOrder.ordered(projected.rows, id: \.id, locked: rowLocked)
        let displayedIDs = displayedRows.map(\.id)

        return VStack(spacing: Metrics.rowSpacing) {
            if displayedRows.isEmpty {
                EmptyListNote(
                    title: "No AI agents running",
                    detail: "Finds Claude Code, Codex, Cursor, Ollama, and more."
                )
            } else {
                ForEach(displayedRows) { row in
                    let rowID = row.id
                    let agent = row.agent
                    let isHovered = rowOrder.hoveredRowID == rowID
                    let armed = actions.armedRowAction?.id == rowID ? actions.armedRowAction : nil
                    let active = actions.activeRowAction?.id == rowID ? actions.activeRowAction : nil
                    let instances = actions.instances(for: row.control, snapshotDate: observation.snapshot.date)
                    let policy = RowActionPolicy(
                        control: row.control,
                        instancePIDs: instances.map(\.processIdentifier),
                        throttledPIDs: monitor.throttledPIDs
                    )
                    let canSignalCLI = policy.canSignal
                    let canThrottle = policy.canThrottle
                    let iconKind: ContributorRowIcon = row.control.primaryApplicationPath.map(ContributorRowIcon.app)
                        ?? .agent(id: agent.id, kind: agent.kind)
                    let popoverID = PopoverID.agentAdvisor(agent.id)
                    let onOptimize: () -> Void = {
                        popovers.toggle(popoverID, fromKeyboard: false)
                    }
                    let onThrottleToggle: () -> Void = {
                        if row.isThrottled {
                            actions.unthrottleTree(name: agent.name, control: row.control) {
                                monitor.refreshAndSyncThrottle()
                            }
                        } else {
                            actions.throttleTree(name: agent.name, control: row.control) {
                                monitor.refreshAndSyncThrottle()
                            }
                        }
                    }
                    let onResume: (() -> Void)? = {
                        guard row.control.isStopped, let pid = row.control.primaryPID, canSignalCLI else { return nil }
                        return {
                            actions.resumeProcess(pid: pid, birth: row.control.primaryBSDBirth, name: agent.name) {
                                monitor.refreshAndSyncThrottle()
                            }
                        }
                    }()
                    let onForceStop: (() -> Void)? = {
                        if !instances.isEmpty {
                            return {
                                actions.executeForceQuitApp(rowID: rowID, name: agent.name, control: row.control) {
                                    monitor.refreshAndSyncThrottle()
                                }
                            }
                        }
                        if let pid = row.control.primaryPID, canSignalCLI {
                            return {
                                actions.executeStopProcess(
                                    rowID: rowID,
                                    pid: pid,
                                    birth: row.control.primaryBSDBirth,
                                    name: agent.name,
                                    bundlePath: row.control.primaryApplicationPath,
                                    force: true
                                ) { monitor.refreshAndSyncThrottle() }
                            }
                        }
                        return nil
                    }()

                    InteractiveUsageRow(
                        iconKind: iconKind,
                        name: agent.name,
                        subtitle: row.subtitle,
                        fraction: row.barFraction,
                        value: row.displayedCPU,
                        barTint: row.isThrottled ? Theme.emerald(scheme) : Theme.severityFill(row.severity, scheme),
                        valueTint: row.isDimmed ? Theme.mutedText(scheme)
                            : (row.isEmphasized ? Color.primary : Theme.mutedText(scheme)),
                        dimmed: row.isDimmed,
                        hovered: isHovered,
                        hasTrailingActions: true,
                        primaryAction: .agentControls(
                            isThrottled: row.isThrottled,
                            isPaused: row.control.isStopped,
                            optionHeld: rowOrder.optionHeld,
                            canControl: canThrottle,
                            onThrottleToggle: onThrottleToggle,
                            onResume: onResume,
                            onOptimize: onOptimize,
                            onForceStop: onForceStop
                        ),
                        armedAction: armed,
                        activeAction: active,
                        onConfirmArmed: { actions.confirmArmedAction() },
                        onCancelArmed: { actions.disarmInlineAction() },
                        onForceEscalateActive: { actions.forceEscalateActiveAction() },
                        onTap: onOptimize
                    ) {
                        agentActionsMenu(
                            rowID: rowID,
                            row: row,
                            instances: instances,
                            canSignalCLI: canSignalCLI,
                            canThrottle: canThrottle,
                            onOptimize: onOptimize,
                            onThrottleToggle: onThrottleToggle,
                            rowHovered: isHovered
                        )
                    }
                    .help(row.tooltip)
                    .popover(isPresented: popovers.binding(for: popoverID), arrowEdge: .trailing) {
                        AgentAdvisorPopover(
                            report: AgentAdvisor.analyze(
                                agent: agent,
                                snapshot: observation.snapshot,
                                isThrottled: row.isThrottled
                            ),
                            workerNames: agent.workerNames,
                            isThrottled: row.isThrottled,
                            canThrottle: canThrottle,
                            onThrottleToggle: {
                                onThrottleToggle()
                                popovers.dismissAll()
                            },
                            onCopySnippet: { snippet in
                                actions.copyGuardrailSnippet(snippet)
                                popovers.dismissAll()
                            }
                        )
                        .modifier(OriginPopoverReveal(edge: .trailing, skipAnimation: popovers.shouldSkipRevealAnimation))
                        .presentationBackground(Theme.raised(scheme))
                    }
                    .onDisappear { popovers.dismissIfActive(popoverID) }
                }
            }
        }
        .background(
            InlineRowHoverTracker(
                rowCount: displayedRows.count,
                rowHeight: Metrics.rowHeight,
                rowSpacing: Metrics.rowSpacing,
                onHoverIndex: { index in
                    rowOrder.updateHover(index: index, orderedIDs: displayedIDs, locked: rowLocked)
                },
                onOptionHeld: { held in
                    rowOrder.setOptionHeld(held)
                }
            )
        )
        .onChange(of: rowLocked) { _, locked in
            rowOrder.syncLock(locked: locked, orderedIDs: displayedIDs)
        }
    }

    @ViewBuilder
    private func agentActionsMenu(
        rowID: String,
        row: ProjectedAgentRow,
        instances: [NSRunningApplication],
        canSignalCLI: Bool,
        canThrottle: Bool,
        onOptimize: @escaping () -> Void,
        onThrottleToggle: @escaping () -> Void,
        rowHovered: Bool
    ) -> some View {
        let agent = row.agent
        let control = row.control
        let hasSecondaryActions = !instances.isEmpty || (control.primaryPID != nil && canSignalCLI)
        Menu {
            Button("Optimize…", action: onOptimize)
            if canThrottle {
                Button(row.isThrottled ? "Restore speed" : "Shift to E-cores", action: onThrottleToggle)
            }
            if hasSecondaryActions {
                Divider()
            }
            if !instances.isEmpty {
                if actions.hasRegularWindowInstance(instances) {
                    Button("Show app") { actions.show(control) }
                    Button("Hide app") { actions.hide(control) }
                    Divider()
                }
                Button(instances.count > 1 ? "Quit all \(instances.count) instances…" : "Quit app") {
                    actions.requestQuitApp(rowID: rowID, name: agent.name, control: control) {
                        monitor.refreshAndSyncThrottle()
                    }
                }
                Button(instances.count > 1 ? "Force Quit all \(instances.count) instances…" : "Force Quit app…", role: .destructive) {
                    actions.armQuitApp(rowID: rowID, name: agent.name, control: control, force: true) {
                        monitor.refreshAndSyncThrottle()
                    }
                }
            } else if let pid = control.primaryPID, canSignalCLI {
                if control.isStopped {
                    Button("Resume tree") {
                        actions.resumeProcess(pid: pid, birth: control.primaryBSDBirth, name: agent.name) {
                            monitor.refreshAndSyncThrottle()
                        }
                    }
                } else {
                    Button("Pause tree") {
                        actions.pauseProcess(pid: pid, birth: control.primaryBSDBirth, name: agent.name) {
                            monitor.refreshAndSyncThrottle()
                        }
                    }
                }
                Button("Copy PID \(String(pid))") { actions.copyPID(pid) }
                if let exe = control.executablePath {
                    Button("Show in Finder") { actions.revealBinary(at: exe) }
                }
                Divider()
                Button("Stop tree…") {
                    actions.armStopProcess(
                        rowID: rowID,
                        pid: pid,
                        birth: control.primaryBSDBirth,
                        name: agent.name,
                        bundlePath: control.primaryApplicationPath,
                        force: false
                    ) { monitor.refreshAndSyncThrottle() }
                }
                Button("Force Stop tree…", role: .destructive) {
                    actions.armStopProcess(
                        rowID: rowID,
                        pid: pid,
                        birth: control.primaryBSDBirth,
                        name: agent.name,
                        bundlePath: control.primaryApplicationPath,
                        force: true
                    ) { monitor.refreshAndSyncThrottle() }
                }
            }
        } label: {
            ellipsisLabel(rowHovered: rowHovered)
        }
        .menuStyle(.button)
        .buttonStyle(PressButtonStyle(pressedScale: 0.97))
        .menuIndicator(.hidden)
        .focusable(false)
        .focusEffectDisabled()
        .accessibilityLabel("Actions for \(agent.name)")
        .help("\(agent.name) actions")
    }

    @ViewBuilder
    private func actionsMenu(
        rowID: String,
        name: String,
        control: ContributorControl,
        instances: [NSRunningApplication],
        policy: RowActionPolicy,
        onInspectWorkload: @escaping () -> Void,
        rowHovered: Bool
    ) -> some View {
        if !instances.isEmpty {
            Menu {
                Button("Inspect…", action: onInspectWorkload)
                Divider()
                if actions.hasRegularWindowInstance(instances) {
                    Button("Show app") { actions.show(control) }
                    Button("Hide app") { actions.hide(control) }
                    Divider()
                }
                if policy.canThrottle {
                    Button(policy.isThrottled ? "Restore speed" : "Shift to E-cores") {
                        if policy.isThrottled {
                            actions.unthrottleTree(name: name, control: control) { monitor.refreshAndSyncThrottle() }
                        } else {
                            actions.throttleTree(name: name, control: control) { monitor.refreshAndSyncThrottle() }
                        }
                    }
                    Divider()
                }
                if instances.count == 1 {
                    Button("Quit app") {
                        actions.requestQuitApp(rowID: rowID, name: name, control: control) { monitor.refreshAndSyncThrottle() }
                    }
                    Button("Force Quit app…", role: .destructive) {
                        actions.armQuitApp(rowID: rowID, name: name, control: control, force: true) { monitor.refreshAndSyncThrottle() }
                    }
                } else {
                    ForEach(instances, id: \.processIdentifier) { instance in
                        Button("Quit instance \(String(instance.processIdentifier))") {
                            actions.requestQuitApp(
                                rowID: rowID,
                                name: name,
                                control: control,
                                onlyPID: instance.processIdentifier
                            ) { monitor.refreshAndSyncThrottle() }
                        }
                    }
                    Button("Quit all \(instances.count) instances…") {
                        actions.armQuitApp(rowID: rowID, name: name, control: control, force: false) { monitor.refreshAndSyncThrottle() }
                    }
                    Divider()
                    Button("Force Quit all \(instances.count) instances…", role: .destructive) {
                        actions.armQuitApp(rowID: rowID, name: name, control: control, force: true) { monitor.refreshAndSyncThrottle() }
                    }
                }
            } label: {
                ellipsisLabel(rowHovered: rowHovered)
            }
            .menuStyle(.button)
            .buttonStyle(PressButtonStyle(pressedScale: 0.97))
            .menuIndicator(.hidden)
            .focusable(false)
            .focusEffectDisabled()
            .accessibilityLabel("Actions for \(name)")
            .help("\(name) actions")
        } else if let pid = control.primaryPID, policy.canSignal {
            Menu {
                Button("Inspect…", action: onInspectWorkload)
                Divider()
                Button(policy.isThrottled ? "Restore speed" : "Shift to E-cores") {
                    if policy.isThrottled {
                        actions.unthrottleTree(name: name, control: control) {
                            monitor.refreshAndSyncThrottle()
                        }
                    } else {
                        actions.throttleTree(name: name, control: control) {
                            monitor.refreshAndSyncThrottle()
                        }
                    }
                }
                if control.isStopped {
                    Button("Resume tree") {
                        actions.resumeProcess(pid: pid, birth: control.primaryBSDBirth, name: name) {
                            monitor.refreshAndSyncThrottle()
                        }
                    }
                } else {
                    Button("Pause tree") {
                        actions.pauseProcess(pid: pid, birth: control.primaryBSDBirth, name: name) {
                            monitor.refreshAndSyncThrottle()
                        }
                    }
                }
                Button("Copy PID \(String(pid))") { actions.copyPID(pid) }
                if let exe = control.executablePath {
                    Button("Show in Finder") { actions.revealBinary(at: exe) }
                }
                Divider()
                Button("Stop tree…") {
                    actions.armStopProcess(
                        rowID: rowID,
                        pid: pid,
                        birth: control.primaryBSDBirth,
                        name: name,
                        bundlePath: control.primaryApplicationPath,
                        force: false
                    ) { monitor.refreshAndSyncThrottle() }
                }
                Button("Force Stop tree…", role: .destructive) {
                    actions.armStopProcess(
                        rowID: rowID,
                        pid: pid,
                        birth: control.primaryBSDBirth,
                        name: name,
                        bundlePath: control.primaryApplicationPath,
                        force: true
                    ) { monitor.refreshAndSyncThrottle() }
                }
            } label: {
                ellipsisLabel(rowHovered: rowHovered)
            }
            .menuStyle(.button)
            .buttonStyle(PressButtonStyle(pressedScale: 0.97))
            .menuIndicator(.hidden)
            .focusable(false)
            .focusEffectDisabled()
            .accessibilityLabel("Process actions for \(name)")
            .help("\(name) actions (PID \(pid))")
        }
    }

    @ViewBuilder
    private func processActionsMenu(
        rowID: String,
        row: ProjectedProcessRow,
        rowHovered: Bool
    ) -> some View {
        let process = row.process
        let control = row.control
        let canControl = row.policy.canSignal
        if row.hasActions {
            Menu {
                if canControl {
                    let isThrottled = row.policy.isThrottled
                    Button(isThrottled ? "Restore speed" : "Shift to E-cores") {
                        if isThrottled {
                            actions.unthrottleTree(name: process.name, control: control.treeControl(pid: process.pid)) {
                                monitor.refreshAndSyncThrottle()
                            }
                        } else {
                            actions.throttleTree(name: process.name, control: control.treeControl(pid: process.pid)) {
                                monitor.refreshAndSyncThrottle()
                            }
                        }
                    }
                    if control.isStopped {
                        Button("Resume tree") {
                            actions.resumeProcess(pid: process.pid, birth: control.bsdBirth, name: process.name) {
                                monitor.refreshAndSyncThrottle()
                            }
                        }
                    } else {
                        Button("Pause tree") {
                            actions.pauseProcess(pid: process.pid, birth: control.bsdBirth, name: process.name) {
                                monitor.refreshAndSyncThrottle()
                            }
                        }
                    }
                }
                Button("Copy PID \(String(process.pid))") { actions.copyPID(process.pid) }
                if let exe = control.executablePath {
                    Button("Show in Finder") { actions.revealBinary(at: exe) }
                }
                if canControl {
                    Divider()
                    Button("Stop tree…") {
                        actions.armStopProcess(
                            rowID: rowID,
                            pid: process.pid,
                            birth: control.bsdBirth,
                            name: process.name,
                            force: false
                        ) { monitor.refreshAndSyncThrottle() }
                    }
                    Button("Force Stop tree…", role: .destructive) {
                        actions.armStopProcess(
                            rowID: rowID,
                            pid: process.pid,
                            birth: control.bsdBirth,
                            name: process.name,
                            force: true
                        ) { monitor.refreshAndSyncThrottle() }
                    }
                }
            } label: {
                ellipsisLabel(rowHovered: rowHovered)
            }
            .menuStyle(.button)
            .buttonStyle(PressButtonStyle(pressedScale: 0.97))
            .menuIndicator(.hidden)
            .focusable(false)
            .focusEffectDisabled()
            .accessibilityLabel("Actions for \(process.name) PID \(process.pid)")
            .help("\(process.name) actions (PID \(process.pid))")
        }
    }

    private func ellipsisLabel(rowHovered: Bool) -> some View {
        InlineEllipsisLabel(rowHovered: rowHovered)
    }

    // MARK: Footer

    private var footer: some View {
        let settingsOpen = popovers.isPresented(.settings)
        return HStack(spacing: 0) {
            CopyFooterControl(
                copyState: monitor.copyState,
                tint: copyButtonTint,
                label: monitor.copyState.help,
                disabled: monitor.observation == nil,
                externalPressed: shortcutsBridge.copyShortcutPressed,
                onSelect: { format in
                    monitor.copyReadings(format: format)
                },
                onHoverChanged: { hovered in
                    monitor.setCopyHovered(hovered)
                }
            )

            FooterButton(
                symbol: "waveform.path.ecg",
                title: "Activity",
                tint: Theme.mutedText(scheme),
                label: "Open Activity Monitor"
            ) {
                let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor")
                    ?? URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
                NSWorkspace.shared.open(url)
            }

            Spacer()

            FooterButton(
                symbol: "gearshape",
                title: "Settings",
                tint: settingsOpen ? Color.primary : Theme.mutedText(scheme),
                isActive: settingsOpen,
                externalPressed: viewState.gearShortcutPressed,
                label: "Settings (⌘,)"
            ) {
                popovers.toggle(.settings, fromKeyboard: false)
            }
            .popover(isPresented: popovers.binding(for: .settings), arrowEdge: .top) {
                SettingsPopover(monitor: monitor, preferences: preferences)
                    .modifier(OriginPopoverReveal(edge: .top, skipAnimation: popovers.shouldSkipRevealAnimation))
                    .presentationBackground(Theme.card(scheme))
            }

            FooterIconSurface(
                symbol: "questionmark.circle",
                tint: Theme.mutedText(scheme),
                isActive: popovers.isPresented(.about)
            )
            .accessibilityLabel("About these readings")
            .help("About HeatWatch")
            .explainer("About HeatWatch", id: .about, edge: .top, pressedScale: 0.97) {
                Explain.about
            }

            Rectangle()
                .fill(Theme.divider(scheme))
                .frame(width: Theme.hairline(displayScale), height: 14)
                .padding(.horizontal, 4)
                .accessibilityHidden(true)

            FooterButton(
                symbol: "power",
                title: "Quit",
                tint: Theme.mutedText(scheme),
                hoverTint: Theme.coral(scheme),
                label: "Quit HeatWatch (⌘Q)"
            ) {
                NSApplication.shared.terminate(nil)
            }
        }
        .font(IconSize.footer)
        .focusEffectDisabled()
    }

    private var copyButtonTint: Color {
        switch monitor.copyState {
        case .idle: return Theme.mutedText(scheme)
        case .copied: return Theme.emerald(scheme)
        case .failed: return Theme.coral(scheme)
        }
    }
}

// MARK: Preferences Popover

private struct SettingsPopover: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var preferences: Preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Settings")
                .font(TypeRamp.popoverTitle)
                .tracking(TypeRamp.popoverTitleTracking)
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 8) {
                settingRow("Units", selection: $preferences.temperatureUnit, options: TemperatureUnit.allCases) {
                    $0 == .celsius ? "Celsius" : "Fahrenheit"
                }
                settingRow("Menu bar", selection: $preferences.menuBarStyle, options: MenuBarStyle.allCases) { $0.label }
                settingRow("Sampling", selection: $preferences.samplingProfile,
                           options: [.smart, .fast, .balanced, .saver]) { $0.label }
                Text(preferences.samplingProfile.description)
                    .font(TypeRamp.caption)
                    .foregroundStyle(Theme.mutedText(scheme))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Rectangle()
                .fill(Theme.divider(scheme))
                .frame(height: Theme.hairline(displayScale))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                SettingsToggleRow(
                    title: "Scale CPU to all cores",
                    detail: preferences.normalizeCPUByChip ? "100% = all cores busy" : "100% = one core busy",
                    help: "On: 100% means all cores are busy. Off: apps can exceed 100%.",
                    isOn: $preferences.normalizeCPUByChip
                )
                SettingsToggleRow(title: "Heat & runaway alerts", isOn: $preferences.alertsEnabled)
                if preferences.canConfigureLaunchAtLogin {
                    SettingsToggleRow(
                        title: "Launch at login",
                        detail: preferences.launchAtLoginIssue,
                        isOn: $preferences.launchAtLogin
                    )
                }
            }

            Rectangle()
                .fill(Theme.divider(scheme))
                .frame(height: Theme.hairline(displayScale))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text("Agent guardrails")
                    .font(TypeRamp.title)
                    .padding(.bottom, 2)
                    .accessibilityAddTraits(.isHeader)
                SettingsToggleRow(
                    title: "Throttle hot agents",
                    detail: "Shifts to E-cores after \(Int(AgentGuardEngine.hotThrottleDelaySeconds))s of heat.",
                    help: "Shifts a hot agent to E-cores. Undo below.",
                    isOn: $preferences.autoThrottleHotAgents
                )
                SettingsToggleRow(
                    title: "Pause detached workers",
                    detail: "Pauses busy workers with no parent.",
                    help: "Pauses busy workers whose parent has quit. Resume below.",
                    isOn: $preferences.autoPauseDetachedAgentWorkers
                )
                GuardActivitySection(
                    log: monitor.guardLog,
                    guardsOn: preferences.autoThrottleHotAgents || preferences.autoPauseDetachedAgentWorkers,
                    exemptNames: $preferences.guardExemptNames,
                    undo: { monitor.undoGuardEvent(id: $0) },
                    allow: { monitor.exemptAndUndoGuardEvent(id: $0) }
                )
            }
        }
        .padding(16)
        .popoverOverflow(width: 328, maxHeight: 550)
        .onAppear { preferences.syncLaunchAtLogin() }
    }

    private func settingRow<Value: Hashable>(
        _ title: String, selection: Binding<Value>, options: [Value], label: @escaping (Value) -> String
    ) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(TypeRamp.popoverBody)
                .frame(width: 80, alignment: .leading)
                .accessibilityHidden(true)
            Segmented(selection: selection, options: options.map { (label($0), $0, nil) })
                .modifier(SegmentedKeyboardControl(title: title, selection: selection, options: options))
            Spacer(minLength: 0)
        }
        .frame(minHeight: 26)
    }
}

private struct SettingsToggleRow: View {
    let title: String
    var detail: String?
    var help: String?
    @Binding var isOn: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(TypeRamp.popoverBody)
                if let detail {
                    Text(detail)
                        .font(TypeRamp.caption)
                        .foregroundStyle(Theme.mutedText(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .frame(minHeight: 26)
        .help(help ?? "")
        .accessibilityLabel(title)
        .accessibilityHint(help ?? detail ?? "")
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
                .frame(height: 20)
                HStack(alignment: .lastTextBaseline) {
                    skeletonPill(width: 118, height: 38)
                    Spacer()
                    skeletonPill(width: 68, height: 14)
                }
                .frame(height: Metrics.readingHeight)
                .padding(.top, 4)
                Capsule()
                    .fill(Theme.track(scheme))
                    .frame(height: Metrics.meterHeight)
                    .frame(height: MeterBar.markerSize, alignment: .center)
                    .padding(.top, 8)
            }

            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        skeletonPill(width: 76, height: 14)
                        Spacer()
                        skeletonPill(width: 64, height: 10)
                    }
                    .frame(height: 22)
                    VStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Theme.skeletonFill(scheme))
                            .frame(height: 64)
                        HStack {
                            skeletonPill(width: 24, height: 8)
                            Spacer()
                            skeletonPill(width: 20, height: 8)
                            Spacer()
                            skeletonPill(width: 22, height: 8)
                        }
                        .padding(.trailing, 32)
                        .frame(height: 10)
                    }
                    .frame(height: 80)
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
                        VStack(alignment: .leading, spacing: 4) {
                            skeletonPill(width: 44, height: 11)
                                .frame(height: 14)
                            skeletonPill(width: 56, height: 18)
                                .frame(height: 22, alignment: .leading)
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
                    skeletonPill(width: 118, height: 24)
                        .frame(height: 28)
                }
                Color.clear.frame(height: 2)
                ContributorSkeleton(active: active, animate: false)
                    .frame(height: Metrics.listHeight, alignment: .top)
            }
            .padding(.top, Metrics.sectionGap)
        }
        .accessibilityElement(children: .ignore)
        .opacity(pulse.pulsing && active && !reduceMotion ? 0.62 : 1.0)
        .onAppear { startBreathIfNeeded() }
        .onDisappear { pulse.pulsing = false }
        .onChange(of: active) { _, _ in startBreathIfNeeded() }
        .onChange(of: reduceMotion) { _, _ in startBreathIfNeeded() }
    }

    private func startBreathIfNeeded() {
        guard active, !reduceMotion else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                pulse.pulsing = false
            }
            return
        }
        withAnimation(Motion.skeletonPulse.repeatForever(autoreverses: true)) {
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
    var animate: Bool = true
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
                        .frame(width: 20, height: 20)
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Theme.skeletonFill(scheme))
                        .frame(width: nameWidths[index % nameWidths.count], height: 11)
                    Spacer(minLength: 6)
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(Theme.track(scheme))
                        .frame(width: 54, height: 3)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Theme.skeletonFill(scheme))
                        .frame(width: 30, height: 11)
                        .frame(width: 42, alignment: .trailing)
                    Color.clear.frame(width: 26, height: 28)
                }
                .padding(.horizontal, Metrics.rowBleed)
                .padding(.vertical, 6)
                .frame(height: Metrics.rowHeight)
            }
        }
        .padding(.horizontal, -Metrics.rowBleed)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading likely contributors")
        .opacity(animate && pulse.pulsing && active && !reduceMotion ? 0.62 : 1.0)
        .onAppear { startBreathIfNeeded() }
        .onDisappear { pulse.pulsing = false }
        .onChange(of: active) { _, _ in startBreathIfNeeded() }
        .onChange(of: reduceMotion) { _, _ in startBreathIfNeeded() }
    }

    private func startBreathIfNeeded() {
        guard animate, active, !reduceMotion else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                pulse.pulsing = false
            }
            return
        }
        withAnimation(Motion.skeletonPulse.repeatForever(autoreverses: true)) {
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
    static let panelRadius: CGFloat = 16
    static let inset: CGFloat = 16
    static let cardRadius: CGFloat = 10
    static let controlRadius: CGFloat = 6
    static let cardPadding: CGFloat = 12
    static let cardGap: CGFloat = 8
    static let heroGap: CGFloat = 14
    static let readingHeight: CGFloat = 54
    static let meterHeight: CGFloat = 3
    static let sectionGap: CGFloat = 16
    static let rowBleed: CGFloat = 8
    static let scrollGutter: CGFloat = 5
    static let rowHeight: CGFloat = 35
    static let rowSpacing: CGFloat = 2
    /// Rows visible without scrolling. It sets the list height and the skeleton.
    static let rowLimit = 5
    /// Rows the list holds. Rows past `rowLimit` scroll.
    static let rowCapacity = 12
    static let listHeight = CGFloat(rowLimit) * rowHeight + CGFloat(rowLimit - 1) * rowSpacing
    static let segmentPadding: CGFloat = 2
}

struct StatusChip: View {
    let text: String
    var systemImage: String?
    let hue: SignalHue
    var isActive = false
    @StateObject private var hover = HoverState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let lit = hover.hovering || isActive
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(IconSize.badge)
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(TypeRamp.readoutSmall)
        }
        .foregroundStyle(Theme.ink(hue, scheme))
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(lit || hue != .amber ? Theme.wash(hue, scheme, lit: lit) : Color.clear,
                    in: RoundedRectangle(cornerRadius: Metrics.controlRadius))
        .fixedSize()
        .contentShape(Rectangle())
        .onHover { hover.hovering = $0 }
        .onDisappear { hover.hovering = false }
        .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: lit)
    }
}

/// Memory alert chip. It shows only while macOS reports warning or critical memory pressure.
private struct MemoryChip: View {
    let snapshot: Snapshot
    let hue: SignalHue
    var isActive = false

    private var label: String {
        snapshot.memoryPressure == .critical ? "Memory critical" : "Memory low"
    }

    private var spokenSwap: String {
        snapshot.memory.swapUsedBytes.map { ", \(MemoryFormat.bytes($0)) swap used" } ?? ""
    }

    var body: some View {
        StatusChip(
            text: label,
            systemImage: "memorychip",
            hue: hue,
            isActive: isActive
        )
        .help("Memory pressure, swap, and largest apps")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Memory pressure \(snapshot.memoryPressure.rawValue.lowercased())\(spokenSwap)")
    }
}

/// Mean clock of active CPU cores. Dimmer than the chip name beside it.
private struct ClockLabel: View {
    let gigahertz: Double
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let text = String(format: "%.1f GHz", gigahertz)
        Text(text)
            .font(TypeRamp.body.monospacedDigit())
            .foregroundStyle(Theme.mutedText(scheme))
            .fixedSize()
            .help("Average clock of active CPU cores")
            .accessibilityLabel("CPU clock speed \(text)")
    }
}

/// macOS heat pressure. Normal shows the chip name in quiet text. Raised states show a tinted chip.
private struct PressurePill: View {
    let state: ThermalPressure
    let chip: String
    var isActive = false
    @StateObject private var hover = HoverState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var raisedLabel: String {
        switch state {
        case .warm: return "Heat raised"
        case .high: return "Heat high"
        case .critical: return "Heat critical"
        case .normal, .unknown: return ""
        }
    }

    var body: some View {
        Group {
            if state.isElevated {
                StatusChip(
                    text: raisedLabel,
                    systemImage: state == .warm ? "thermometer.medium" : "exclamationmark.triangle.fill",
                    hue: Theme.thermalHue(state) ?? .amber,
                    isActive: isActive
                )
                .help("Heat pressure: \(state.rawValue.lowercased())")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("macOS heat pressure \(state.rawValue.lowercased())")
            } else {
                let lit = hover.hovering || isActive
                Text(chip.isEmpty ? "Pressure \(state.rawValue.lowercased())" : chip)
                    .font(TypeRamp.body)
                    .foregroundStyle(lit ? Color.primary : Theme.mutedText(scheme))
                    .background {
                        RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                            .fill(lit ? Theme.hoverFill(scheme) : Color.clear)
                            .padding(.horizontal, -6)
                            .padding(.vertical, -2)
                    }
                    .contentShape(Rectangle())
                    .onHover { hover.hovering = $0 }
                    .onDisappear { hover.hovering = false }
                    .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: lit)
                    .help("Heat pressure: \(state.rawValue.lowercased())")
                    .accessibilityLabel(chip.isEmpty
                                        ? "macOS heat pressure \(state.rawValue.lowercased())"
                                        : "\(chip), macOS heat pressure \(state.rawValue.lowercased())")
            }
        }
    }
}

private struct Segmented<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(String, Value, String?)]
    @Namespace private var thumbNamespace
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let thumbDepth = Theme.thumbElevation(scheme, displayScale: displayScale)
        HStack(spacing: 0) {
            ForEach(options, id: \.1) { title, value, helpText in
                SegmentOption(
                    title: title,
                    helpText: helpText,
                    selected: selection == value,
                    thumbDepth: thumbDepth,
                    thumbNamespace: thumbNamespace
                ) {
                    guard selection != value else { return }
                    selection = value
                }
            }
        }
        .padding(Metrics.segmentPadding)
        .fixedSize()
        .accessibilityElement(children: .contain)
        // Only the thumb animates. The content that the selection drives sets its own motion.
        .animation(reduceMotion ? Motion.reducedFade : Motion.segment, value: selection)
    }
}

/// Makes a segmented control one Tab stop. The arrow keys move the selection with no animation.
private struct SegmentedKeyboardControl<Value: Hashable>: ViewModifier {
    let title: String
    @Binding var selection: Value
    let options: [Value]

    func body(content: Content) -> some View {
        content
            .contentShape(.focusEffect, RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
            .focusable(true, interactions: .activate)
            .onMoveCommand { direction in
                switch direction {
                case .left: move(by: -1)
                case .right: move(by: 1)
                default: break
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(title)
    }

    private func move(by offset: Int) {
        guard let index = options.firstIndex(of: selection), options.indices.contains(index + offset) else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { selection = options[index + offset] }
    }
}

private struct SegmentOption: View {
    let title: String
    let helpText: String?
    let selected: Bool
    let thumbDepth: SurfaceElevation
    let thumbNamespace: Namespace.ID
    let action: () -> Void
    @StateObject private var hover = HoverState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let button = Button {
            guard !selected else { return }
            action()
        } label: {
            Text(title)
                .font(TypeRamp.caption)
                .foregroundStyle(selected || hover.hovering ? Color.primary : Theme.mutedText(scheme))
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background {
                    if selected {
                        let thumbShape = RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                        thumbShape
                            .fill(Theme.segmentThumb(scheme))
                            .overlay(thumbShape.strokeBorder(thumbDepth.ring, lineWidth: thumbDepth.ringWidth))
                            // Under Reduce Motion each thumb has its own ID, so it fades and does not slide.
                            .matchedGeometryEffect(id: reduceMotion ? title : "thumb", in: thumbNamespace)
                    }
                }
                .contentShape(Rectangle())
        }

        Group {
            if selected {
                button.buttonStyle(.plain)
            } else {
                button.buttonStyle(PressButtonStyle(pressedScale: 0.97))
            }
        }
        .focusable(false)
        .focusEffectDisabled()
        .onHover { hover.hovering = $0 }
        .onDisappear { hover.hovering = false }
        .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: hover.hovering)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(helpText ?? title)
    }
}

private struct InlineEllipsisLabel: View {
    let rowHovered: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Image(systemName: "ellipsis")
            .font(IconSize.inline)
            .foregroundStyle(rowHovered ? Color.primary : Theme.mutedText(scheme))
            .frame(width: 24, height: 24)
            .background(
                rowHovered ? Theme.hoverFill(scheme) : Color.clear,
                in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
            )
            .frame(width: 26, height: 28)
            .contentShape(Rectangle())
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
    }
}

private struct CopyFooterControl: View {
    let copyState: CopyState
    let tint: Color
    let label: String
    let disabled: Bool
    let externalPressed: Bool
    let onSelect: (ExportFormat) -> Void
    let onHoverChanged: (Bool) -> Void
    @StateObject private var primaryHover = HoverState()
    @StateObject private var chevronHover = HoverState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var splitActive: Bool {
        !disabled && (primaryHover.hovering || chevronHover.hovering || externalPressed)
    }

    var body: some View {
        let leftShape = UnevenRoundedRectangle(
            topLeadingRadius: Metrics.controlRadius,
            bottomLeadingRadius: Metrics.controlRadius,
            bottomTrailingRadius: 0,
            topTrailingRadius: 0,
            style: .continuous
        )
        let rightShape = UnevenRoundedRectangle(
            topLeadingRadius: 0,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: Metrics.controlRadius,
            topTrailingRadius: Metrics.controlRadius,
            style: .continuous
        )

        HStack(spacing: 0) {
            Button {
                onSelect(.compact)
            } label: {
                HStack(spacing: 4) {
                    ZStack {
                        swapIcon("doc.on.doc", active: copyState == .idle,
                                 color: disabled ? Theme.disabledText(scheme) : tint)
                        swapIcon("checkmark", active: copyState == .copied, color: tint)
                        swapIcon("exclamationmark.triangle", active: copyState == .failed, color: tint)
                    }
                    .frame(width: 14, height: 14)
                    .accessibilityHidden(true)
                    Text(copyState == .copied ? "Copied" : "Copy")
                        .font(TypeRamp.caption)
                        .foregroundStyle(disabled ? Theme.disabledText(scheme) : tint)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 7)
                .frame(height: 28)
                .background(primaryBackground, in: leftShape)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressButtonStyle(pressedScale: 0.97))
            .focusable(false)
            .focusEffectDisabled()
            .disabled(disabled)
            .onHover { hovering in
                primaryHover.hovering = hovering
                onHoverChanged(hovering || chevronHover.hovering)
            }
            .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: splitActive)
            .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: primaryHover.hovering)
            .contextMenu {
                Button("Copy compact JSON (⌘C)") { onSelect(.compact) }
                Button("Copy redacted JSON (⇧⌘C)") { onSelect(.redacted) }
                Divider()
                Button("Copy JSON with history") { onSelect(.full) }
            }
            .accessibilityLabel(label)
            .help(copyState == .idle ? "Copy compact JSON (⌘C)" : label)

            Rectangle()
                .fill(Theme.divider(scheme))
                .frame(width: Theme.hairline(displayScale), height: 14)
                .opacity(splitActive ? 1 : 0)
                .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: splitActive)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            Menu {
                Button("Copy compact JSON (⌘C)") { onSelect(.compact) }
                Button("Copy redacted JSON (⇧⌘C)") { onSelect(.redacted) }
                Divider()
                Button("Copy JSON with history") { onSelect(.full) }
            } label: {
                Image(systemName: "chevron.down")
                    .font(IconSize.disclosure)
                    .foregroundStyle(
                        disabled
                            ? Theme.disabledText(scheme)
                            : (chevronHover.hovering ? Color.primary : Theme.mutedText(scheme))
                    )
                    .frame(width: 16, height: 28)
                    .background(chevronBackground, in: rightShape)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(PressButtonStyle(pressedScale: 0.97))
            .menuIndicator(.hidden)
            .disabled(disabled)
            .frame(width: 16, height: 28)
            .focusable(false)
            .focusEffectDisabled()
            .onHover { hovering in
                chevronHover.hovering = hovering
                onHoverChanged(hovering || primaryHover.hovering)
            }
            .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: splitActive)
            .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: chevronHover.hovering)
            .accessibilityLabel("More copy formats")
            .help("More copy formats (⇧⌘C redacted)")
        }
        .padding(.leading, 2)
        .padding(.trailing, 4)
        .onDisappear {
            primaryHover.hovering = false
            chevronHover.hovering = false
            onHoverChanged(false)
        }
    }

    private var primaryBackground: Color {
        guard !disabled else { return .clear }
        if externalPressed { return Theme.pressFill(scheme) }
        if primaryHover.hovering { return Theme.hoverFill(scheme) }
        if splitActive { return Theme.hoverFill(scheme).opacity(0.45) }
        return .clear
    }

    private var chevronBackground: Color {
        guard !disabled else { return .clear }
        if chevronHover.hovering { return Theme.hoverFill(scheme) }
        if splitActive { return Theme.hoverFill(scheme).opacity(0.45) }
        return .clear
    }

    private func swapIcon(_ symbol: String, active: Bool, color: Color) -> some View {
        Image(systemName: symbol)
            .font(IconSize.inline)
            .foregroundStyle(color)
            .opacity(active ? 1 : 0)
            .scaleEffect(active || reduceMotion ? 1.0 : 0.90)
            .blur(radius: active || reduceMotion ? 0 : 2.0)
            .animation(reduceMotion ? Motion.reducedFade : Motion.iconSwap, value: active)
    }
}

private struct FooterIconSurface: View {
    let symbol: String
    let tint: Color
    var isActive = false
    @StateObject private var hover = HoverState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let lit = hover.hovering || isActive
        Image(systemName: symbol)
            .foregroundStyle(lit ? Color.primary : tint)
            .frame(width: 28, height: 28)
            .background(lit ? Theme.hoverFill(scheme) : Color.clear,
                        in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
            .padding(.horizontal, 2)
            .frame(width: 32, height: 28)
            .contentShape(Rectangle())
            .onHover { hover.hovering = $0 }
            .onDisappear { hover.hovering = false }
            .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: lit)
    }
}

private struct FooterButton: View {
    let symbol: String
    var title: String? = nil
    let tint: Color
    var hoverTint: Color? = nil
    var isActive = false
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
            return (hover.hovering || isActive) ? Color.primary : tint
        }()
        let resolvedBackground: Color = {
            guard !disabled else { return .clear }
            if externalPressed { return Theme.pressFill(scheme) }
            if hover.hovering || isActive { return Theme.hoverFill(scheme) }
            return .clear
        }()
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(IconSize.inline)
                    .accessibilityHidden(true)
                if let title {
                    Text(title)
                        .font(TypeRamp.caption)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .foregroundStyle(resolvedTint)
            .padding(.horizontal, title == nil ? 0 : 7)
            .frame(minWidth: title == nil ? 28 : nil, minHeight: 28, maxHeight: 28)
            .background(resolvedBackground,
                        in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
            .padding(.horizontal, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressButtonStyle(pressedScale: 0.97))
        .focusable(false)
        .focusEffectDisabled()
        .disabled(disabled)
        .onHover { hover.hovering = $0 }
        .onDisappear { hover.hovering = false }
        .animation(reduceMotion ? Motion.reducedFade : Motion.hover, value: hover.hovering || isActive)
        .accessibilityLabel(label)
        .help(label)
    }
}

struct SensorCell: View {
    let label: String
    let uppercase: Bool
    var charging = false
    let value: String?
    let isNumeric: Bool
    let detail: String?
    let scale: HeatScale?
    let reading: Double?
    var isActive = false
    @StateObject private var hover = HoverState()
    @Environment(\.isControlPressed) private var isPressed
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let validReading = reading.flatMap { $0.isFinite ? $0 : nil }
        let band = scale.flatMap { s in validReading.map { s.band(for: $0) } }
        let elevatedBand: (name: String, color: Color)? = {
            guard let band else { return nil }
            switch band.tone {
            case .high: return (band.name, Theme.coral(scheme))
            case .mid: return (band.name, Theme.mutedText(scheme))
            case .low: return nil
            }
        }()
        let spokenLabel: String = {
            var parts = [label]
            if let value {
                parts.append(detail.map { "\(value) \($0)" } ?? value)
            } else {
                parts.append("Unavailable")
            }
            if let elevatedBand { parts.append(elevatedBand.name) }
            if charging { parts.append("Charging") }
            return parts.joined(separator: ", ")
        }()
        let backgroundFill: Color = {
            if isPressed { return Theme.pressFill(scheme) }
            if hover.hovering || isActive { return Theme.cardHover(scheme) }
            return .clear
        }()

        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(label)
                    .font(TypeRamp.caption.weight(.medium))
                    .tracking(uppercase ? 0.25 : 0)
                    .foregroundStyle(hover.hovering || isActive ? Color.primary : Theme.mutedText(scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let elevatedBand {
                    Text(elevatedBand.name)
                        .font(TypeRamp.caption)
                        .foregroundStyle(elevatedBand.color)
                        .lineLimit(1)
                        .fixedSize()
                } else if hover.hovering || isActive {
                    Image(systemName: "info.circle")
                        .font(IconSize.micro)
                        .foregroundStyle(Theme.mutedText(scheme).opacity(isActive ? 0.85 : 0.55))
                        .accessibilityHidden(true)
                }
            }
            HStack(alignment: .lastTextBaseline, spacing: 4) {
                if let value {
                    if isNumeric {
                        Text(value)
                            .font(TypeRamp.value)
                            .tracking(TypeRamp.valueTracking)
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                    } else {
                        Text(value)
                            .font(TypeRamp.statusValue)
                            .tracking(TypeRamp.statusValueTracking)
                            .foregroundStyle(.primary)
                    }
                    if let detail {
                        Text(detail)
                            .font(TypeRamp.readoutSmall)
                            .foregroundStyle(Theme.mutedText(scheme))
                    }
                } else {
                    Text("Unavailable")
                        .font(TypeRamp.statusValue)
                        .tracking(TypeRamp.statusValueTracking)
                        .foregroundStyle(Theme.mutedText(scheme))
                }
                if charging {
                    Image(systemName: "bolt.fill")
                        .font(IconSize.micro)
                        .foregroundStyle(Theme.mutedText(scheme))
                        .accessibilityHidden(true)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .frame(height: 22, alignment: .leading)
        }
        .scaleEffect(isPressed && !reduceMotion ? 0.98 : 1.0)
        .animation(reduceMotion ? Motion.reducedFade : Motion.press, value: isPressed)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(backgroundFill, in: Rectangle())
        .contentShape(Rectangle())
        .onHover { hover.hovering = $0 }
        .onDisappear { hover.hovering = false }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
    }
}

// MARK: AI Agent Optimization & Guardrail Popover

private struct AgentAdvisorPopover: View {
    let report: AgentOptimizationReport
    let workerNames: [String]
    let isThrottled: Bool
    let canThrottle: Bool
    let onThrottleToggle: () -> Void
    let onCopySnippet: (String) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let primaryMetrics = Array(report.metrics.filter {
            $0.label == "CPU avg" || $0.label == "Memory" || $0.label == "Safe cap"
        }.prefix(3))
        let procMetric = report.metrics.first { $0.label == "Processes" }
        let diskMetric = report.metrics.first { $0.label == "Disk I/O" }

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(report.agentName)
                    .font(TypeRamp.popoverTitle)
                    .tracking(TypeRamp.popoverTitleTracking)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                Text(isThrottled ? "E-cores" : report.kind.rawValue)
                    .font(TypeRamp.caption.weight(.medium))
                    .foregroundStyle(isThrottled ? Theme.emerald(scheme) : Theme.mutedText(scheme))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (isThrottled ? Theme.wash(.emerald, scheme) : Theme.popoverWell(scheme)),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )
            }

            HStack(spacing: 6) {
                ForEach(primaryMetrics) { metric in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(metric.label == "CPU avg" ? "CPU" : (metric.label == "Safe cap" ? "Worker cap" : metric.label))
                            .font(TypeRamp.caption)
                            .foregroundStyle(Theme.mutedText(scheme))
                        Text(metric.value)
                            .font(TypeRamp.readoutSmall)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        Theme.popoverWell(scheme),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .accessibilityElement(children: .combine)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                if let procMetric {
                    infoRow("Processes", value: procMetric.value)
                }
                if let diskMetric {
                    infoRow("Disk I/O", value: diskMetric.value)
                }
                let conciseWorkers = shortenedWorkers(workerNames, agentName: report.agentName)
                if !conciseWorkers.isEmpty {
                    infoRow("Workers", value: conciseWorkers.joined(separator: ", "))
                }
            }

            Rectangle()
                .fill(Theme.divider(scheme))
                .frame(height: Theme.hairline(displayScale))
                .accessibilityHidden(true)

            HStack(spacing: 8) {
                if canThrottle {
                    Button(action: onThrottleToggle) {
                        HStack(spacing: 5) {
                            Image(systemName: isThrottled ? "bolt.fill" : "leaf.fill")
                                .font(IconSize.micro)
                                .accessibilityHidden(true)
                            Text(isThrottled ? "Restore speed" : "Shift to E-cores")
                                .font(TypeRamp.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(isThrottled ? Color.primary : Theme.emerald(scheme))
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(
                            (isThrottled ? Theme.hoverFill(scheme) : Theme.wash(.emerald, scheme)),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(
                                    isThrottled ? Theme.cardBorder(scheme) : Theme.emerald(scheme).opacity(0.32),
                                    lineWidth: Theme.hairline(displayScale)
                                )
                        )
                    }
                    .buttonStyle(PressButtonStyle(pressedScale: 0.97))
                }

                Spacer(minLength: 4)

                Button {
                    onCopySnippet(report.guardrailSnippet)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.on.doc")
                            .font(IconSize.micro)
                            .accessibilityHidden(true)
                        Text("Copy config")
                            .font(TypeRamp.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(
                        Theme.hoverFill(scheme),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Theme.cardBorder(scheme), lineWidth: Theme.hairline(displayScale))
                    )
                }
                .buttonStyle(PressButtonStyle(pressedScale: 0.97))
            }
        }
        .padding(14)
        .popoverOverflow(width: 288)
    }

    private func infoRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(TypeRamp.caption)
                .foregroundStyle(Theme.mutedText(scheme))
                .fixedSize()
            Spacer(minLength: 6)
            Text(value)
                .font(TypeRamp.readoutSmall)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .accessibilityElement(children: .combine)
    }

    private func shortenedWorkers(_ names: [String], agentName: String) -> [String] {
        let prefix = agentName + " "
        var seen: Set<String> = []
        var out: [String] = []
        for raw in names {
            var trimmed = raw.hasPrefix(prefix) ? String(raw.dropFirst(prefix.count)) : raw
            if trimmed == "Helper (Renderer)" { trimmed = "Renderer" }
            else if trimmed == "Helper (GPU)" { trimmed = "GPU" }
            else if trimmed == "Helper (Plugin)" { trimmed = "Plugin" }
            if seen.insert(trimmed).inserted {
                out.append(trimmed)
                if out.count == 3 { break }
            }
        }
        return out
    }
}

// MARK: Per-App / Browser Workload Inspector Popover (Concise Signal Rows, Zero Clutter)

private struct WorkloadInspectorPopover: View {
    let report: WorkloadReport
    let isThrottled: Bool
    let canThrottle: Bool
    let onThrottleToggle: () -> Void
    let onCopyPID: (Int32) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let elevatedSignals = report.extraMetrics.filter { $0.label != "Processes" }

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(report.name)
                    .font(TypeRamp.popoverTitle)
                    .tracking(TypeRamp.popoverTitleTracking)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                if isThrottled {
                    Text("E-cores")
                        .font(TypeRamp.caption.weight(.medium))
                        .foregroundStyle(Theme.emerald(scheme))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Theme.wash(.emerald, scheme),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                }
            }

            HStack(spacing: 6) {
                ForEach(report.metrics) { metric in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(metric.label)
                            .font(TypeRamp.caption)
                            .foregroundStyle(Theme.mutedText(scheme))
                        Text(metric.value)
                            .font(TypeRamp.readoutSmall)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        Theme.popoverWell(scheme),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .accessibilityElement(children: .combine)
                }
            }

            if !report.subsystems.isEmpty {
                // All lines use one row, or all use two rows, so no number is cut off.
                ViewThatFits(in: .horizontal) {
                    subsystemList(AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10)), wide: true)
                    subsystemList(AnyLayout(VStackLayout(alignment: .leading, spacing: 1)), wide: false)
                }
            }

            if !elevatedSignals.isEmpty {
                HStack(spacing: 10) {
                    ForEach(elevatedSignals.prefix(3)) { metric in
                        HStack(spacing: 4) {
                            Text(metric.label)
                                .font(TypeRamp.caption)
                                .foregroundStyle(Theme.mutedText(scheme))
                            Text(metric.value)
                                .font(TypeRamp.readoutSmall)
                                .foregroundStyle(.primary)
                        }
                        .lineLimit(1)
                        .accessibilityElement(children: .combine)
                    }
                }
            }

            if let tip = report.browserTip {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tip)
                        .font(TypeRamp.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let secondary = report.secondaryTip {
                        Text(secondary)
                            .font(TypeRamp.caption)
                            .foregroundStyle(Theme.mutedText(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    Theme.popoverWell(scheme),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
            }

            if canThrottle || report.hotPID != nil {
                Rectangle()
                    .fill(Theme.divider(scheme))
                    .frame(height: Theme.hairline(displayScale))
                    .accessibilityHidden(true)

                HStack(spacing: 8) {
                    if canThrottle {
                        Button(action: onThrottleToggle) {
                            HStack(spacing: 5) {
                                Image(systemName: isThrottled ? "bolt.fill" : "leaf.fill")
                                    .font(IconSize.micro)
                                    .accessibilityHidden(true)
                                Text(isThrottled ? "Restore speed" : "Shift to E-cores")
                                    .font(TypeRamp.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(isThrottled ? Color.primary : Theme.emerald(scheme))
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(
                                (isThrottled ? Theme.hoverFill(scheme) : Theme.wash(.emerald, scheme)),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(
                                        isThrottled ? Theme.cardBorder(scheme) : Theme.emerald(scheme).opacity(0.32),
                                        lineWidth: Theme.hairline(displayScale)
                                    )
                            )
                        }
                        .buttonStyle(PressButtonStyle(pressedScale: 0.97))
                    }

                    Spacer(minLength: 4)

                    if let hotPID = report.hotPID {
                        Button {
                            onCopyPID(hotPID)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "doc.on.doc")
                                    .font(IconSize.micro)
                                    .accessibilityHidden(true)
                                Text("Copy PID \(String(hotPID))")
                                    .font(TypeRamp.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(
                                Theme.hoverFill(scheme),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Theme.cardBorder(scheme), lineWidth: Theme.hairline(displayScale))
                            )
                        }
                        .buttonStyle(PressButtonStyle(pressedScale: 0.97))
                    }
                }
            }
        }
        .padding(14)
        .popoverOverflow(width: 296)
    }

    private func subsystemList(_ layout: AnyLayout, wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(report.subsystems.prefix(4)) { sub in
                layout {
                    Text("\(sub.role.rawValue) (\(sub.processCount))")
                        .font(TypeRamp.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                    if wide { Spacer(minLength: 0) }
                    Text(subsystemStatText(sub))
                        .font(TypeRamp.readoutSmall)
                        .foregroundStyle(Theme.mutedText(scheme))
                }
                .lineLimit(1)
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func subsystemStatText(_ sub: WorkloadSubsystem) -> String {
        var parts: [String] = []
        if sub.gpuPercent.isFinite && sub.gpuPercent >= 1.0 {
            parts.append("\(Int(min(9999, sub.gpuPercent).rounded()))% GPU")
        }
        if sub.cpu.isFinite && sub.cpu >= 0.5 {
            parts.append("\(Int(min(99_999, sub.cpu).rounded()))% CPU")
        }
        if sub.memoryMB >= 1024 {
            parts.append(String(format: "%.1f GB", Double(sub.memoryMB) / 1024.0))
        } else if sub.memoryMB > 0 {
            parts.append("\(sub.memoryMB) MB")
        }
        return parts.isEmpty ? "Idle" : parts.joined(separator: " · ")
    }
}

@MainActor
private final class StaleAgeBox: ObservableObject {
    @Published var age: Int?
}

/// Shows sample age only once a reading is stale.
/// It sleeps until the stale threshold, so a fresh panel runs no per-second timer.
/// It uses `@StateObject`, like the rest of the app, not the `@State` macro.
private struct StaleBadge: View {
    let sampleDate: Date
    @StateObject private var box = StaleAgeBox()
    @EnvironmentObject private var popovers: PopoverCoordinator
    @Environment(\.colorScheme) private var scheme

    private static let staleAfter: TimeInterval = 15

    var body: some View {
        // A zero-size anchor keeps the view non-empty, so `.task` runs while the chip is hidden.
        HStack(spacing: 0) {
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            if let age = box.age {
                StatusChip(
                    text: "\(age)s old",
                    systemImage: "clock",
                    hue: .amber,
                    isActive: popovers.isPresented(.freshness)
                )
                .help("Reading is \(age)s old. Click for details.")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Reading is \(age) seconds old")
                .explainer("Stale reading", id: .freshness, pressedScale: 0.97) {
                    Explain.freshness(age: age, sampleDate: sampleDate)
                }
            }
        }
        .task(id: sampleDate) {
            box.age = nil
            let wait = Self.staleAfter - Date().timeIntervalSince(sampleDate)
            if wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
            }
            // Ticks once per second only while the reading stays stale.
            while !Task.isCancelled {
                box.age = max(0, Int(Date().timeIntervalSince(sampleDate)))
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}
