import AppKit
import SwiftUI

/// The only way the interface switches an account. Every Switch button, including the one on a
/// suggestion or a notification, goes through `request`, so none can skip the confirmation.
@MainActor
final class AccountSwitcher: ObservableObject {
    static let shared = AccountSwitcher()

    struct Request: Equatable, Identifiable {
        let account: AuthAccount
        /// The ChatGPT workspace, for logins that own several.
        var workspaceID: String?
        var workspaceName: String?
        var closes: String?
        var id: String { account.id + "|" + (workspaceID ?? "") }
    }

    struct Suggestion: Equatable {
        let account: AuthAccount
        let reason: String
    }

    @Published private(set) var pending: Request?
    @Published private(set) var switching: Request?
    @Published private(set) var suggestion: Suggestion?
    @Published var notices: [String: InlineNotice] = [:]
    var onSwitched: (ServiceType) -> Void = { _ in }

    /// Suggestions the user turned down, so the next refresh does not bring them straight back.
    private var turnedDown: [String: Date] = [:]
    private static let quietTime: TimeInterval = 5 * 3600

    typealias Performer = (Request) async -> NativeSwitchOutcome
    private let impact: (AuthAccount) -> String?
    private let perform: Performer
    private let asksFirst: () -> Bool

    init(
        impact: @escaping (AuthAccount) -> String? = { NativeSessionManager.shared.switchImpact(for: $0).summary },
        asksFirst: @escaping () -> Bool = { AppSettings.shared.confirmBeforeSwitch },
        perform: @escaping Performer = { request in
            await NativeSessionManager.shared.switchTo(
                request.account, chatGPTAccountID: request.workspaceID, subscriptionLabel: request.workspaceName,
                restartApp: AppSettings.shared.restartAppOnSwitch
            )
        }
    ) {
        self.impact = impact
        self.asksFirst = asksFirst
        self.perform = perform
    }

    /// Shows the confirmation, or switches at once when the user turned questions off and nothing closes.
    func request(_ account: AuthAccount, workspaceID: String? = nil, workspaceName: String? = nil) {
        guard switching == nil else { return }
        let request = Request(account: account, workspaceID: workspaceID, workspaceName: workspaceName, closes: impact(account))
        notices[account.id] = nil
        if asksFirst() || request.closes != nil {
            pending = request
        } else {
            confirm(request)
        }
    }

    func cancel() { pending = nil }

    func confirm(_ request: Request) {
        guard switching == nil else { return }
        pending = nil
        switching = request
        Task {
            let outcome = await perform(request)
            switching = nil
            switch outcome {
            case .switched(let message):
                notices[request.account.id] = InlineNotice(text: message)
                if suggestion?.account.type == request.account.type { suggestion = nil }
                onSwitched(request.account.type)
            case .failure(let message):
                notices[request.account.id] = InlineNotice(text: message, isError: true)
            }
        }
    }

    // MARK: - Suggestions

    /// True when this is news, so the caller can also send a notification.
    @discardableResult
    func suggest(_ account: AuthAccount, reason: String, now: Date = Date()) -> Bool {
        if let since = turnedDown[account.id], now.timeIntervalSince(since) < Self.quietTime { return false }
        let isNew = suggestion?.account.id != account.id
        suggestion = Suggestion(account: account, reason: reason)
        return isNew
    }

    func acceptSuggestion() {
        guard let suggestion else { return }
        request(suggestion.account)
    }

    func turnDownSuggestion(now: Date = Date()) {
        guard let suggestion else { return }
        turnedDown[suggestion.account.id] = now
        self.suggestion = nil
        if pending?.account.id == suggestion.account.id { pending = nil }
    }
}

/// The confirmation for one account, shown in place of its Switch button.
struct SwitchConfirmation: View {
    let request: AccountSwitcher.Request
    @ObservedObject var switcher: AccountSwitcher = .shared

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            Text("Use \(request.workspaceName ?? AccountName.text(for: request.account)) in \(request.account.type.displayName) on this Mac?")
                .font(DS.Font.labelStrong)
                .foregroundStyle(Palette.text)
                .fixedSize(horizontal: false, vertical: true)
            if let closes = request.closes {
                Label(closes, systemImage: "exclamationmark.triangle.fill")
                    .font(DS.Font.label)
                    .foregroundStyle(MenuBarDesign.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: DS.Space.md) {
                Spacer(minLength: 0)
                Button("Cancel") { switcher.cancel() }
                    .buttonStyle(SoftActionButtonStyle())
                Button("Switch") { switcher.confirm(request) }
                    .buttonStyle(ProminentActionButtonStyle())
            }
        }
        .padding(DS.Space.md)
        .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// "Antigravity: another account has room", with Switch and Not now.
struct SwitchSuggestionCard: View {
    @ObservedObject var switcher: AccountSwitcher = .shared

    var body: some View {
        if let suggestion = switcher.suggestion {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                Text("\(suggestion.account.type.displayName): \(AccountName.text(for: suggestion.account)) has room")
                    .font(DS.Font.rowStrong)
                    .foregroundStyle(Palette.text)
                Text(Privacy.text(suggestion.reason))
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let pending = switcher.pending, pending.account.id == suggestion.account.id {
                    SwitchConfirmation(request: pending)
                } else {
                    HStack(spacing: DS.Space.md) {
                        Spacer(minLength: 0)
                        Button("Not now") { switcher.turnDownSuggestion() }
                            .buttonStyle(SoftActionButtonStyle())
                        Button(switcher.switching == nil ? "Switch" : "Switching…") { switcher.acceptSuggestion() }
                            .buttonStyle(ProminentActionButtonStyle())
                            .disabled(switcher.switching != nil)
                    }
                }
            }
            .padding(MenuBarDesign.cardPadding)
            .cardSurface(tint: MenuBarDesign.warning)
        }
    }
}
