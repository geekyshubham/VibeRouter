import SwiftUI

/// Second copies of an app, each signed in with its own account.
struct AppInstancesView: View {
    @ObservedObject var authManager: AuthManager
    @ObservedObject var usageStore: UsageStore

    @State private var copies: [ManagedAppInstance] = []
    @State private var runningIDs: Set<String> = []
    @State private var newApp: ServiceType = .codex
    @State private var newName = ""
    @State private var newAccountID: String?
    @State private var newSurface: ManagedAppInstance.Surface = .app
    @State private var notice: InlineNotice?
    @State private var startingID: String?
    @State private var toDelete: ManagedAppInstance?
    @State private var renamingID: String?
    @State private var renameText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.xl) {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                Text("Use two accounts at the same time")
                    .font(DS.Font.heading)
                    .foregroundStyle(Palette.text)
                    .accessibilityAddTraits(.isHeader)
                Text("A copy of an app has its own sign-in, chats and settings. The app you normally use is not changed. An account can be signed in to one copy at a time.")
                    .font(DS.Font.row)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(copies) { card($0) }
            newCopy
            if let notice { InlineNoticeView(notice: notice) { self.notice = nil } }
        }
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
        .alert("Delete \(toDelete?.name ?? "this copy")?", isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } })) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { if let copy = toDelete { delete(copy, withFolder: false) } }
            Button("Delete and move its folder to the Trash", role: .destructive) { if let copy = toDelete { delete(copy, withFolder: true) } }
        } message: {
            Text("Its chats and settings stay in its folder unless you also move that to the Trash.")
        }
    }

    // MARK: - New copy

    private var newCopy: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            Text("New copy")
                .font(DS.Font.title)
                .foregroundStyle(Palette.text)
                .accessibilityAddTraits(.isHeader)
            choice("App") {
                Picker("App", selection: $newApp) {
                    ForEach(AppInstanceManager.launchableProviders, id: \.self) { Text($0.displayName).tag($0) }
                }
            }
            .onChange(of: newApp) {
                newAccountID = nil
                newSurface = AppInstanceManager.surfaces(for: $0)[0]
            }
            if AppInstanceManager.surfaces(for: newApp).count > 1 {
                choice("Opens as") {
                    Picker("Opens as", selection: $newSurface) {
                        ForEach(AppInstanceManager.surfaces(for: newApp), id: \.self) {
                            Text(AppInstanceManager.surfaceLabel($0, type: newApp)).tag($0)
                        }
                    }
                }
            }
            if AppInstanceManager.acceptsBoundAccount(draft) {
                accountPicker(newApp, selection: $newAccountID)
            } else {
                Text("The Claude app signs in inside its own window. To use an account from VibeRouter, choose Claude Code in Terminal.")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: DS.Space.md) {
                TextField("Name", text: $newName, prompt: Text("Name, for example \(newApp.displayName) work"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .onSubmit(create)
                Button("Create", action: create).buttonStyle(ProminentActionButtonStyle())
            }
        }
        .font(DS.Font.body)
        .padding(DS.Space.xl)
        .cardSurface(tint: Palette.accent)
    }

    private var draft: ManagedAppInstance {
        var copy = ManagedAppInstance.make(name: "", provider: newApp)
        copy.surface = newSurface.rawValue
        return copy
    }

    private func create() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        var copy = ManagedAppInstance.make(name: name.isEmpty ? "\(newApp.displayName) \(copies.count + 2)" : name, provider: newApp)
        copy.surface = newSurface.rawValue
        copy.boundAccountFile = AppInstanceManager.acceptsBoundAccount(copy) ? newAccountID : nil
        AppInstanceManager.upsert(copy)
        newName = ""
        newAccountID = nil
        notice = InlineNotice(text: "Created \(copy.name). Press Start to open it.")
        reload()
    }

    // MARK: - Existing copies

    private func card(_ copy: ManagedAppInstance) -> some View {
        let running = runningIDs.contains(copy.id)
        return VStack(alignment: .leading, spacing: DS.Space.md) {
            HStack(spacing: DS.Space.md) {
                if let type = copy.serviceType { ProviderIcon(type: type, size: 20) }
                if renamingID == copy.id {
                    TextField("Name", text: $renameText)
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .onSubmit { rename(copy) }
                    Button("Save") { rename(copy) }
                    Button("Cancel") { renamingID = nil }
                } else {
                    SettingLabel(copy.name, describe(copy, running: running))
                    Spacer(minLength: DS.Space.md)
                    control(copy, running: running)
                    menu(copy)
                }
            }
            if AppInstanceManager.acceptsBoundAccount(copy), let type = copy.serviceType {
                accountPicker(type, selection: Binding(
                    get: { copy.boundAccountFile },
                    set: {
                        var updated = copy
                        updated.boundAccountFile = $0
                        AppInstanceManager.upsert(updated)
                        if running { notice = InlineNotice(text: "\(copy.name) uses the new account the next time it starts.") }
                        reload()
                    }
                ))
            }
        }
        .font(DS.Font.body)
        .padding(DS.Space.xl)
        .cardSurface(tint: Palette.accent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(copy.name)
    }

    private func describe(_ copy: ManagedAppInstance, running: Bool) -> String {
        guard let type = copy.serviceType else { return running ? "Running" : "Not running" }
        let surface = AppInstanceManager.surface(of: copy)
        let label = AppInstanceManager.surfaceLabel(surface, type: type)
        if running { return "\(label), running" }
        guard AppInstanceManager.isAppInstalled(for: copy) else {
            return surface == .terminal ? "Install the \(AppInstanceManager.cliName(for: type)) command to start this copy"
                : "Install the \(type.displayName) app to start this copy"
        }
        return "\(label), not running"
    }

    @ViewBuilder
    private func control(_ copy: ManagedAppInstance, running: Bool) -> some View {
        if startingID == copy.id {
            ProgressView().controlSize(.small).accessibilityLabel("Starting")
        } else if running {
            Button("Stop") {
                show(AppInstanceManager.stop(copy))
                reload()
            }
            .buttonStyle(SoftActionButtonStyle())
            .accessibilityLabel("Stop \(copy.name)")
        } else {
            Button("Start") { Task { await start(copy) } }
                .buttonStyle(ProminentActionButtonStyle())
                .disabled(copy.serviceType == nil || !AppInstanceManager.isAppInstalled(for: copy))
                .accessibilityLabel("Start \(copy.name)")
        }
    }

    private func menu(_ copy: ManagedAppInstance) -> some View {
        Menu {
            Button("Rename…") {
                renameText = copy.name
                renamingID = copy.id
            }
            Button("Duplicate") {
                let new = AppInstanceManager.duplicate(copy)
                notice = InlineNotice(text: "Created \(new.name). Choose an account for it.")
                reload()
            }
            Button("Show folder in Finder") { AppInstanceManager.revealInFinder(copy) }
            Divider()
            Button("Delete…", role: .destructive) { toDelete = copy }.disabled(runningIDs.contains(copy.id))
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Actions for \(copy.name)")
    }

    private func accountPicker(_ type: ServiceType, selection: Binding<String?>) -> some View {
        choice("Account") {
            Picker("Account", selection: selection) {
                Text("Sign in yourself").tag(String?.none)
                ForEach(authManager.accounts(for: type)) { account in
                    let used = usageStore.snapshot(for: account)?.headlineUsedPercent()
                    Text(AccountName.text(for: account) + (used.map { ", \(Int($0.rounded()))% used" } ?? "")).tag(String?.some(account.id))
                }
            }
        }
    }

    /// A menu with its name in front, in one column.
    private func choice<Content: View>(_ name: String, @ViewBuilder picker: () -> Content) -> some View {
        HStack(spacing: DS.Space.md) {
            Text(name).frame(width: 64 * DS.Font.scale, alignment: .leading).accessibilityHidden(true)
            picker().labelsHidden()
        }
    }

    // MARK: - Actions

    private func rename(_ copy: ManagedAppInstance) {
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingID = nil
        guard !name.isEmpty else { return }
        var updated = copy
        updated.name = name
        AppInstanceManager.upsert(updated)
        reload()
    }

    private func delete(_ copy: ManagedAppInstance, withFolder: Bool) {
        AppInstanceManager.delete(copy)
        notice = InlineNotice(text: "Deleted \(copy.name).")
        let folder = URL(fileURLWithPath: copy.userDataDir)
        if withFolder, FileManager.default.fileExists(atPath: folder.path) {
            do { try FileManager.default.trashItem(at: folder, resultingItemURL: nil) } catch {
                notice = InlineNotice(text: "Deleted \(copy.name), but its folder could not be moved to the Trash.",
                                      isError: true, details: "\(folder.path)\n\(error.localizedDescription)")
            }
        }
        reload()
    }

    private func start(_ copy: ManagedAppInstance) async {
        startingID = copy.id
        let result = await AppInstanceManager.launch(copy)
        startingID = nil
        show(result)
        reload()
    }

    private func show(_ result: AppInstanceLaunchResult) {
        switch result {
        case .launched(let message): notice = InlineNotice(text: message)
        case .failure(let message): notice = InlineNotice(text: message, isError: true)
        }
    }

    private func reload() {
        copies = AppInstanceManager.load()
        runningIDs = Set(copies.filter(AppInstanceManager.isRunning).map(\.id))
    }
}
