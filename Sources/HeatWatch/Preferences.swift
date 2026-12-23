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
    @Published var autoThrottleHotAgents: Bool {
        didSet { defaults.set(autoThrottleHotAgents, forKey: Keys.autoThrottleHotAgents) }
    }
    @Published var autoPauseDetachedAgentWorkers: Bool {
        didSet { defaults.set(autoPauseDetachedAgentWorkers, forKey: Keys.autoPauseDetachedAgentWorkers) }
    }
    @Published var guardExemptNames: Set<String> {
        didSet { defaults.set(guardExemptNames.sorted(), forKey: Keys.guardExemptNames) }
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
    /// Tells the user why Launch at login is off after macOS blocks it.
    @Published private(set) var launchAtLoginIssue: String?

    var agentGuardSettings: AgentGuardSettings {
        AgentGuardSettings(
            autoThrottleHotAgents: autoThrottleHotAgents,
            autoPauseDetachedAgentWorkers: autoPauseDetachedAgentWorkers,
            exemptNames: guardExemptNames
        )
    }

    private var syncingLoginItem = false

    private enum Keys {
        static let unit = "heatwatch.temperatureUnit"
        static let menuBarStyle = "heatwatch.menuBarStyle"
        static let samplingProfile = "heatwatch.samplingProfile"
        static let normalizeCPU = "heatwatch.normalizeCPUByChip"
        static let alertsEnabled = "heatwatch.alertsEnabled"
        static let autoThrottleHotAgents = "heatwatch.autoThrottleHotAgents"
        static let autoPauseDetachedAgentWorkers = "heatwatch.autoPauseDetachedAgentWorkers"
        static let historyMinutes = "heatwatch.historyMinutes"
        static let guardExemptNames = "heatwatch.guardExemptNames"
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
        self.autoThrottleHotAgents = defaults.bool(forKey: Keys.autoThrottleHotAgents)
        self.autoPauseDetachedAgentWorkers = defaults.bool(forKey: Keys.autoPauseDetachedAgentWorkers)
        self.guardExemptNames = Set(defaults.stringArray(forKey: Keys.guardExemptNames) ?? [])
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
        let status = SMAppService.mainApp.status
        let actual = status == .enabled
        launchAtLoginIssue = status == .requiresApproval ? Self.approvalIssue : nil
        if launchAtLogin != actual {
            syncingLoginItem = true
            launchAtLogin = actual
            syncingLoginItem = false
        }
    }

    private static let approvalIssue = "Allow HeatWatch in System Settings > General > Login Items."

    private func applyLaunchAtLogin(_ enabled: Bool) {
        var failed = false
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            failed = true
        }
        syncLaunchAtLogin()
        if failed, launchAtLogin != enabled, launchAtLoginIssue == nil {
            launchAtLoginIssue = enabled
                ? "macOS refused. Move HeatWatch to Applications and open it there."
                : "macOS refused. Turn it off in System Settings > General > Login Items."
        }
    }
}

enum NotificationActionKind: Sendable {
    case throttle
    case pause
    case stop
}

struct NotificationActionRequest: Sendable {
    let kind: NotificationActionKind
    let pid: Int32
    let birth: UInt64
    let name: String
}

/// Thin UNUserNotificationCenter delivery adapter for ThermalAlert values emitted by MonitorCore.
/// Supports interactive macOS alert actions (Throttle E-cores, Pause, Stop) with birth-verified targets.
@MainActor
final class NotificationAdapter: NSObject, UNUserNotificationCenterDelegate {
    private let hasAppBundle: Bool
    private var configuredCategories = false
    var onAction: ((NotificationActionRequest) -> Void)?

    private enum CategoryID {
        static let hot = "heatwatch.actionable.hot"
        static let orphan = "heatwatch.actionable.orphan"
    }

    private enum ActionID {
        static let throttle = "heatwatch.action.throttle"
        static let pause = "heatwatch.action.pause"
        static let stop = "heatwatch.action.stop"
    }

    override init() {
        let bundle = Bundle.main
        self.hasAppBundle = bundle.bundleURL.pathExtension == "app" && bundle.bundleIdentifier != nil
        super.init()
    }

    func configureIfNeeded() {
        guard hasAppBundle, !configuredCategories else { return }
        configuredCategories = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let throttleAction = UNNotificationAction(
            identifier: ActionID.throttle,
            title: "Shift to E-cores",
            options: []
        )
        let pauseAction = UNNotificationAction(
            identifier: ActionID.pause,
            title: "Pause tree",
            options: []
        )
        let stopAction = UNNotificationAction(
            identifier: ActionID.stop,
            title: "Stop tree",
            options: [.destructive]
        )
        let hotCategory = UNNotificationCategory(
            identifier: CategoryID.hot,
            actions: [throttleAction, pauseAction],
            intentIdentifiers: [],
            options: []
        )
        let orphanCategory = UNNotificationCategory(
            identifier: CategoryID.orphan,
            actions: [pauseAction, stopAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([hotCategory, orphanCategory])
    }

    func requestPermissionIfNeeded() {
        guard hasAppBundle else { return }
        configureIfNeeded()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func deliver(_ alerts: [ThermalAlert]) {
        guard hasAppBundle, !alerts.isEmpty else { return }
        configureIfNeeded()
        let center = UNUserNotificationCenter.current()
        for alert in alerts {
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.body = alert.body
            content.sound = .default
            if let pid = alert.targetPID, alert.targetBirth != 0 {
                content.categoryIdentifier = alert.actionKind == .orphan ? CategoryID.orphan : CategoryID.hot
                content.userInfo = [
                    "pid": Int(pid),
                    "birth": String(alert.targetBirth),
                    "name": alert.targetName ?? "Process \(pid)"
                ]
            }
            let request = UNNotificationRequest(identifier: "heatwatch.\(alert.category)", content: content, trigger: nil)
            center.add(request)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let actionID = response.actionIdentifier
        let userInfo = response.notification.request.content.userInfo
        let kind: NotificationActionKind? = {
            switch actionID {
            case ActionID.throttle: return .throttle
            case ActionID.pause: return .pause
            case ActionID.stop: return .stop
            default: return nil
            }
        }()
        if let kind,
           let pidInt = userInfo["pid"] as? Int,
           let birthString = userInfo["birth"] as? String,
           let birth = UInt64(birthString) {
            let name = (userInfo["name"] as? String) ?? "Process \(pidInt)"
            let req = NotificationActionRequest(kind: kind, pid: Int32(pidInt), birth: birth, name: name)
            Task { @MainActor [weak self] in
                self?.onAction?(req)
            }
        }
        completionHandler()
    }
}
