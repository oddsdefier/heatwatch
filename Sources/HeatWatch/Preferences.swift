import Foundation
import ServiceManagement
import UserNotifications
import HeatWatchCore

/// Thin AppKit/UserDefaults/SMAppService persistence adapter for user preferences.
@MainActor
final class Preferences: ObservableObject {
    static let shared = Preferences()

    private let defaults: UserDefaults
    private let hasAppBundle: Bool
    var onAlertsEnabled: (() -> Void)?

    @Published var temperatureUnit: TemperatureUnit {
        didSet { defaults.set(temperatureUnit.rawValue, forKey: Keys.unit) }
    }
    @Published var menuBarStyle: MenuBarStyle {
        didSet { defaults.set(menuBarStyle.rawValue, forKey: Keys.menuBarStyle) }
    }
    @Published var samplingProfile: SamplingProfile {
        didSet { defaults.set(samplingProfile.rawValue, forKey: Keys.samplingProfile) }
    }
    @Published var normalizeCPUByChip: Bool {
        didSet { defaults.set(normalizeCPUByChip, forKey: Keys.normalizeCPU) }
    }
    @Published var alertsEnabled: Bool {
        didSet {
            defaults.set(alertsEnabled, forKey: Keys.alertsEnabled)
            if alertsEnabled { onAlertsEnabled?() }
        }
    }
    @Published var historyMinutes: Int {
        didSet { defaults.set(historyMinutes, forKey: Keys.historyMinutes) }
    }
    @Published var launchAtLogin: Bool {
        didSet {
            guard hasAppBundle, !syncingLoginItem else { return }
            applyLaunchAtLogin(launchAtLogin)
        }
    }

    private var syncingLoginItem = false

    private enum Keys {
        static let unit = "heatwatch.temperatureUnit"
        static let menuBarStyle = "heatwatch.menuBarStyle"
        static let samplingProfile = "heatwatch.samplingProfile"
        static let normalizeCPU = "heatwatch.normalizeCPUByChip"
        static let alertsEnabled = "heatwatch.alertsEnabled"
        static let historyMinutes = "heatwatch.historyMinutes"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let bundle = Bundle.main
        self.hasAppBundle = bundle.bundleURL.pathExtension == "app" && bundle.bundleIdentifier != nil
        self.temperatureUnit = defaults.string(forKey: Keys.unit).flatMap(TemperatureUnit.init(rawValue:)) ?? .celsius
        self.menuBarStyle = defaults.string(forKey: Keys.menuBarStyle).flatMap(MenuBarStyle.init(rawValue:)) ?? .compact
        self.samplingProfile = defaults.string(forKey: Keys.samplingProfile).flatMap(SamplingProfile.init(rawValue:)) ?? .smart
        self.normalizeCPUByChip = defaults.bool(forKey: Keys.normalizeCPU)
        self.alertsEnabled = defaults.bool(forKey: Keys.alertsEnabled)
        let savedMinutes = defaults.integer(forKey: Keys.historyMinutes)
        self.historyMinutes = savedMinutes == 60 ? 60 : 10
        if hasAppBundle {
            self.launchAtLogin = SMAppService.mainApp.status == .enabled
        } else {
            self.launchAtLogin = false
        }
    }

    var canConfigureLaunchAtLogin: Bool { hasAppBundle }

    func syncLaunchAtLogin() {
        guard hasAppBundle else { return }
        let actual = SMAppService.mainApp.status == .enabled
        if launchAtLogin != actual {
            syncingLoginItem = true
            launchAtLogin = actual
            syncingLoginItem = false
        }
    }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            syncingLoginItem = true
            launchAtLogin = SMAppService.mainApp.status == .enabled
            syncingLoginItem = false
        }
    }
}

/// Thin UNUserNotificationCenter delivery adapter for ThermalAlert values emitted by MonitorCore.
@MainActor
final class NotificationAdapter {
    private let hasAppBundle: Bool

    init() {
        let bundle = Bundle.main
        self.hasAppBundle = bundle.bundleURL.pathExtension == "app" && bundle.bundleIdentifier != nil
    }

    func requestPermissionIfNeeded() {
        guard hasAppBundle else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func deliver(_ alerts: [ThermalAlert]) {
        guard hasAppBundle, !alerts.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        for alert in alerts {
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.body = alert.body
            content.sound = .default
            let request = UNNotificationRequest(identifier: "heatwatch.\(alert.category)", content: content, trigger: nil)
            center.add(request)
        }
    }
}
