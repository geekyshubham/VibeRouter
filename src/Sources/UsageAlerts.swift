import AppKit
import Combine
import UserNotifications

struct UsageAlert: Equatable {
    enum Kind: Equatable { case nearlyOut, limitReset, needsSignIn }
    let kind: Kind
    let accountID: String
    let title: String
    let body: String
}

/// Decides which alerts are due. Pure, so "at most once per account, limit and reset" is testable.
enum UsageAlertEngine {
    struct Rules: Equatable {
        var nearlyOut = true
        var thresholds = [80, 95]
        var limitReset = true
        var needsSignIn = true
    }

    /// What was already said about one limit since it last reset.
    struct LimitMemory: Codable, Equatable {
        var resetsAt: Date?
        var sent: [Int] = []
    }

    struct Memory: Codable, Equatable {
        var limits: [String: LimitMemory] = [:]
        var signIns: Set<String> = []
    }

    static func evaluate(rows: [AccountLimits], rules: Rules, memory: Memory, now: Date) -> (alerts: [UsageAlert], memory: Memory) {
        var memory = memory
        var alerts: [UsageAlert] = []
        // Accounts that were removed must not keep their record, or a new login would stay silent.
        let known = Set(rows.map(\.id))
        memory.signIns.formIntersection(known)
        memory.limits = memory.limits.filter { key, _ in known.contains { key.hasPrefix($0 + "|") } }

        for row in rows {
            let name = "\(row.account.type.displayName) (\(AccountName.text(for: row.account, email: row.usage?.accountEmail)))"
            if case .needsSignIn(let reason) = row.condition {
                if memory.signIns.insert(row.id).inserted, rules.needsSignIn {
                    alerts.append(UsageAlert(kind: .needsSignIn, accountID: row.id, title: "Sign in to \(row.account.type.displayName) again",
                                             body: "\(name): \(reason)"))
                }
                continue
            }
            guard row.condition == .ok || row.isStale, let usage = row.usage else { continue }
            memory.signIns.remove(row.id)

            let limits = usage.windows.map { ("", $0) } + usage.subAccounts.flatMap { sub in sub.windows.map { (sub.title, $0) } }
            for (index, limit) in limits.enumerated() {
                let (seat, window) = limit
                let title = [seat, window.title(position: index)].filter { !$0.isEmpty }.joined(separator: ", ")
                let key = "\(row.id)|\(title)|\(window.windowMinutes ?? 0)"
                var entry = memory.limits[key] ?? LimitMemory()

                let lowest = rules.thresholds.min() ?? 100
                // The reset time passed, or the limit emptied early because a saved reset was used.
                let timePassed = entry.resetsAt.map { $0 <= now } ?? false
                let emptiedEarly = !row.isStale && window.used(at: now) < Double(lowest) - 20
                if !entry.sent.isEmpty, timePassed || emptiedEarly {
                    // Already well used again means the reset went by unseen, for example while asleep.
                    if rules.limitReset, window.used(at: now) < Double(lowest) {
                        alerts.append(UsageAlert(kind: .limitReset, accountID: row.id, title: "\(row.account.type.displayName) limit has reset",
                                                 body: "\(name): \(title) is available again."))
                    }
                    entry = LimitMemory()
                }

                // Old numbers prove nothing new, and a limit past its reset time is empty.
                let used = window.used(at: now)
                if !row.isStale, used > 0 {
                    let crossed = rules.thresholds.filter { used >= Double($0) }
                    if let highest = crossed.max(), !entry.sent.contains(highest), highest > (entry.sent.max() ?? 0) {
                        if rules.nearlyOut {
                            var body = "\(name): \(title) is \(Int(used.rounded(.down)))% used, \(Int((100 - used).rounded(.up)))% left."
                            if let resetsAt = window.resetsAt { body += " " + DateText.reset(resetsAt, now: now) + "." }
                            alerts.append(UsageAlert(kind: .nearlyOut, accountID: row.id,
                                                     title: used >= 100 ? "\(row.account.type.displayName) limit reached" : "\(row.account.type.displayName) is nearly out", body: body))
                        }
                        entry.sent = crossed
                        // The first reset time seen is kept: some providers move it by seconds on every reply.
                        if entry.resetsAt == nil { entry.resetsAt = window.resetsAt }
                    }
                }
                memory.limits[key] = entry.sent.isEmpty ? nil : entry
            }
        }
        return (alerts, memory)
    }
}

extension AccountLimits {
    var isStale: Bool {
        if case .stale = condition { return true }
        return false
    }
}

