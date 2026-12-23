import AppKit
import SwiftUI
import HeatWatchCore

@main
struct DashboardChecks {
    @MainActor
    static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        for scheme in [ColorScheme.light, .dark] {
            checkChargingBattery(scheme)
            checkPopoverOverflow(scheme)
            checkPopupHeight(scheme)
            checkMeterBar(scheme)
        }
        print("Passed battery, popover, meter, and dashboard sizing checks in light and dark appearance.")
    }

    @MainActor
    private static func checkChargingBattery(_ scheme: ColorScheme) {
        for unit in TemperatureUnit.allCases {
            let cell = SensorCell(
                label: "Battery", uppercase: false, charging: true,
                value: unit.format(37.3, decimals: 1), isNumeric: true, detail: nil,
                scale: .battery, reading: 37.3
            )
            let size = NSHostingView(rootView: cell.fixedSize().environment(\.colorScheme, scheme)).fittingSize
            precondition(size.width <= 128, "Charging battery must fit one sensor column at its full size: \(size)")
        }
    }

    /// Reads the pixels, because Core Animation draws the meter outside SwiftUI.
    @MainActor
    private static func checkMeterBar(_ scheme: ColorScheme) {
        func meter(_ fraction: Double?) -> some View {
            MeterBar(fraction: fraction, tint: Color(.sRGB, red: 1, green: 0, blue: 0), track: Color(.sRGB, red: 0, green: 0, blue: 1), thickness: 10)
                .frame(width: 100, height: 10)
                .environment(\.colorScheme, scheme)
        }
        let host = NSHostingView(rootView: AnyView(meter(0.5)))
        host.frame = NSRect(x: 0, y: 0, width: 100, height: 10)
        let panel = NSPanel(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.contentView = host

        func filled(at x: Double) -> Bool {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
            guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                preconditionFailure("The meter must render to a bitmap.")
            }
            host.cacheDisplay(in: host.bounds, to: image)
            guard let color = image.colorAt(x: Int(x * Double(image.pixelsWide)), y: image.pixelsHigh / 2) else {
                preconditionFailure("The meter bitmap must hold the sampled pixel.")
            }
            return color.redComponent > color.blueComponent
        }

        precondition(filled(at: 0.25) && !filled(at: 0.75), "A half-full meter must fill only its first half.")
        host.rootView = AnyView(meter(0.9))
        precondition(filled(at: 0.75), "The meter must follow a new value.")
        host.rootView = AnyView(meter(nil))
        precondition(!filled(at: 0.25), "An unavailable value must show an empty track, not an old value.")
        precondition(host.hitTest(NSPoint(x: 50, y: 5)) as? MeterView == nil, "The meter must leave clicks to its row.")
    }

    @MainActor
    private static func checkPopoverOverflow(_ scheme: ColorScheme) {
        let panel = NSPanel(contentRect: NSRect(x: 40, y: 40, width: 308, height: 200),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        func popover(height: CGFloat) -> some View {
            Color.clear.frame(height: height)
                .popoverOverflow(width: 308)
                .environment(\.colorScheme, scheme)
        }
        let view = NSHostingView(rootView: popover(height: 200))
        panel.contentView = view
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        for height: CGFloat in [200, 640, 200] {
            view.rootView = popover(height: height)
            let size = fit(panel, view)
            precondition(size.width == 308, "Scrolling must preserve the popover width: \(size)")
            precondition(size.height == min(height, 520), "Popover height must follow its content up to the cap")
            if height > size.height {
                precondition(showsVerticalScroller(view), "Overflow must support dragging the macOS scroll thumb")
            }
        }
    }

    /// SwiftUI updates its scroller some run-loop turns after layout, so wait for it.
    @MainActor
    private static func showsVerticalScroller(_ view: NSView) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while !hasVerticalScroller(view), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            view.layoutSubtreeIfNeeded()
        }
        return hasVerticalScroller(view)
    }

    @MainActor
    private static func hasVerticalScroller(_ view: NSView) -> Bool {
        if let scroll = view as? NSScrollView {
            guard scroll.hasVerticalScroller, let bar = scroll.verticalScroller else { return false }
            return bar.isEnabled && bar.knobProportion > 0 && bar.knobProportion < 1
        }
        return view.subviews.contains(where: hasVerticalScroller)
    }

    @MainActor
    private static func checkPopupHeight(_ scheme: ColorScheme) {
        let suiteName = "heatwatch.ui-checks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = Preferences(defaults: defaults)
        let monitor = Monitor(preferences: preferences)
        let state = DashboardState()
        monitor.observation = observation(apps: 1, processes: 5)
        let hosting = NSHostingController(
            rootView: Dashboard(monitor: monitor, viewState: state, preferences: preferences)
                .environment(\.colorScheme, scheme)
        )
        hosting.sizingOptions = .preferredContentSize
        let panel = NSPanel(contentRect: NSRect(x: 40, y: 40, width: 416, height: 640),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.contentViewController = hosting
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        let baseline = fit(panel, hosting.view)
        precondition(baseline.width == 416, "The popup must use the wider layout")
        precondition(!containsPopUpButton(hosting.view),
                     "Custom-styled Menu controls must use SwiftUI button rendering, not NSPopUpButton")
        monitor.observation = observation(apps: 8, processes: 8)
        let scrolling = fit(panel, hosting.view)
        precondition(scrolling == baseline, "Extra contributors must not resize the panel")
        precondition(showsVerticalScroller(hosting.view), "Extra contributors need a draggable scroll thumb")
        let populatedHistory = sampleHistory()
        for history in [[], populatedHistory] {
            monitor.history = history
            for window in [10, 60] {
                preferences.historyMinutes = window
                for unit in TemperatureUnit.allCases {
                    preferences.temperatureUnit = unit
                    for reading in [
                        observation(apps: 1, processes: 5),
                        observation(apps: 5, processes: 1),
                        observation(apps: 0, processes: 0),
                        observation(apps: 0, processes: 0, warming: true)
                    ] {
                        monitor.observation = reading
                        for mode in ContributorViewMode.allCases {
                            state.viewMode = mode
                            let size = fit(panel, hosting.view)
                            precondition(abs(size.height - baseline.height) < 0.5,
                                         "Popup height changes between views or reading states (\(unit), \(mode), \(window)m): \(baseline) -> \(size)")
                            precondition(abs(size.width - baseline.width) < 0.5,
                                         "Popup width changes between views")
                        }
                    }
                }
            }
        }
    }

    @MainActor
    private static func containsPopUpButton(_ view: NSView) -> Bool {
        if view is NSPopUpButton { return true }
        return view.subviews.contains(where: containsPopUpButton)
    }

    @MainActor
    private static func fit(_ panel: NSPanel, _ view: NSView) -> NSSize {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        view.layoutSubtreeIfNeeded()
        panel.setContentSize(view.fittingSize)
        return panel.frame.size
    }

    private static func observation(apps: Int, processes: Int, warming: Bool = false) -> SampleObservation {
        let items = (0..<apps).map {
            Contributor(id: "Editor \($0)", name: "Editor \($0)", cpu: 10, averageCPU: 10,
                        processCount: $0 < processes ? 1 : 0, memoryMB: 250)
        }
        let snap = Snapshot(
            date: Date(), chip: "Apple M4", sensors: [], cpuTemperature: 55,
            cpuPeak: 60, gpuTemperature: 45, batteryTemperature: 30,
            fanRPM: 0, fanCount: 1, gpuUsage: 10, charging: true,
            systemPowerWatts: 12.4, memoryPressure: .normal, cpuCores: 10,
            performanceCores: 4, efficiencyCores: 6, cpuFrequencyGHz: warming ? nil : 2.1, cpuTrendPerMinute: 1.5,
            thermalState: .normal,
            contributors: items,
            treeContributors: items,
            agents: apps > 0 ? [
                AgentContributor(
                    id: "claude-code", name: "Claude Code", kind: .codingAgent,
                    cpu: 45, averageCPU: 42, processCount: max(1, processes),
                    workerNames: ["swift-frontend"], memoryMB: 420
                )
            ] : [],
            processes: (0..<processes).map {
                ProcessReading(pid: Int32($0 + 100), name: "Helper \($0)", app: "Editor 0", cpu: 10, memoryMB: 80)
            },
            orphanedProcesses: [],
            observedProcesses: processes, sampleSeconds: warming ? 0 : 5,
            evidenceSeconds: warming ? 0 : 30, explanation: "Likely CPU contributors, not proven causes.",
            notice: nil
        )
        return SampleObservation(snapshot: snap, controls: .empty)
    }

    private static func sampleHistory() -> [HistoryPoint] {
        let now = Date()
        var points: [HistoryPoint] = []
        for index in 0..<12 {
            let offset = Double(index - 11) * 30.0
            let cpu = 48.0 + Double(index % 4) * 8.0
            let gpu = 40.0 + Double(index % 3) * 5.0
            let contributor = HistoryContributor(name: "Editor 0", cpu: 85.0)
            points.append(HistoryPoint(
                date: now.addingTimeInterval(offset),
                cpu: cpu,
                gpu: gpu,
                powerWatts: 14.5,
                likelyContributors: [contributor]
            ))
        }
        return points
    }
}
