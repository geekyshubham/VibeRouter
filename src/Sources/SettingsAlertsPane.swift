import SwiftUI

/// The one switch for alerts. Turning it on is the only thing that makes macOS ask for permission.
struct AlertsToggleRow: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var notifier = Notifier.shared

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            Toggle(isOn: Binding(
                get: { settings.alertsEnabled },
                set: { on in
                    settings.alertsEnabled = on
                    if on { notifier.requestPermission() }
                }
            )) { SettingLabel("Alerts", "A macOS notification before a limit runs out, and when it is back.") }
            if settings.alertsEnabled, notifier.permission == .denied {
                HStack(alignment: .firstTextBaseline) {
                    Label("macOS has notifications from VibeRouter turned off.", systemImage: "exclamationmark.triangle.fill")
                        .font(DS.Font.label)
                        .foregroundStyle(MenuBarDesign.warning)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: DS.Space.md)
                    Button("Open System Settings") { notifier.openSystemSettings() }
                }
            }
        }
        .onAppear { notifier.refreshPermission() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in notifier.refreshPermission() }
    }
}

struct SettingsAlertsPane: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        Form {
            Section { AlertsToggleRow() }
            Section {
                Toggle("A limit is nearly used up", isOn: $settings.alertNearlyOut)
                if settings.alertNearlyOut {
                    percent("First alert at", $settings.alertFirstPercent, 50...(settings.alertSecondPercent - 5))
                    percent("Second alert at", $settings.alertSecondPercent, (settings.alertFirstPercent + 5)...100)
                }
                Toggle(isOn: $settings.alertLimitReset) {
                    SettingLabel("A limit is available again", "Only for limits you were alerted about.")
                }
                Toggle("An account needs you to sign in again", isOn: $settings.alertNeedsSignIn)
            } header: {
                SettingHeader("Tell me when")
            } footer: {
                Text("Each alert comes once per account and limit until that limit resets.")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
            }
            .disabled(!settings.alertsEnabled)
        }
        .settingsForm()
    }

    private func percent(_ title: String, _ value: Binding<Int>, _ range: ClosedRange<Int>) -> some View {
        Stepper(value: value, in: range, step: 5) {
            LabeledContent(title) { Text("\(value.wrappedValue)% used").foregroundStyle(Palette.textSecondary) }
        }
    }
}
