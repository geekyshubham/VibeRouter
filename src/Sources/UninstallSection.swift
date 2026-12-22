import SwiftUI

/// Settings section: remove VibeRouter and everything it added to this Mac.
struct UninstallSection: View {
    @State private var showsPlan = false

    var body: some View {
        SettingsGroup {
            HStack {
                Text("Disconnects your tools and deletes VibeRouter's files. You see the full list first.")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Uninstall…", role: .destructive) { showsPlan = true }
                    .accessibilityLabel("Uninstall VibeRouter")
            }
        } header: { SettingHeader("Uninstall VibeRouter") }
        .sheet(isPresented: $showsPlan) { UninstallSheet() }
    }
}

private struct UninstallSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var choices = Uninstaller.Choices()
    @State private var plan: Plan?
    @State private var working = false
    @State private var problems: [String]?

    private struct Plan {
        let tools: [String]
        let changesT3: Bool
        let items: [Uninstaller.Item]
        let kept: [String]
        let sharesAccountFolder: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.xl) {
            if let problems { finished(problems) } else { confirmation }
        }
        .padding(DS.Space.xxl)
        .font(DS.Font.body)
        .foregroundStyle(Palette.text)
        .toggleStyle(.checkbox)
        .buttonStyle(SoftActionButtonStyle())
        .frame(width: 480 * DS.Font.scale)
        .background(Palette.background)
        .task(id: choices) { await loadPlan() }
        .interactiveDismissDisabled(working || problems != nil)
    }

    @ViewBuilder private var confirmation: some View {
        Text("Uninstall VibeRouter?").font(DS.Font.heading).accessibilityAddTraits(.isHeader)
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.lg) {
                if let plan {
                    if !plan.tools.isEmpty { entry("Tools to disconnect", plan.tools.joined(separator: ", ")) }
                    if plan.changesT3 { entry("T3 Code", "VibeRouter's entries are taken out. Sessions that use VibeRouter end.") }
                    entry("Login item", "VibeRouter stops opening at login")
                    ForEach(plan.items) { entry($0.title, $0.detail) }
                    if !plan.kept.isEmpty { entry("Kept", plan.kept.joined(separator: "\n")) }
                } else {
                    ProgressView().accessibilityLabel("Making the list")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DS.Space.lg)
        }
        .frame(height: 280)
        .cardSurface(tint: Palette.accent)
        Toggle("Delete chats started through VibeRouter and separate app copies", isOn: $choices.deleteChats).disabled(working)
        VStack(alignment: .leading, spacing: DS.Space.xxs) {
            Toggle("Delete saved accounts", isOn: $choices.deleteAccounts).disabled(working)
            Text(plan?.sharesAccountFolder == true
                ? "VibeProxy is installed and uses the same saved accounts. Deleting them signs it out too."
                : "You would have to sign in to every account again. CLIProxyAPI uses the same accounts, if you have it.")
                .font(DS.Font.label)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Text("Claude Code, Codex and your other apps stay signed in as they are now.")
            .font(DS.Font.label)
            .foregroundStyle(Palette.textSecondary)
        HStack {
            if working { ProgressView().controlSize(.small).accessibilityLabel("Uninstalling") }
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Uninstall", role: .destructive) { uninstall() }
                .buttonStyle(ProminentActionButtonStyle(tint: Palette.dangerFill))
                .disabled(plan == nil)
        }
        .disabled(working)
    }

    @ViewBuilder private func finished(_ problems: [String]) -> some View {
        Text(problems.isEmpty ? "VibeRouter's files are removed" : "Some things could not be removed").font(DS.Font.heading).accessibilityAddTraits(.isHeader)
        if !problems.isEmpty {
            Text(problems.joined(separator: "\n\n"))
                .font(DS.Font.label)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        Text("Quit now, then drag VibeRouter to the Trash. Finder will show it to you.")
            .fixedSize(horizontal: false, vertical: true)
        HStack {
            Spacer()
            Button("Quit VibeRouter") { Uninstaller.quit() }
                .buttonStyle(ProminentActionButtonStyle())
                .keyboardShortcut(.defaultAction)
        }
    }

    private func entry(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.xxs) {
            Text(title).font(DS.Font.title)
            Text(detail).font(DS.Font.label).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func loadPlan() async {
        let choices = choices
        plan = await Task.detached(priority: .userInitiated) {
            let uninstaller = Uninstaller(choices: choices)
            return Plan(tools: uninstaller.connectedTools.map(\.displayName), changesT3: T3Settings.isEnabled(),
                        items: uninstaller.items(), kept: uninstaller.kept(), sharesAccountFolder: uninstaller.sharesAccountFolder)
        }.value
    }

    private func uninstall() {
        working = true
        Task {
            problems = await Uninstaller.run(choices: choices)
            working = false
        }
    }
}
