import ServiceManagement
import SwiftUI

/// Whether macOS opens VibeRouter at login, and what is in the way when it does not.
@MainActor
final class LaunchAtLogin: ObservableObject {
    @Published private(set) var isOn = false
    /// macOS has the app switched off in Login Items, which only the user can change.
    @Published private(set) var needsApproval = false
    @Published private(set) var problem: String?

    func refresh() {
        let status = SMAppService.mainApp.status
        isOn = status == .enabled || status == .requiresApproval
        needsApproval = status == .requiresApproval
    }

    func set(_ on: Bool) {
        problem = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("[LaunchAtLogin] Could not change: %@", error.localizedDescription)
            problem = on ? "macOS did not allow this. Move VibeRouter to the Applications folder, then try again."
                : "macOS did not allow this. Remove VibeRouter in System Settings, Login Items."
        }
        refresh()
        // Being held for approval is not a failure; the row below says what to do.
        if needsApproval { problem = nil }
    }
}

struct LaunchAtLoginRow: View {
    @StateObject private var login = LaunchAtLogin()

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            Toggle(isOn: Binding(get: { login.isOn }, set: { login.set($0) })) { SettingLabel("Open at login") }
            if login.needsApproval {
                HStack(alignment: .firstTextBaseline) {
                    Label("Turned off in System Settings.", systemImage: "exclamationmark.triangle.fill")
                        .font(DS.Font.label)
                        .foregroundStyle(MenuBarDesign.warning)
                    Spacer(minLength: DS.Space.md)
                    Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                }
            } else if let problem = login.problem {
                InlineNoticeView(notice: InlineNotice(text: problem, isError: true))
            }
        }
        .onAppear { login.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in login.refresh() }
    }
}

struct SettingsGeneralPane: View {
    @ObservedObject var authManager: AuthManager
    @ObservedObject private var settings = AppSettings.shared

    private var accounts: [AuthAccount] { ServiceType.allCases.flatMap { authManager.accounts(for: $0) } }
    private var connected: [ServiceType] { ServiceType.allCases.filter { !authManager.accounts(for: $0).isEmpty } }

