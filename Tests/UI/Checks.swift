import AppKit
import SwiftUI
import HeatWatchCore

@main
struct DashboardChecks {
    @MainActor
    static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        for scheme in [ColorScheme.light, .dark] {
            checkPopupHeight(scheme)
        }
        print("Passed popup sizing checks across Apps/Trees/Procs and °C/°F in light and dark appearance.")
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
                                 "Popup height changes between views or reading states (\(unit), \(mode)): \(baseline) -> \(size)")
                    precondition(abs(size.width - baseline.width) < 0.5,
                                 "Popup width changes between views")
                }
            }
        }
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
            fanRPM: 0, fanCount: 1, gpuUsage: 10, charging: false,
            systemPowerWatts: 12.4, memoryPressure: .normal, cpuCores: 10,
            performanceCores: 4, efficiencyCores: 6, cpuTrendPerMinute: 1.5,
            thermalState: .normal,
            contributors: items,
            treeContributors: items,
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
}
