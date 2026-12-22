import SwiftUI

/// Logins of other apps on this Mac that are not in VibeRouter yet. Used by Settings and the welcome.
struct FoundAccountsList: View {
    @ObservedObject var found: FoundAccounts
    @ObservedObject private var actions = AccountActions.shared

    private var isImporting: Bool { actions.busy.contains(AccountActions.importKey) }

    var body: some View {
        ForEach(found.accounts) { account in
            HStack(spacing: DS.Space.md) {
                ProviderIcon(type: account.serviceType)
                VStack(alignment: .leading, spacing: 1) {
                    Text(Privacy.text(account.displayName))
                        .font(DS.Font.body)
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(source(account))
                        .font(DS.Font.label)
                        .foregroundStyle(Palette.textSecondary)
                }
                Spacer(minLength: DS.Space.md)
                Button("Import") { actions.importAccount(account) }
                    .disabled(isImporting)
                    .accessibilityLabel("Import \(Privacy.text(account.displayName)) from \(account.sourceAppName)")
            }
        }
        if found.accounts.count > 1 {
            HStack {
                Spacer(minLength: 0)
                Button(isImporting ? "Importing…" : "Import all \(found.accounts.count)") { actions.importAccounts(found.accounts) }
                    .disabled(isImporting)
            }
        }
        if let notice = actions.notices[AccountActions.importKey] {
            InlineNoticeView(notice: notice) { actions.notices[AccountActions.importKey] = nil }
        }
    }

    private func source(_ account: DiscoveredConfiguredAccount) -> String {
        let provider = account.customProviderID.map {
            $0 == ProviderCatalog.openCodeGoProviderName ? ProviderCatalog.openCodeGoDisplayName : CustomProviderDefinition.defaultTitle(for: $0)
        } ?? account.serviceType.displayName
        return provider == account.sourceAppName ? provider : "\(provider), from \(account.sourceAppName)"
    }
}

extension View {
    /// Looks for logins now and whenever the connected accounts change.
    func searches(_ found: FoundAccounts, authManager: AuthManager, serverManager: ServerManager) -> some View {
        let search = { found.search(authManager: authManager, serverManager: serverManager) }
        return onAppear(perform: search)
            .onChange(of: authManager.serviceAccounts) { _ in search() }
            .onChange(of: serverManager.customProviderCredentials) { _ in search() }
            .onReceive(NotificationCenter.default.publisher(for: .authDirectoryChanged)) { _ in search() }
    }
}
