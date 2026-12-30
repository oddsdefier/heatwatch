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
        didSet {
            guard temperatureUnit != oldValue else { return }
            defaults.set(temperatureUnit.rawValue, forKey: Keys.unit)
        }
    }
    @Published var menuBarStyle: MenuBarStyle {
        didSet {
            guard menuBarStyle != oldValue else { return }
            defaults.set(menuBarStyle.rawValue, forKey: Keys.menuBarStyle)
        }
    }
    @Published var samplingProfile: SamplingProfile {
        didSet {
            guard samplingProfile != oldValue else { return }
            defaults.set(samplingProfile.rawValue, forKey: Keys.samplingProfile)
        }
    }
    @Published var normalizeCPUByChip: Bool {
        didSet {
            guard normalizeCPUByChip != oldValue else { return }
            defaults.set(normalizeCPUByChip, forKey: Keys.normalizeCPU)
        }
    }
    @Published var alertsEnabled: Bool {
        didSet {
            guard alertsEnabled != oldValue else { return }
            defaults.set(alertsEnabled, forKey: Keys.alertsEnabled)
            if alertsEnabled { onAlertsEnabled?() }
        }
    }
    @Published var autoThrottleHotAgents: Bool {
        didSet {
            guard autoThrottleHotAgents != oldValue else { return }
            defaults.set(autoThrottleHotAgents, forKey: Keys.autoThrottleHotAgents)
        }
    }
    @Published var autoPauseDetachedAgentWorkers: Bool {
        didSet {
            guard autoPauseDetachedAgentWorkers != oldValue else { return }
            defaults.set(autoPauseDetachedAgentWorkers, forKey: Keys.autoPauseDetachedAgentWorkers)
        }
    }
    @Published var guardExemptNames: Set<String> {
        didSet {
            let cleaned = Self.sanitizeExemptNames(guardExemptNames)
            if cleaned != guardExemptNames {
                guardExemptNames = cleaned
                return
            }
            guard guardExemptNames != oldValue else { return }
            defaults.set(guardExemptNames.sorted(), forKey: Keys.guardExemptNames)
        }
    }
    @Published var historyMinutes: Int {
        didSet {
            let clamped = historyMinutes == 60 ? 60 : 10
            if clamped != historyMinutes {
                historyMinutes = clamped
                return
            }
            guard historyMinutes != oldValue else { return }
            defaults.set(historyMinutes, forKey: Keys.historyMinutes)
        }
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
        self.guardExemptNames = Self.sanitizeExemptNames(defaults.stringArray(forKey: Keys.guardExemptNames) ?? [])
        let savedMinutes = defaults.integer(forKey: Keys.historyMinutes)
        self.historyMinutes = savedMinutes == 60 ? 60 : 10
        if hasAppBundle {
            let status = SMAppService.mainApp.status
            self.launchAtLogin = status == .enabled
            self.launchAtLoginIssue = status == .requiresApproval ? Self.approvalIssue : nil
        } else {
            self.launchAtLogin = false
            self.launchAtLoginIssue = nil
        }
    }

    var canConfigureLaunchAtLogin: Bool { hasAppBundle }

    func syncLaunchAtLogin() {
        guard hasAppBundle else { return }
        let status = SMAppService.mainApp.status
        let actual = status == .enabled
        let nextIssue = status == .requiresApproval ? Self.approvalIssue : nil
        if launchAtLoginIssue != nextIssue {
            launchAtLoginIssue = nextIssue
        }
        if launchAtLogin != actual {
            syncingLoginItem = true
            launchAtLogin = actual
            syncingLoginItem = false
        }
    }

    private static let approvalIssue = "Allow HeatWatch in System Settings > General > Login Items."

    private static func sanitizeExemptNames(_ names: some Sequence<String>) -> Set<String> {
        var result: Set<String> = []
        for raw in names {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { result.insert(trimmed) }
        }
        return result
    }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        let currentStatus = SMAppService.mainApp.status
        var failed = false
        do {
            if enabled {
                if currentStatus != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if currentStatus != .notRegistered {
                    try SMAppService.mainApp.unregister()
                }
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
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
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
           let pid = Int32(exactly: pidInt),
           pid > 1,
           let birthString = userInfo["birth"] as? String,
           let birth = UInt64(birthString),
           birth != 0 {
            let name = (userInfo["name"] as? String) ?? "Process \(pid)"
            let req = NotificationActionRequest(kind: kind, pid: pid, birth: birth, name: name)
            Task { @MainActor [weak self] in
                self?.onAction?(req)
            }
        }
        completionHandler()
    }
}