    var body: some View {
        SettingsForm {
            SettingsGroup {
                LaunchAtLoginRow()
                SettingPicker("Appearance", selection: $settings.appearanceMode) {
                    Text("Match macOS").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                SettingPicker("Text size", selection: $settings.textScale) {
                    Text("Standard").tag(1.0)
                    Text("Large").tag(1.15)
                    Text("Larger").tag(1.3)
                }
                Toggle(isOn: $settings.hideEmails) {
                    SettingLabel("Hide email addresses", "Shows sa•••@e••• instead, for screen sharing.")
                }
            }

            SettingsGroup {
                SettingPicker("Show in menu bar", selection: $settings.menuBarStyle) {
                    ForEach(MenuBarStyle.allCases) { Text($0.title).tag($0) }
                }
                if settings.menuBarStyle != .icon {
                    SettingPicker("Account", selection: $settings.menuBarAccountID) {
                        Text("The one closest to its limit").tag("")
                        ForEach(accounts) { account in
                            Text("\(account.type.displayName), \(AccountName.text(for: account))").tag(account.id)
                        }
                    }
                }
            } header: { SettingHeader("Menu bar") }

            if !connected.isEmpty { providers }

            SettingsGroup {
                Toggle("Show the Status tab", isOn: $settings.showStatusTab)
                Toggle("Show the Analytics tab", isOn: $settings.showAnalyticsTab)
                Toggle(isOn: $settings.showCostEstimates) {
                    SettingLabel("Show prices", "What the same use would cost through the API.")
                }
                if settings.showCostEstimates {
                    Toggle("Keep model prices up to date", isOn: $settings.autoUpdatePricing)
                }
                SettingPicker("Count usage from the last", "More days take longer to read.", selection: $settings.analyticsHistoryDays) {
                    ForEach([7, 14, 30, 60, 90, 180, 365], id: \.self) { Text("\($0) days").tag($0) }
                }
            } header: { SettingHeader("Panel") }

            SettingsGroup {
                minutes("Update limits every", $settings.usageRefreshMinutes, 1...30)
                minutes("Update service status every", $settings.statusRefreshMinutes, 2...60)
            } header: { SettingHeader("Updating") }

            switching
            wake
        }
    }

    private func minutes(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        SettingStepper(title: title, text: "\(Int(value.wrappedValue)) min", value: value, range: range, step: 1)
    }

    // MARK: - Order

    private var providers: some View {
        SettingsGroup {
            Toggle(isOn: Binding(
                get: { settings.providerOrder.isEmpty },
                set: { settings.providerOrder = $0 ? [] : connected.map(\.rawValue) }
            )) { SettingLabel("Put the one closest to its limit first") }
            ForEach(ordered, id: \.self) { type in
                HStack(spacing: DS.Space.md) {
                    ProviderIcon(type: type, isOn: !settings.hiddenProviders.contains(type.rawValue))
                    Text(type.displayName).foregroundStyle(Palette.text)
                    Spacer(minLength: DS.Space.md)
                    if !settings.providerOrder.isEmpty {
                        move(type, by: -1, icon: "chevron.up", name: "up")
                        move(type, by: 1, icon: "chevron.down", name: "down")
                    }
                    Toggle("Show \(type.displayName)", isOn: Binding(
                        get: { !settings.hiddenProviders.contains(type.rawValue) },
                        set: { if $0 { settings.hiddenProviders.remove(type.rawValue) } else { settings.hiddenProviders.insert(type.rawValue) } }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .tint(Palette.accentFill)
                }
            }
        } header: {
            SettingHeader("Providers to show")
        } footer: {
            Text("Hidden providers keep working. They are left out of the panel, the menu bar and alerts.")
                .font(DS.Font.label)
                .foregroundStyle(Palette.textSecondary)
        }
    }

    private var ordered: [ServiceType] {
        connected.enumerated().sorted { a, b in
            let ai = settings.providerOrder.firstIndex(of: a.element.rawValue) ?? .max
            let bi = settings.providerOrder.firstIndex(of: b.element.rawValue) ?? .max
            return ai != bi ? ai < bi : a.offset < b.offset
        }.map(\.element)
    }

    private func move(_ type: ServiceType, by step: Int, icon: String, name: String) -> some View {
        let order = ordered
        let from = order.firstIndex(of: type) ?? 0
        return Button {
            var next = order
            next.swapAt(from, from + step)
            settings.providerOrder = next.map(\.rawValue)
        } label: { Image(systemName: icon) }
            .buttonStyle(IconActionButtonStyle())
            .disabled(!order.indices.contains(from + step))
            .accessibilityLabel("Move \(type.displayName) \(name)")
    }

    // MARK: - Switching and the 5-hour limit

    private var switching: some View {
        SettingsGroup {
            Toggle(isOn: $settings.confirmBeforeSwitch) {
                SettingLabel("Ask before switching", "VibeRouter always asks when switching would close something you have open.")
            }
            Toggle(isOn: $settings.restartAppOnSwitch) {
                SettingLabel("Restart the app after switching", "Most apps only notice the new account when they start again.")
            }
            Toggle("Suggest another Antigravity account when one runs out", isOn: $settings.antigravityAutoSwitchEnabled)
            if settings.antigravityAutoSwitchEnabled {
                SettingStepper(title: "Suggest it at", text: "\(Int(settings.antigravityExhaustionThreshold))% used",
                               value: $settings.antigravityExhaustionThreshold, range: 50...100, step: 5)
            }
        } header: { SettingHeader("Switching accounts") }
    }

    private var wake: some View {
        SettingsGroup {
            Toggle(isOn: $settings.autoWakeEnabled) {
                SettingLabel("Start the 5-hour limit again as soon as it resets",
                             "Sends one very short request, so the next 5 hours start counting before you need them.")
            }
            if settings.autoWakeEnabled {
                ForEach(AppSettings.wakeableProviderIDs, id: \.self) { id in
                    Toggle(UsageProviderNaming.displayName(forProviderID: id), isOn: Binding(
                        get: { settings.autoWakeProviderIDs.contains(id) },
                        set: { if $0 { settings.autoWakeProviderIDs.insert(id) } else { settings.autoWakeProviderIDs.remove(id) } }
                    ))
                }
                minutes("Wait after the reset", $settings.autoWakeGraceMinutes, 0...60)
            }
        } header: { SettingHeader("5-hour limits") }
    }
}
