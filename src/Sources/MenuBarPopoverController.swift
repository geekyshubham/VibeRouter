import AppKit
import Combine
import SwiftUI

@MainActor
final class MenuBarPopoverController: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()
    private weak var statusItem: NSStatusItem?

    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var textSize: AnyCancellable?

    private let serverManager: ServerManager
    private let authManager: AuthManager
    private let usageStore: UsageStore
    private let onOpenSettings: () -> Void
    private let onQuit: () -> Void

    init(
        serverManager: ServerManager,
        authManager: AuthManager,
        usageStore: UsageStore,
        onOpenSettings: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.serverManager = serverManager
        self.authManager = authManager
        self.usageStore = usageStore
        self.onOpenSettings = onOpenSettings
        self.onQuit = onQuit
        super.init()

        // Semitransient keeps the panel open while interacting with buttons (Wake, tabs).
        // Transient often swallows the first click and closes before the action runs.
        popover.behavior = .semitransient
        popover.animates = true
        popover.delegate = self
        applyAppearance()
        // The panel is wider at larger text sizes.
        textSize = AppSettings.shared.$textScale.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self, self.popover.isShown else { return }
            self.popover.contentSize = NSSize(width: MenuBarDesign.panelWidth, height: self.popover.contentSize.height)
        }
        NotificationCenter.default.addObserver(
            forName: .appearanceModeChanged, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.applyAppearance() } }
    }

    /// NSPopover takes the menu bar's appearance unless told otherwise; nil follows the system.
    private func applyAppearance() {
        let name: NSAppearance.Name? = switch AppSettings.shared.appearanceMode {
        case "light": .aqua
        case "dark": .darkAqua
        default: nil
        }
        let appearance = name.flatMap(NSAppearance.init(named:))
        popover.appearance = appearance
        popover.contentViewController?.view.window?.appearance = appearance
    }

    func attach(to statusItem: NSStatusItem) {
        self.statusItem = statusItem
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(togglePopover(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let event = NSApp.currentEvent else {
            showPopover()
            return
        }

        if event.type == .rightMouseUp {
            showContextMenu()
            return
        }

        if popover.isShown {
            closePopover()
        } else {
            showPopover()
        }
    }

    func showPopover() {
        guard let button = statusItem?.button else { return }
        NSApp.activate(ignoringOtherApps: true)

        // Determine the popover height EXPLICITLY (not content-driven). An NSPopover
        // otherwise grows to fit its SwiftUI content and, with many providers, runs
        // off the top of the screen. We compute a height that fits below the menu bar
        // and above the Dock (reserving room for the popover arrow), then force it via
        // `contentSize` + `sizingOptions = []` so the ScrollView scrolls inside a
        // fixed frame instead of expanding the window.
        let screen = button.window?.screen ?? NSScreen.main
        let visibleHeight = screen?.visibleFrame.height ?? 800
        let panelHeight = max(400, min(visibleHeight - 56, 820))

        let panelView = MenuBarPanelView(
            serverManager: serverManager,
            authManager: authManager,
            usageStore: usageStore,
            panelHeight: panelHeight,
            onOpenSettings: { [weak self] in
                self?.closePopover()
                self?.onOpenSettings()
            },
            onQuit: { [weak self] in
                self?.closePopover()
                self?.onQuit()
            }
        )

        let hosting = NSHostingController(rootView: panelView)
        // Stop the hosting controller from resizing the popover to fit content.
        hosting.sizingOptions = []
        let size = NSSize(width: MenuBarDesign.panelWidth, height: panelHeight)
        hosting.preferredContentSize = size
        popover.contentViewController = hosting
        popover.contentSize = size
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        installOutsideClickMonitors()
    }

    private func closePopover() {
        popover.performClose(nil)
        removeOutsideClickMonitors()
    }

    private func installOutsideClickMonitors() {
        removeOutsideClickMonitors()

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.closePopoverIfClickIsOutside()
        }

        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            self?.closePopoverIfClickIsOutside()
            return event
        }
    }

    private func removeOutsideClickMonitors() {
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
            self.localClickMonitor = nil
        }
    }

    private func closePopoverIfClickIsOutside() {
        guard popover.isShown else { return }
        guard let popoverWindow = popover.contentViewController?.view.window else {
            closePopover()
            return
        }

        let mouseLocation = NSEvent.mouseLocation
        if popoverWindow.frame.contains(mouseLocation) {
            return
        }

        if let statusButton = statusItem?.button,
           let statusWindow = statusButton.window
        {
            let buttonFrame = statusButton.convert(statusButton.bounds, to: nil)
            let screenButtonFrame = statusWindow.convertToScreen(buttonFrame)
            if screenButtonFrame.contains(mouseLocation) {
                return
            }
        }

        closePopover()
    }

    func popoverDidClose(_ notification: Notification) {
        removeOutsideClickMonitors()
    }

    private func showContextMenu() {
        let menu = NSMenu()
        // Items say themselves whether they can be used.
        menu.autoenablesItems = false
        let state = ProxyController.shared.state
        let isUp = state.isRunning || state.isBusy
        add("Settings…", #selector(openSettingsAction), to: menu)
        add("Open Console", #selector(openConsoleAction), to: menu).isEnabled = state.isRunning
        add("Copy Proxy Address", #selector(copyAddressAction), to: menu)
        menu.addItem(.separator())
        add(isUp ? "Stop Proxy" : "Start Proxy", isUp ? #selector(stopAction) : #selector(startAction), to: menu)
        menu.addItem(.separator())
        add("Quit VibeRouter", #selector(quitAction), to: menu)

        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    @discardableResult
    private func add(_ title: String, _ action: Selector, to menu: NSMenu) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func startAction() { ProxyController.shared.start() }
    @objc private func stopAction() { ProxyActions.stop() }
    @objc private func openSettingsAction() { onOpenSettings() }
    @objc private func copyAddressAction() { AccountActions.copy(ProxyActions.address) }
    @objc private func openConsoleAction() { ConsoleOpener.open() }
    @objc private func quitAction() { onQuit() }
}