/// macOS notifications: permission, delivery and the buttons on them.
@MainActor
final class Notifier: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    enum Permission: Equatable { case unknown, notAsked, allowed, denied }
    @Published private(set) var permission: Permission = .unknown

    var onSignIn: ((String) -> Void)?
    var onSwitch: (() -> Void)?
    var onDismissSwitch: (() -> Void)?
    var onOpen: (() -> Void)?

    private enum ID {
        static let signIn = "SIGN_IN", switchAccount = "SWITCH", notNow = "NOT_NOW"
        static let account = "account"
    }

    // UNUserNotificationCenter crashes without a bundle, as in tests and offline renders.
    private let center: UNUserNotificationCenter? = Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
        ? .current() : nil

    func start() {
        guard let center else { return }
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(identifier: ID.signIn, actions: [
                UNNotificationAction(identifier: ID.signIn, title: "Sign in again", options: [.foreground]),
            ], intentIdentifiers: []),
            UNNotificationCategory(identifier: ID.switchAccount, actions: [
                UNNotificationAction(identifier: ID.switchAccount, title: "Switch", options: [.foreground]),
                UNNotificationAction(identifier: ID.notNow, title: "Not now", options: []),
            ], intentIdentifiers: []),
        ])
        refreshPermission()
    }

    func refreshPermission(then: (() -> Void)? = nil) {
        center?.getNotificationSettings { settings in
            let value: Permission = switch settings.authorizationStatus {
            case .notDetermined: .notAsked
            case .denied: .denied
            default: .allowed
            }
            Task { @MainActor in
                self.permission = value
                then?()
            }
        }
    }

    /// Asks macOS. Call only when the user has just turned alerts on.
    func requestPermission() {
        center?.requestAuthorization(options: [.alert, .sound]) { _, error in
            if let error { NSLog("[Notifications] Permission request failed: %@", error.localizedDescription) }
            Task { @MainActor in self.refreshPermission() }
        }
    }

    func openSystemSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)")!)
    }

    func send(_ alert: UsageAlert) {
        send(title: alert.title, body: alert.body,
             category: alert.kind == .needsSignIn ? ID.signIn : nil, accountID: alert.accountID)
    }

    func sendSwitchSuggestion(title: String, body: String, accountID: String) {
        send(title: title, body: body, category: ID.switchAccount, accountID: accountID)
    }

    func send(title: String, body: String, category: String? = nil, accountID: String? = nil) {
        guard let center, AppSettings.shared.alertsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = Privacy.text(body)
        content.sound = .default
        if let category { content.categoryIdentifier = category }
        if let accountID { content.userInfo = [ID.account: accountID] }
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { error in
            if let error { NSLog("[Notifications] Could not deliver an alert: %@", error.localizedDescription) }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        let accountID = response.notification.request.content.userInfo[ID.account] as? String
        await MainActor.run {
            switch action {
            case ID.signIn: if let accountID { onSignIn?(accountID) }
            case ID.switchAccount: onSwitch?()
            case ID.notNow: onDismissSwitch?()
            default: onOpen?()
            }
        }
    }
}

/// Runs the engine whenever usage or account health changes, and remembers what was said across launches.
@MainActor
final class UsageAlertCenter {
    private let rows: () -> [AccountLimits]
    private let settings: AppSettings
    private let send: (UsageAlert) -> Void
    private let store: UserDefaults
    private var subscriptions: Set<AnyCancellable> = []
    private static let memoryKey = "ultra.alertMemory"

    init(settings: AppSettings = .shared, store: UserDefaults = .standard,
         rows: @escaping () -> [AccountLimits], send: @escaping (UsageAlert) -> Void) {
        self.settings = settings
        self.store = store
        self.rows = rows
        self.send = send
    }

    func start(usage: AnyPublisher<Void, Never>) {
        usage
            .merge(with: NotificationCenter.default.publisher(for: AccountHealth.changed).map { _ in () })
            .debounce(for: .seconds(2), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.check() }
            .store(in: &subscriptions)
    }

    func check(now: Date = Date()) {
        guard settings.alertsEnabled else { return }
        let rows = rows()
        // Accounts load in the background, and an empty list would erase what was already said.
        guard !rows.isEmpty else { return }
        let before = store.data(forKey: Self.memoryKey).flatMap { try? JSONDecoder().decode(UsageAlertEngine.Memory.self, from: $0) } ?? .init()
        let rules = UsageAlertEngine.Rules(
            nearlyOut: settings.alertNearlyOut,
            thresholds: Array(Set([settings.alertFirstPercent, settings.alertSecondPercent])).sorted(),
            limitReset: settings.alertLimitReset,
            needsSignIn: settings.alertNeedsSignIn
        )
        let result = UsageAlertEngine.evaluate(rows: rows, rules: rules, memory: before, now: now)
        if result.memory != before, let data = try? JSONEncoder().encode(result.memory) {
            store.set(data, forKey: Self.memoryKey)
        }
        result.alerts.forEach(send)
    }
}
