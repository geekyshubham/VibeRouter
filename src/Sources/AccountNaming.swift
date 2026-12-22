import SwiftUI

/// Hides email addresses in anything shown on screen while the user has asked for that.
enum Privacy {
    static func text(_ text: String, hidden: Bool = AppSettings.shared.hideEmails) -> String {
        guard hidden, text.contains("@") else { return text }
        return email.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1•••@$2•••"
        )
    }

    // The first two characters stay, so two accounts can still be told apart.
    private static let email = try! NSRegularExpression(
        pattern: #"([A-Za-z0-9._%+-]{1,2})[A-Za-z0-9._%+-]*@([A-Za-z0-9])[A-Za-z0-9.-]*\.[A-Za-z]{2,}"#
    )
}

/// The one name an account has everywhere in the app: the user's nickname, else its email or login.
enum AccountName {
    static func text(for account: AuthAccount, email: String? = nil, settings: AppSettings = .shared) -> String {
        if let nickname = settings.accountNicknames[account.id], !nickname.isEmpty { return nickname }
        // A usage reply can carry another account's email, so the login file's own name wins.
        // Kiro files have no email of their own.
        let fromFile = account.baseDisplayName
        let isFallback = fromFile == account.id || (account.type == .kiro && (account.email ?? "").isEmpty)
        let name = isFallback ? (email.flatMap { $0.isEmpty ? nil : $0 } ?? fromFile) : fromFile
        return Privacy.text(name, hidden: settings.hideEmails)
    }

    static func setNickname(_ nickname: String, for account: AuthAccount, settings: AppSettings = .shared) {
        let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.accountNicknames[account.id] = trimmed.isEmpty ? nil : trimmed
    }
}

/// Provider names for places that only have a usage ID, matching `ServiceType.displayName`.
enum UsageProviderNaming {
    static func displayName(forProviderID providerID: String) -> String {
        let id = providerID.lowercased()
        if id == "opencode" { return "OpenCode" }
        return serviceType(for: id)?.displayName ?? providerID.capitalized
    }

    static func tint(forProviderID providerID: String) -> Color {
        if providerID.lowercased() == "opencode" { return MenuBarDesign.openCodeTint }
        return serviceType(for: providerID).map(MenuBarDesign.providerTint) ?? Palette.accent
    }

    static func serviceType(for providerID: String) -> ServiceType? {
        let id = providerID.lowercased()
        if id == "z.ai" { return .zai }
        return ServiceType.allCases.first { $0.usageProviderID == id || $0.rawValue == id }
    }
}
