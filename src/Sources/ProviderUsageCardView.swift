import AppKit
import SwiftUI

/// One provider: every account with what is used, what is left and when it resets, most urgent first.
struct ProviderUsageCardView: View {
    let serviceType: ServiceType
    /// Already sorted, see `AccountLimits.sorted`.
    let rows: [AccountLimits]
    let isProviderEnabled: Bool
    /// The provider's own service status. Nil when it publishes none.
    var statusLevel: ProviderStatusLevel? = nil
    /// Called after something that changes the numbers, so they are read again.
    var onChanged: () -> Void = {}

    @ObservedObject private var actions = AccountActions.shared
    @State private var openAccountID: String?
    @State private var showsAll = false

    private static let firstRows = 5

    private var visibleRows: [AccountLimits] { showsAll ? rows : Array(rows.prefix(Self.firstRows)) }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            header
            // Asked here too, because an empty banner would still leave a gap.
            if UsagePromotion.current(for: serviceType, at: rows.first?.now ?? Date()) != nil {
                UsagePromotionBanner(service: serviceType)
            }
            if let signIn = actions.signIns[serviceType.rawValue] {
                SignInProgress(type: serviceType, signIn: signIn)
            }
            if let notice = actions.notices[serviceType.rawValue] {
                InlineNoticeView(notice: notice) { actions.notices[serviceType.rawValue] = nil }
            }
            if isProviderEnabled {
                ForEach(visibleRows) { row in
                    AccountLimitRow(
                        row: row,
                        showsEveryLimit: rows.count == 1,
                        isOpen: openAccountID == row.id,
                        onToggle: { withAnimation(DS.Motion.expand) { openAccountID = openAccountID == row.id ? nil : row.id } },
                        onChanged: onChanged
                    )
                    if row.id != visibleRows.last?.id {
                        Rectangle().fill(Palette.hairline).frame(height: 1)
                    }
                }
                if rows.count > Self.firstRows {
                    Button(showsAll ? "Show fewer accounts" : "Show \(rows.count - Self.firstRows) more") {
                        withAnimation(DS.Motion.expand) { showsAll.toggle() }
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.labelStrong)
                    .foregroundStyle(Palette.accent)
                }
            } else {
                Text("Turned off in Settings")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
            }
        }
        .padding(MenuBarDesign.cardPadding)
        .cardSurface(tint: Palette.accent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(serviceType.displayName)
    }

    private var header: some View {
        HStack(spacing: DS.Space.md) {
            ProviderIcon(type: serviceType)
            Text(serviceType.displayName)
                .font(DS.Font.title)
                .foregroundStyle(Palette.text)
                .accessibilityAddTraits(.isHeader)
            if rows.count > 1 {
                Text("\(rows.count) accounts")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
            }
            Spacer(minLength: 0)
            // Working is the normal case and needs no word.
            if let statusLevel, statusLevel != .none, statusLevel != .unknown {
                Label(MenuBarDesign.statusDotHelp(statusLevel), systemImage: "exclamationmark.triangle.fill")
                    .font(DS.Font.labelStrong)
                    .foregroundStyle(MenuBarDesign.statusDotColor(statusLevel))
                    .lineLimit(1)
            }
        }
    }

    /// Side estimate for exact/credit providers; a range when the snapshot knows its low end.
    static func estimatedTokensPill(_ cost: ProviderCostSnapshot) -> (label: String, value: String)? {
        guard cost.volumeUnit != .estimatedTokens, cost.estimatedTokens30d > 0 else { return nil }
        let high = cost.estimatedTokens30d
        if let low = cost.estimatedTokensLowerBound30d, low < high {
            let range = "\(UsageNumberFormatter.tokens(max(0, low)))–\(UsageNumberFormatter.tokens(high)) est"
            return ("Est. tokens 30d (range)", range)
        }
        if cost.models.contains(where: { $0.volumeUnit == .estimatedTokens && $0.model.hasSuffix(LocalKiroCredits.cliEstimateSuffix) }) {
            return ("Est. tokens 30d", "up to \(UsageNumberFormatter.tokens(high)) (est.)")
        }
        return ("Est. tokens 30d", UsageNumberFormatter.volume(high, unit: .estimatedTokens))
    }
}

/// A provider's logo in its color. Falls back to a symbol where the app ships no logo.
struct ProviderIcon: View {
    let type: ServiceType
    var size: CGFloat = 18
    var isOn = true

    var body: some View {
        Group {
            if let icon = Self.image(for: type, size: size) {
                Image(nsImage: icon).resizable().renderingMode(.template)
            } else {
                Image(systemName: Self.symbol(for: type)).resizable().scaledToFit()
            }
        }
        .frame(width: size * DS.Font.scale, height: size * DS.Font.scale)
        .foregroundStyle(isOn ? MenuBarDesign.providerTint(for: type) : Palette.textMuted)
        .accessibilityHidden(true)
    }

