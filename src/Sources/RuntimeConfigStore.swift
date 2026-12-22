import Foundation

/// Everything besides the settings files that decides what the backend's configuration contains.
struct RuntimeConfigInputs {
    var reservedCustomProviderKeys: Set<String> = []
    var disabledCustomProviderIDs: Set<String> = []
    var disabledOAuthProviderKeys: [String] = []
    var zaiAPIKeys: [String] = []
    var customProviderAuthRecords: [ConfigProviderAuthRecord] = []
    var includeManagedZAIProvider = false
    var kiroModelIDs: [String] = []
    var proxyPort = ProxyPorts.client
    var localAPIKey = ""
    /// The local key, and the shared one while old tools may still use it.
    var ownAccessKeys: [String] = []
    var discoveredModels = ProviderModelDiscovery.Snapshot()
    var managementKey = ""

    func injected(base: [String: Any]) -> ConsoleSettings.Injected {
        var providerKeys = Dictionary(grouping: customProviderAuthRecords, by: \.providerID).mapValues { Set($0.map(\.apiKey)) }
        providerKeys[ProviderCatalog.managedZAIProviderName, default: []].formUnion(zaiAPIKeys)
        return ConsoleSettings.Injected(
            // The shared key is never the user's own, even when it is not accepted any more.
            accessKeys: Set(ownAccessKeys).union([LocalAPIKey.legacyShared]), base: base, proxyPort: proxyPort,
            disabledOAuthProviders: Set(disabledOAuthProviderKeys), providerKeys: providerKeys
        )
    }
}

extension ConfigComposer {
    /// The complete backend configuration. `base` already includes what the console changed.
    static func runtimeRoot(base: [String: Any], overlay: [String: Any], inputs: RuntimeConfigInputs) -> [String: Any] {
        var root = composeRuntimeConfig(
            baseRoot: base,
            reservedCustomProviderKeys: inputs.reservedCustomProviderKeys,
            disabledCustomProviderIDs: inputs.disabledCustomProviderIDs,
            disabledOAuthProviderKeys: inputs.disabledOAuthProviderKeys,
            zaiAPIKeys: inputs.zaiAPIKeys,
            customProviderAuthRecords: inputs.customProviderAuthRecords,
            includeManagedZAIProvider: inputs.includeManagedZAIProvider,
            managedZAIProviderName: ProviderCatalog.managedZAIProviderName,
            keylessProviderIDs: ConsoleSettings.addedProviderIDs(overlay)
        )
        root = settingKiroBridge(in: root, modelIDs: inputs.kiroModelIDs, proxyPort: inputs.proxyPort, apiKey: inputs.localAPIKey)
        root = ProviderModelDiscovery.applying(inputs.discoveredModels, to: root, optedOut: ProviderModelDiscovery.optedOutProviderIDs(in: base))
        root = ConsoleSettings.removingModels(from: root)
        root = settingAccessKeys(in: root, own: inputs.ownAccessKeys)
        ensureManagementSecretKey(in: &root, plaintextKey: inputs.managementKey)
        return root
    }
}

/// The files behind the backend's configuration, all in one folder.
struct RuntimeConfigStore {
    let directory: URL

    var runtimeURL: URL { directory.appendingPathComponent("merged-config.yaml") }
    private var overlayURL: URL { directory.appendingPathComponent(ConsoleSettings.overlayFilename) }
    private var baselineURL: URL { directory.appendingPathComponent(ConsoleSettings.baselineFilename) }

    /// What the console changed so far.
    var overlay: [String: Any] { ConsoleSettings.load(overlayURL) ?? [:] }

    /// Saves what the console changed since the last `write`. Returns the provider keys it removed
    /// that the app stores itself. `base` includes the current overlay.
    func captureConsoleEdits(base: [String: Any], inputs: RuntimeConfigInputs) throws -> [(provider: String, key: String)] {
        guard let runtime = ConsoleSettings.loadRuntime(runtimeURL) else { return [] }
        let injected = inputs.injected(base: base), before = overlay
        let baseline: [String: Any]
        if let saved = ConsoleSettings.load(baselineURL) {
            baseline = saved
        } else {
            // Written by a version that kept no baseline.
            baseline = ConsoleSettings.firstBaseline(
                runtime: runtime, composed: ConfigComposer.runtimeRoot(base: base, overlay: before, inputs: inputs), injected: injected
            )
        }
        let after = ConsoleSettings.capture(runtime: runtime, baseline: baseline, overlay: before, injected: injected)
        if !(after as NSDictionary).isEqual(to: before) { try ConsoleSettings.save(after, to: overlayURL) }
        return ConsoleSettings.removedProviderKeys(runtime: runtime, baseline: baseline, injected: injected)
    }

    func write(_ root: [String: Any]) throws {
        try ConsoleSettings.save(ConsoleSettings.baseline(of: root), to: baselineURL)
        try ConsoleSettings.save(root, to: runtimeURL)
    }
}
