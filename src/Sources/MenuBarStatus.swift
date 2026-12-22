import AppKit

enum MenuBarStyle: String, CaseIterable, Identifiable {
    case icon, percent, percentAndReset
    var id: String { rawValue }

    var title: String {
        switch self {
        case .icon: return "Icon only"
        case .percent: return "Icon and percent used"
        case .percentAndReset: return "Icon, percent used and time to reset"
        }
    }
}

/// What the menu bar item says, worked out apart from the item itself so it can be tested and drawn offline.
struct MenuBarStatus: Equatable {
    /// Text beside the icon. Empty for icon only.
    var text: String
    /// The full sentence, for the tooltip and VoiceOver.
    var detail: String

    static func make(style: MenuBarStyle, accountID: String, rows: [AccountLimits], now: Date) -> MenuBarStatus {
        let chosen = accountID.isEmpty ? nil : rows.first { $0.id == accountID }
        // A chosen account that was removed falls back to the most urgent one.
        let row = chosen ?? rows.filter { $0.used != nil }.max { ($0.used ?? 0) < ($1.used ?? 0) }
        guard let row else { return MenuBarStatus(text: style == .icon ? "" : "–", detail: "VibeRouter") }
        let name = "\(row.account.type.displayName), \(AccountName.text(for: row.account, email: row.usage?.accountEmail))"
        guard let used = row.used else {
            return MenuBarStatus(text: style == .icon ? "" : "–", detail: "\(name): \(row.condition.spokenStatus.lowercased())")
        }
        let window = row.mostUrgent
        let percent = "\(Int(used.rounded()))%"
        var detail = "\(name): \(percent) used"
        if let window { detail += " of \(window.title())" }
        var text = style == .icon ? "" : percent
        if let resetsAt = window?.resetsAt, resetsAt > now {
            let left = shortCountdown(resetsAt.timeIntervalSince(now))
            detail += ", resets in \(left)"
            if style == .percentAndReset { text += " · \(left)" }
        }
        if case .stale = row.condition { detail += ". This number could not be renewed." }
        return MenuBarStatus(text: text, detail: detail)
    }

    /// Two units at most: "3d 4h", "2h 11m", "45m".
    static func shortCountdown(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int(seconds / 60))
        let (d, h, m) = (minutes / 1_440, minutes % 1_440 / 60, minutes % 60)
        if d > 0 { return h > 0 ? "\(d)d \(h)h" : "\(d)d" }
        if h > 0 { return m > 0 ? "\(h)h \(m)m" : "\(h)h" }
        return "\(m)m"
    }

    /// Applies the text and icon. The item's length is variable, so it is always as wide as this.
    func apply(to button: NSButton, icon: NSImage?) {
        button.image = icon
        // The menu bar's own text color is the only one readable over every wallpaper.
        button.attributedTitle = NSAttributedString(
            string: text.isEmpty ? "" : " " + text,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize(for: .small) + 1, weight: .medium),
                .foregroundColor: NSColor.labelColor,
            ]
        )
        button.imagePosition = text.isEmpty ? .imageOnly : .imageLeft
        button.toolTip = detail
        button.setAccessibilityLabel(detail)
    }
}