    private static func image(for type: ServiceType, size: CGFloat) -> NSImage? {
        let name: String? = switch type {
        case .antigravity: "icon-antigravity.png"
        case .claude: "icon-claude.png"
        case .codex: "icon-codex.png"
        case .copilot: "icon-copilot.png"
        case .gemini: "icon-gemini.png"
        case .qwen: "icon-qwen.png"
        case .zai: "icon-zai.png"
        case .kiro: "icon-kiro.png"
        case .grok: "icon-grok.png"
        default: nil
        }
        return name.flatMap { IconCatalog.shared.image(named: $0, resizedTo: NSSize(width: size, height: size), template: true) }
    }

    private static func symbol(for type: ServiceType) -> String {
        switch type {
        case .kimi: return "moon.stars.fill"
        case .cursor: return "cursorarrow"
        case .codebuddy, .codebuddyCN: return "person.2.fill"
        case .gitlab: return "chevron.left.forwardslash.chevron.right"
        case .kilo: return "scalemass.fill"
        case .windsurf: return "wind"
        case .qoder: return "cube.transparent"
        case .trae: return "t.circle.fill"
        case .zed: return "z.square.fill"
        default: return "key.fill"
        }
    }
}

// MARK: - Account row

private struct AccountLimitRow: View {
    let row: AccountLimits
    /// A provider with one account has room for all its limits at once.
    let showsEveryLimit: Bool
    let isOpen: Bool
    let onToggle: () -> Void
    let onChanged: () -> Void

    @ObservedObject private var actions = AccountActions.shared
    @ObservedObject private var switcher = AccountSwitcher.shared
    @ObservedObject private var native = NativeSessionManager.shared
    @State private var isWaking = false
    @State private var isUsingReset = false
    @State private var asksAboutReset = false
    @State private var outcome: InlineNotice?

