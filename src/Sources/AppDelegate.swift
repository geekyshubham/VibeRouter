import Cocoa
import SwiftUI
import Combine

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var statusItem: NSStatusItem!
    /// Strong retention while open. Cleared in `windowWillClose` (not the non-existent `windowDidClose`).
    var settingsWindow: NSWindow?
    private var welcomeWindow: NSWindow?
    var serverManager: ServerManager!
    var thinkingProxy: ThinkingProxy!
    let authManager = AuthManager()
    let usageStore = UsageStore()
    let appSettings = AppSettings.shared
    let nativeSession = NativeSessionManager.shared
    private var wakeScheduler: QuotaWakeScheduler!
    private var settingsCancellables = Set<AnyCancellable>()
    private var popoverController: MenuBarPopoverController!
    private var alertCenter: UsageAlertCenter!
    private var authFileMonitor: DispatchSourceFileSystemObject?
    private var userConfigFileMonitor: DispatchSourceFileSystemObject?
    private var configInputPoller: DispatchSourceTimer?
    private var modelPickerPoller: DispatchSourceTimer?
    private var pendingAuthRefresh: DispatchWorkItem?
    private var polledConfigInputsFingerprint = ""
    /// What the menu bar shows now, so an unchanged value does not redraw it.
    private var shownStatus: (status: MenuBarStatus, isRunning: Bool)?

    /// Agent apps don't activate an existing instance. A second copy is the usual
    /// "I clicked the app and it crashed" report: duplicate status item, bind fail, quit.
    private static func exitIfAlreadyRunning() -> Bool {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }
        guard let existing = others.first else { return false }
        DistributedNotificationCenter.default().postNotificationName(
            VibeRouterDistributedCommand.showInterface, object: nil, userInfo: nil, deliverImmediately: true
        )
        existing.activate(options: [.activateIgnoringOtherApps])
        NSLog("[VibeRouter] Already running (pid %d); showing its interface", existing.processIdentifier)
        NSApp.terminate(nil)
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        LocalAPIKey.prepare()
        AppHTTP.removeOldCache()
        // LSUIElement has no Dock icon, so clicking VibeRouter.app starts a second copy
        // that fights for the status item and port 8317 — looks like a crash.
        if Self.exitIfAlreadyRunning() { return }

        // Setup standard Edit menu for keyboard shortcuts (Cmd+C/V/X/A)
        setupMainMenu()
        AppSettings.shared.applyAppearance()

        // Initialize managers
        serverManager = ProxyController.shared.serverManager
        thinkingProxy = ProxyController.shared.proxy

        // Sync Vercel AI Gateway config from ServerManager to ThinkingProxy
        syncVercelConfig()
        serverManager.onVercelConfigChanged = { [weak self] in
            self?.syncVercelConfig()
        }
        AccountActions.shared.configure(serverManager: serverManager, authManager: authManager)
        AccountActions.shared.openSettings = { [weak self] in self?.openSettings() }

        popoverController = MenuBarPopoverController(
            serverManager: serverManager,
            authManager: authManager,
            usageStore: usageStore,
            onOpenSettings: { [weak self] in self?.openSettings() },
            onQuit: { [weak self] in self?.quit() }
        )

        // Setup menu bar popover
        setupMenuBar()
        usageStore.configure { [weak self] in
            self?.authManager.serviceAccounts.mapValues { $0.accounts } ?? [:]
        }
        usageStore.nativeSession = nativeSession
        authManager.refreshInBackground()
        usageStore.clearCachedUsage()
        // Load cached model prices immediately and refresh the live feed (models.dev) in the
        // background, so cost estimates track real pricing rather than a frozen table.
        RemotePricingCatalog.bootstrap()
        // Load persisted per-day usage before the first scan, so the date pickers can show
        // history immediately instead of looking empty until a scan lands.
        UsageDailyStore.bootstrap(historyDays: AppSettings.shared.analyticsHistoryDays)
        usageStore.refreshDailySummary()
        usageStore.startAutoRefresh()
        // Keep OAuth access tokens fresh (refresh ~15 minutes before expiry).
        TokenRefreshService.startAutoRefresh()
        ClaudeLoginExpiryWatcher.shared.start { title, body in
            guard AppSettings.shared.alertNeedsSignIn else { return }
            Notifier.shared.send(title: title, body: body)
        }

        setupSessionAndScheduler()
        setupAlertsAndSwitching()
        preloadIcons()

        ProxyController.shared.start()
        UpdateController.shared.start()

        // Monitor auth directory for credential file changes (app-lifetime scope)
        startMonitoringAuthDirectory()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAuthDirectoryChanged),
            name: .authDirectoryChanged,
            object: nil
        )
        registerCLICommands()
        let modelPoller = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        modelPoller.schedule(deadline: .now() + 15, repeating: 15)
        modelPoller.setEventHandler {
            _ = CLIHarnessAutoconfigure.refreshManagedModelPickers()
            if ProxyActivity.isQuiet(for: CLIHarnessAutoconfigure.t3QuietSeconds) {
                T3AntigravityInstances.sync()
            }
        }
        modelPoller.resume()
        modelPickerPoller = modelPoller
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(handleWake), name: NSWorkspace.didWakeNotification, object: nil
        )
        showWelcomeIfNeeded()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return false
    }

    /// Allow the separately invoked `viberouter` command to control the already-running
    /// menu-bar process without opening a second app instance or exposing a network port.
    private func registerCLICommands() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(openSettings), name: VibeRouterDistributedCommand.showInterface, object: nil)
        center.addObserver(self, selector: #selector(handleCLIServerStart), name: VibeRouterDistributedCommand.serverStart, object: nil)
        center.addObserver(self, selector: #selector(handleCLIServerStop), name: VibeRouterDistributedCommand.serverStop, object: nil)
        center.addObserver(self, selector: #selector(handleCLIServerRestart), name: VibeRouterDistributedCommand.serverRestart, object: nil)
        center.addObserver(self, selector: #selector(handleCLIProviderState(_:)), name: VibeRouterDistributedCommand.providerState, object: nil)
        center.addObserver(self, selector: #selector(handleCLISettingsChanged), name: VibeRouterDistributedCommand.settingsChanged, object: nil)
    }

    @objc private func handleCLIServerStart() { ProxyController.shared.start() }

    @objc private func handleCLIServerStop() { ProxyController.shared.stop() }

    @objc private func handleCLIServerRestart() { ProxyController.shared.restart() }

    /// Numbers from before the Mac slept are old by definition. The network needs a moment first.
    @objc private func handleWake() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.refreshUsage() }
    }

    private var accounts: [ServiceType: [AuthAccount]] { authManager.serviceAccounts.mapValues { $0.accounts } }

    private func refreshUsage(_ types: [ServiceType] = ServiceType.allCases) {
        Task { await usageStore.refreshVisibleProviders(from: types, accounts: accounts) }
    }

    @objc private func handleCLIProviderState(_ note: Notification) {
        guard let provider = note.userInfo?["provider"] as? String,
              let enabled = note.userInfo?["enabled"] as? Bool
        else { return }
        serverManager.setProviderEnabled(provider, enabled: enabled)
    }

    @objc private func handleCLISettingsChanged() {
        // Settings were persisted by the CLI. UserDefaults notifications do not cross
        // process boundaries, so rebuild the schedules/config that depend on them.
        usageStore.applyRefreshSettings()
        serverManager.handleObservedConfigInputsChanged()
    }
    
    private func setupSessionAndScheduler() {
        // Detect which account is currently live in each native tool (Codex/Claude/Gemini).
        nativeSession.refresh(accounts: authManager.serviceAccounts.mapValues { $0.accounts })

        // Automatic "wake 5h window" keep-alive scheduler.
        wakeScheduler = QuotaWakeScheduler(settings: appSettings)
        wakeScheduler.configure(
            usageStore: usageStore,
            accountsProvider: { [weak self] in
                self?.authManager.serviceAccounts.mapValues { $0.accounts } ?? [:]
            },
            proxyPortProvider: { [weak self] in
                Int(self?.thinkingProxy.proxyPort ?? 8317)
            }
        )
        if appSettings.autoWakeEnabled {
            wakeScheduler.start()
        }

        // React to settings changes live.
        appSettings.$autoWakeEnabled
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                guard let self else { return }
                if enabled { self.wakeScheduler.start() } else { self.wakeScheduler.stop() }
            }
            .store(in: &settingsCancellables)

        Publishers.Merge(
            appSettings.$usageRefreshMinutes.map { _ in () },
            appSettings.$statusRefreshMinutes.map { _ in () }
        )
        .dropFirst()
        .debounce(for: .milliseconds(400), scheduler: DispatchQueue.main)
        .sink { [weak self] in
            self?.usageStore.applyRefreshSettings()
        }
        .store(in: &settingsCancellables)

        // A longer or shorter history needs its own scan.
        appSettings.$analyticsHistoryDays
            .dropFirst()
            .removeDuplicates()
            .debounce(for: .milliseconds(400), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.usageStore.invalidateCostScanThrottle()
                self?.refreshUsage()
            }
            .store(in: &settingsCancellables)

        // Everything the menu bar item depends on, and a minute tick for its countdown.
        Publishers.MergeMany(
            usageStore.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            authManager.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            appSettings.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            ProxyController.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: AccountHealth.changed).map { _ in () }.eraseToAnyPublisher(),
            Timer.publish(every: 60, tolerance: 5, on: .main, in: .common).autoconnect().map { _ in () }.eraseToAnyPublisher()
        )
        .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
        .sink { [weak self] in self?.updateMenuBar() }
        .store(in: &settingsCancellables)
    }

    private func setupAlertsAndSwitching() {
        let notifier = Notifier.shared
        notifier.start()
        // People who allowed notifications before alerts had a setting keep getting them.
        if !appSettings.hasChosenAlerts {
            notifier.refreshPermission { [weak self] in
                guard let self, !self.appSettings.hasChosenAlerts, notifier.permission == .allowed else { return }
                self.appSettings.alertsEnabled = true
            }
        }
        notifier.onOpen = { [weak self] in self?.openOverview() }
        notifier.onSignIn = { [weak self] id in
            guard let self else { return }
            self.openOverview()
            if let account = self.accounts.values.joined().first(where: { $0.id == id }) { AccountActions.shared.signInAgain(account) }
        }
        notifier.onSwitch = { [weak self] in
            self?.openOverview()
            AccountSwitcher.shared.acceptSuggestion()
        }
        notifier.onDismissSwitch = { AccountSwitcher.shared.turnDownSuggestion() }

        AccountSwitcher.shared.onSwitched = { [weak self] type in
            guard let self else { return }
            self.nativeSession.refresh(accounts: self.accounts)
            self.refreshUsage([type])
        }
        NotificationCenter.default.publisher(for: .accountSwitchSuggested)
            .receive(on: DispatchQueue.main)
            .sink { note in
                guard let account = note.userInfo?["account"] as? AuthAccount, let reason = note.userInfo?["reason"] as? String,
                      AccountSwitcher.shared.suggest(account, reason: reason)
                else { return }
                Notifier.shared.sendSwitchSuggestion(
                    title: "Switch \(account.type.displayName) to \(AccountName.text(for: account))?", body: reason, accountID: account.id
                )
            }
            .store(in: &settingsCancellables)

        alertCenter = UsageAlertCenter(
            rows: { [weak self] in self.map { VisibleAccounts.rows($0.authManager, $0.usageStore) } ?? [] },
            send: { Notifier.shared.send($0) }
        )
        alertCenter.start(usage: usageStore.objectWillChange.map { _ in () }.eraseToAnyPublisher())
    }

    private func preloadIcons() {
        let statusIconSize = NSSize(width: 18, height: 18)
        let serviceIconSize = NSSize(width: 20, height: 20)
        
        let iconsToPreload = [
            ("icon-active.png", statusIconSize),
            ("icon-inactive.png", statusIconSize),
            ("icon-codex.png", serviceIconSize),
            ("icon-claude.png", serviceIconSize),
            ("icon-gemini.png", serviceIconSize),
            ("icon-grok.png", serviceIconSize),
            ("icon-kiro.png", serviceIconSize)
        ]
        
        for (name, size) in iconsToPreload {
            if IconCatalog.shared.image(named: name, resizedTo: size, template: true) == nil {
                NSLog("[IconPreload] Warning: Failed to preload icon '%@'", name)
            }
        }
    }
    
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "About VibeRouter", action: #selector(showAbout), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Show Limits", action: #selector(openOverview), keyEquivalent: "1"))
        appMenu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ","))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Quit VibeRouter", action: #selector(quit), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit menu (for Cmd+C/V/X/A to work)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        editMenu.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowMenu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)
        NSApplication.shared.windowsMenu = windowMenu

        NSApplication.shared.mainMenu = mainMenu
    }
    
    func setupMenuBar() {
        // Variable, so the item is always as wide as its text.
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.isVisible = true
        updateMenuBar()
        popoverController.attach(to: statusItem)
    }

    private func updateMenuBar() {
        guard let button = statusItem?.button else { return }
        let isRunning = ProxyController.shared.state.isRunning
        let status = MenuBarStatus.make(
            style: appSettings.menuBarStyle, accountID: appSettings.menuBarAccountID,
            rows: VisibleAccounts.rows(authManager, usageStore), now: Date()
        )
        if let shownStatus, shownStatus == (status, isRunning) { return }
        shownStatus = (status, isRunning)
        status.apply(to: button, icon: Self.statusIcon(isRunning: isRunning))
    }

    private static func statusIcon(isRunning: Bool) -> NSImage? {
        if let icon = IconCatalog.shared.image(named: isRunning ? "icon-active.png" : "icon-inactive.png",
                                               resizedTo: NSSize(width: 18, height: 18), template: true) { return icon }
        let fallback = NSImage(systemSymbolName: isRunning ? "network" : "network.slash", accessibilityDescription: "VibeRouter")
        fallback?.isTemplate = true
        return fallback
    }

    @objc private func checkForUpdates() { UpdateController.shared.checkForUpdates() }

    @objc func showAbout() {
        AboutWindowController.show()
    }

    @objc func openOverview() {
        popoverController?.showPopover()
    }

    @objc func openSettings() {
        if settingsWindow == nil {
            createSettingsWindow()
        }
        settingsWindow?.bringToFront()
    }

    func createSettingsWindow() {
        settingsWindow = makeWindow(title: "VibeRouter Settings", size: NSSize(width: 700, height: 740), minimum: NSSize(width: 620, height: 560),
                                    content: SettingsView(serverManager: serverManager, authManager: authManager, usageStore: usageStore))
    }

    private func makeWindow(title: String, size: NSSize, minimum: NSSize, content: some View) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = title
        // The title bar takes the palette background instead of system chrome,
        // so it changes with the light/dark setting along with the content.
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .paletteBackground
        window.contentView = NSHostingView(rootView: content)
        window.setContentSize(size)
        window.minSize = minimum
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false
        return window
    }

    /// Only on a first run. An install that already has accounts knows its way around.
    private func showWelcomeIfNeeded() {
        guard !appSettings.welcomeFinished else { return }
        authManager.checkAuthStatus()
        guard accounts.values.allSatisfy(\.isEmpty) else {
            appSettings.welcomeFinished = true
            return
        }
        let window = makeWindow(title: "Welcome", size: NSSize(width: 560, height: 640), minimum: NSSize(width: 520, height: 540),
                                content: WelcomeView(serverManager: serverManager, authManager: authManager) { [weak self] in
                                    self?.welcomeWindow?.close()
                                    self?.openOverview()
                                })
        welcomeWindow = window
        window.bringToFront()
    }

    /// Correct NSWindowDelegate hook — `windowDidClose` is not a real delegate method
    /// (compiler warns it nearly matches `windowDidExpose`), so closed windows were never
    /// cleared. Combined with auth/config observers that called `makeKeyAndOrderFront`, that
    /// made Settings reappear on top of other apps after token/config file churn.
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === settingsWindow {
            settingsWindow = nil
        }
        // Closing the welcome is an answer too. It must not come back at every launch.
        if notification.object as? NSWindow === welcomeWindow {
            welcomeWindow = nil
            appSettings.welcomeFinished = true
        }
    }

    /// Min gap between full quota re-fetches triggered by auth-dir FSEvents (not the user timer).
    private var lastAuthDrivenUsageRefreshAt: Date = .distantPast
    private let authDrivenUsageRefreshMinInterval: TimeInterval = 45

    @objc func handleAuthDirectoryChanged() {
        // Quiet background refresh only — never orderFront/activate. Token refresh and the
        // 5s config fingerprint poll rewrite files often; stealing focus here is what made
        // Settings or the menu-bar chrome jump on top of the user's work intermittently.
        NSLog("[AppDelegate] Auth/config inputs changed — refreshing in background")
        serverManager.handleObservedConfigInputsChanged()
        authManager.refreshInBackground()
        nativeSession.refresh(accounts: accounts)

        // Debounce quota fetches: FSEvents can fire in bursts when any auth JSON is rewritten.
        // Continuous materialize thrash used to re-enter here every second.
        let now = Date()
        guard now.timeIntervalSince(lastAuthDrivenUsageRefreshAt) >= authDrivenUsageRefreshMinInterval
        else {
            NSLog("[AppDelegate] Skipping quota refresh (debounced; last was < %.0fs ago)", authDrivenUsageRefreshMinInterval)
            return
        }
        lastAuthDrivenUsageRefreshAt = now
        refreshUsage()
    }

    @objc func quit() {
        guard ProxyActions.mayInterrupt("Quit VibeRouter?", action: "Quit") else { return }
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        TokenRefreshService.stopAutoRefresh()
        ClaudeLoginExpiryWatcher.shared.stop()
        usageStore.stopAutoRefresh()
        wakeScheduler?.stop()
        NotificationCenter.default.removeObserver(self, name: .authDirectoryChanged, object: nil)
        pendingAuthRefresh?.cancel()
        authFileMonitor?.cancel()
        authFileMonitor = nil
    }

    /// Waits for the proxy to end, so it never outlives the app and holds its port.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A second copy quits before it has a proxy of its own.
        guard serverManager != nil, ProxyController.shared.state != .stopped else { return .terminateNow }
        var hasReplied = false
        @MainActor func reply() {
            guard !hasReplied else { return }
            hasReplied = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        ProxyController.shared.stop { DispatchQueue.main.async { reply() } }
        // Quitting must not hang on a server that does not end.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { reply() }
        return .terminateLater
    }

    // MARK: - Auth Directory Monitoring

    private func startMonitoringAuthDirectory() {
        let authDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cli-proxy-api")
        try? FileManager.default.createDirectory(at: authDir, withIntermediateDirectories: true)

        let fileDescriptor = open(authDir.path, O_EVTONLY)
        guard fileDescriptor >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileDescriptor,
            eventMask: [.write, .delete, .rename],
            queue: DispatchQueue.main
        )

        source.setEventHandler { [weak self] in
            self?.refreshUserConfigFileMonitor()
            self?.pendingAuthRefresh?.cancel()
            let workItem = DispatchWorkItem {
                self?.postObservedConfigInputsChanged(reason: "Auth directory changed")
            }
            self?.pendingAuthRefresh = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
        }

        source.setCancelHandler {
            close(fileDescriptor)
        }

        source.resume()
        authFileMonitor = source
        refreshUserConfigFileMonitor()
        startPollingConfigInputs()
    }

    private func refreshUserConfigFileMonitor() {
        userConfigFileMonitor?.cancel()
        userConfigFileMonitor = nil

        let configURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cli-proxy-api")
            .appendingPathComponent("config.yaml")

        guard FileManager.default.fileExists(atPath: configURL.path) else {
            return
        }

        let fileDescriptor = open(configURL.path, O_EVTONLY)
        guard fileDescriptor >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileDescriptor,
            eventMask: [.write, .delete, .rename],
            queue: DispatchQueue.main
        )

        source.setEventHandler { [weak self] in
            if source.data.contains(.delete) || source.data.contains(.rename) {
                self?.refreshUserConfigFileMonitor()
            }
            self?.pendingAuthRefresh?.cancel()
            let workItem = DispatchWorkItem {
                self?.postObservedConfigInputsChanged(reason: "User config changed")
            }
            self?.pendingAuthRefresh = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: workItem)
        }

        source.setCancelHandler {
            close(fileDescriptor)
        }

        source.resume()
        userConfigFileMonitor = source
    }

    private func startPollingConfigInputs() {
        configInputPoller?.cancel()
        polledConfigInputsFingerprint = currentConfigInputsFingerprint()

        // 5s is plenty for config/auth changes; 1s SHA-256 of credential files burned CPU.
        let poller = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        poller.schedule(deadline: .now() + 5, repeating: 5)
        poller.setEventHandler { [weak self] in
            guard let self else { return }
            let currentFingerprint = self.currentConfigInputsFingerprint()
            guard currentFingerprint != self.polledConfigInputsFingerprint else {
                return
            }
            DispatchQueue.main.async {
                self.polledConfigInputsFingerprint = currentFingerprint
                self.postObservedConfigInputsChanged(reason: "Config input fingerprint changed during poll")
            }
        }
        poller.resume()
        configInputPoller = poller
    }

    private func postObservedConfigInputsChanged(reason: String) {
        polledConfigInputsFingerprint = currentConfigInputsFingerprint()
        NSLog("[AppDelegate] %@ — posting notification", reason)
        NotificationCenter.default.post(name: .authDirectoryChanged, object: nil)
    }

    private func currentConfigInputsFingerprint() -> String {
        ConfigInputFingerprint.compute(
            in: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cli-proxy-api"),
            userConfigFilename: "config.yaml"
        )
    }

    // MARK: - Vercel Config Sync

    private func syncVercelConfig() {
        thinkingProxy.vercelConfig = VercelGatewayConfig(
            enabled: serverManager.vercelGatewayEnabled,
            apiKey: serverManager.vercelApiKey
        )
    }
}

extension NSWindow {
    /// LSUIElement apps are never frontmost, and on macOS 14+ activation is cooperative and can
    /// be declined — `makeKeyAndOrderFront` alone then left Settings/About stacked behind the
    /// active app's windows, so clicking "Settings" looked like it did nothing.
    /// `orderFrontRegardless` raises the window even when activation doesn't happen.
    func bringToFront() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        makeKeyAndOrderFront(nil)
        orderFrontRegardless()
    }
}