    private var account: AuthAccount { row.account }
    private var usage: ProviderUsageSnapshot? { row.usage }
    private var type: ServiceType { account.type }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            title
            content
            if let request = switcher.pending, request.account.id == account.id, switcher.suggestion?.account.id != account.id {
                SwitchConfirmation(request: request)
            }
            if isOpen, hasDetails { details }
            ForEach(Array([outcome, switcher.notices[account.id], actions.notices[account.id]].compactMap { $0 }.enumerated()), id: \.offset) {
                InlineNoticeView(notice: $0.element)
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: Name

    private var title: some View {
        HStack(spacing: DS.Space.sm) {
            statusMark
            Text(AccountName.text(for: account, email: usage?.accountEmail))
                .font(DS.Font.rowStrong)
                .foregroundStyle(account.isDisabled ? Palette.textMuted : Palette.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            if let plan {
                Text(plan)
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            // With numbers on show, the one in the header is enough.
            if usage?.isRefreshing == true, row.used == nil, !account.isDisabled {
                ProgressView().controlSize(.mini).accessibilityLabel("Updating")
            }
            if isInUse {
                Chip(text: "In use", systemImage: "checkmark", color: MenuBarDesign.success)
                    .help("\(type.displayName) on this Mac is signed in with this account")
            }
            if hasDetails {
                Button(action: onToggle) {
                    Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                        .font(DS.Font.labelStrong)
                        .foregroundStyle(Palette.textSecondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isOpen ? "Hide actions" : "Show actions\(showsEveryLimit ? "" : " and every limit")")
                .accessibilityLabel(isOpen ? "Hide details" : "Show details")
                .accessibilityValue(AccountName.text(for: account))
            }
        }
    }

    @ViewBuilder
    private var statusMark: some View {
        switch row.condition {
        case .needsSignIn, .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(DS.Font.label)
                .foregroundStyle(row.condition.dotColor(used: nil))
                .accessibilityLabel(row.condition.spokenStatus)
        default:
            Circle()
                .fill(row.condition.dotColor(used: row.used))
                .frame(width: 7, height: 7)
                .accessibilityElement()
                .accessibilityLabel(row.condition.spokenStatus)
        }
    }

    private var plan: String? {
        let label: String? = {
            if hasSeveralWorkspaces { return usage?.subAccounts.first { isActive($0) }?.title }
            if let label = usage?.planLabel, !label.isEmpty { return label }
            return usage?.planType.flatMap { ChatGPTPlanFormatter.displayName(for: $0) } ?? account.planLabel
        }()
        guard let label, !label.isEmpty, !AccountName.text(for: account).contains(label) else { return nil }
        return label
    }

    // MARK: Limits

    @ViewBuilder
    private var content: some View {
        switch row.condition {
        case .needsSignIn(let reason):
            VStack(alignment: .leading, spacing: DS.Space.md) {
                Text(reason)
                    .font(DS.Font.label)
                    .foregroundStyle(MenuBarDesign.warning)
                    .fixedSize(horizontal: false, vertical: true)
                if actions.signIns[type.rawValue] == nil {
                    Button("Sign in again") { actions.signInAgain(account) }
                        .buttonStyle(ProminentActionButtonStyle())
                }
            }
        case .off:
            note("Turned off in Settings")
        case .loading:
            note("Reading limits")
        case .failed(let message):
            note(message)
        case .noLimits:
            note("Signed in. \(type.displayName) does not say how much is left.")
        case .ok, .stale:
            VStack(alignment: .leading, spacing: DS.Space.md) {
                if showsEveryLimit || (isOpen && limitCount > 1) {
                    everyLimit
                } else if let window = row.mostUrgent {
                    limit(window, title: window.title())
                }
                if case .stale = row.condition {
                    Label(staleText, systemImage: "clock.arrow.circlepath")
                        .font(DS.Font.label)
                        .foregroundStyle(MenuBarDesign.warning)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let problem = usage?.lastError {
                    // Some of the limits came through and some did not.
                    note(problem)
                }
            }
        }
    }

    private var staleText: String {
        let updatedAt: Date? = usage?.updatedAt
        return "Could not update. These numbers are from \(updatedAt.map { Freshness.age($0, now: row.now) } ?? "earlier")."
    }

    private func note(_ text: String) -> some View {
        Text(Privacy.text(text))
            .font(DS.Font.label)
            .foregroundStyle(Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func limit(_ window: RateWindow, title: String) -> some View {
        UsageQuotaRow(window: window, title: title, now: row.now, isStale: row.isStale,
                      runsOutAt: row.isStale ? nil : UsageForecast.runsOutAt(accountID: account.id, window: window))
    }

    @ViewBuilder
    private var everyLimit: some View {
        if let subs = usage?.subAccounts, !subs.isEmpty {
            ForEach(subs) { sub in
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    HStack(spacing: DS.Space.sm) {
                        Text(sub.title).font(DS.Font.labelStrong).foregroundStyle(Palette.text)
                        if let subtitle = sub.subtitle, !subtitle.isEmpty {
                            Text(Privacy.text(subtitle)).font(DS.Font.label).foregroundStyle(Palette.textSecondary)
                        }
                    }
                    ForEach(Array(sub.windows.enumerated()), id: \.offset) { limit($1, title: $1.title(position: $0)) }
                    if sub.windows.isEmpty { note(sub.errorMessage ?? "No limits reported") }
                    if hasSeveralWorkspaces { workspaceButton(sub) }
                }
            }
        } else {
            ForEach(Array((usage?.windows ?? []).enumerated()), id: \.offset) { limit($1, title: $1.title(position: $0)) }
        }
    }

    // MARK: Details

    private var limitCount: Int { (usage?.windows.count ?? 0) + (usage?.subAccounts.flatMap(\.windows).count ?? 0) }

    private var works: Bool {
        switch row.condition {
        case .ok, .stale, .noLimits: return true
        default: return false
        }
    }

    private var hasDetails: Bool {
        works && ((!showsEveryLimit && limitCount > 1) || canSwitch || canWake || savedResets != nil)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            if let resets = savedResets { resetControls(resets) }
            if canSwitch, switcher.pending?.account.id != account.id {
                Button(switcher.switching?.account.id == account.id ? "Switching…" : "Switch to this account") { switcher.request(account) }
                    .buttonStyle(SoftActionButtonStyle(fullWidth: true))
                    .disabled(switcher.switching != nil)
                    .help(type == .kiro ? "New Kiro CLI sessions on this Mac will use this account" : "\(type.displayName) on this Mac will use this account")
            }
            if canWake {
                Button(isWaking ? "Starting…" : "Start the 5-hour limit now") { Task { await wake() } }
                    .buttonStyle(SoftActionButtonStyle(fullWidth: true))
                    .disabled(isWaking)
                    .help("Sends one very short request, so the 5 hours start counting now and end sooner")
            }
        }
    }

    // MARK: Switching

    private var hasSeveralWorkspaces: Bool { type == .codex && (usage?.subAccounts.count ?? 0) >= 2 }

    private var isInUse: Bool { native.isCurrent(account) }

    private var canSwitch: Bool {
        native.supportsSwitching(type) && works && !isInUse && !hasSeveralWorkspaces
    }

    private func isActive(_ sub: ProviderUsageSubAccount) -> Bool {
        native.isCurrentSubscription(account, chatGPTAccountID: sub.id)
    }

    @ViewBuilder
    private func workspaceButton(_ sub: ProviderUsageSubAccount) -> some View {
        if isActive(sub) {
            Chip(text: "In use", systemImage: "checkmark", color: MenuBarDesign.success)
        } else {
            Button(switcher.switching?.workspaceID == sub.id ? "Switching…" : "Switch to \(sub.title)") {
                switcher.request(account, workspaceID: sub.id, workspaceName: sub.title)
            }
            .buttonStyle(SoftActionButtonStyle(fullWidth: true))
            .disabled(switcher.switching != nil)
        }
    }

    // MARK: Starting the 5-hour limit

    private var canWake: Bool {
        // Once the 5 hours count, there is nothing left to start.
        let isCounting = usage?.windows.contains {
            ($0.windowMinutes ?? .max) <= 300 && ($0.resetsAt ?? .distantPast) > row.now && ($0.used(at: row.now) ?? 0) > 0
        } ?? false
        return works && !isCounting && QuotaWakeService.shouldShowWake(for: type, usage: usage)
    }

    @MainActor
    private func wake() async {
        isWaking = true
        outcome = nil
        let account = account
        let result = await Task.detached(priority: .userInitiated) { await QuotaWakeService.wake(account: account, proxyPort: 8317) }.value
        isWaking = false
        switch result {
        case .success(let message):
            outcome = InlineNotice(text: message)
            onChanged()
        case .failure(let message):
            outcome = InlineNotice(text: message, isError: true)
        }
    }

    // MARK: Saved resets

    private var savedResets: RateLimitResetBank? {
        guard let resets = usage?.rateLimitResets, resets.availableCount > 0 || resets.surfaceOnly else { return nil }
        return resets
    }

    @ViewBuilder
    private func resetControls(_ resets: RateLimitResetBank) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            if resets.surfaceOnly {
                Text("You have a free reset. It can only be used on claude.ai.")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open claude.ai") { NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/usage")!) }
                    .buttonStyle(SoftActionButtonStyle(fullWidth: true))
            } else if asksAboutReset {
                Text(resets.canRedeem
                    ? "Use 1 of your \(resets.availableCount) saved reset\(resets.availableCount == 1 ? "" : "s")? Your limits are empty again right away."
                    : "This reset is meant for when you reach a limit. Try it anyway?")
                    .font(DS.Font.labelStrong)
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: DS.Space.md) {
                    Spacer(minLength: 0)
                    Button("Cancel") { asksAboutReset = false }.buttonStyle(SoftActionButtonStyle())
                    Button("Use reset") {
                        asksAboutReset = false
                        Task { await useReset() }
                    }
                    .buttonStyle(ProminentActionButtonStyle())
                }
            } else {
                Button(isUsingReset ? "Using a reset…" : "Use a saved reset (\(resets.availableCount) left)") { asksAboutReset = true }
                    .buttonStyle(SoftActionButtonStyle(fullWidth: true))
                    .disabled(isUsingReset)
                if let expires = resets.nextExpiresAt {
                    Text("Use it before \(DateText.moment(expires, now: row.now))")
                        .font(DS.Font.label)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
        }
    }

    @MainActor
    private func useReset() async {
        isUsingReset = true
        outcome = nil
        let account = account
        let result = await Task.detached(priority: .userInitiated) { await RateLimitResetService.redeem(account: account) }.value
        isUsingReset = false
        switch result {
        case .success(let message):
            outcome = InlineNotice(text: message)
            onChanged()
        case .failure(let message):
            outcome = InlineNotice(text: message, isError: true)
        }
    }
}

// MARK: - A sign-in that is waiting

/// Shown wherever a sign-in was started, with the way out always visible.
struct SignInProgress: View {
    let type: ServiceType
    let signIn: AccountActions.SignIn
    @ObservedObject private var actions = AccountActions.shared

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            HStack(spacing: DS.Space.md) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(text)
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if signIn.canCancel {
                    Button("Cancel") { actions.cancelSignIn(type) }
                        .buttonStyle(SoftActionButtonStyle())
                        .accessibilityLabel("Cancel signing in to \(type.displayName)")
                }
            }
            if let link = signIn.link {
                HStack(spacing: DS.Space.md) {
                    Button("Copy link again") { AccountActions.copy(link) }.buttonStyle(SoftActionButtonStyle())
                    Button("Paste address…") { OAuthCallbackPaste.prompt(authLink: link) }
                        .buttonStyle(SoftActionButtonStyle())
                        .help("Signed in on another computer? Paste the address its browser ended on")
                }
            }
        }
        .padding(DS.Space.md)
        .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var text: String {
        guard signIn.canCancel else { return "Looking for a \(type.displayName) sign-in on this Mac" }
        return signIn.link == nil ? "Finish signing in to \(type.displayName) in your browser" : "Link copied. Open it in any browser and finish signing in to \(type.displayName)"
    }
}
