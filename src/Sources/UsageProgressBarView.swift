import SwiftUI

/// One limit: how much is used and left, when it resets, and when it runs out at this pace.
struct UsageQuotaRow: View {
    let window: RateWindow
    let title: String
    var now: Date = Date()
    /// Numbers that could not be renewed keep their values but lose their color.
    var isStale = false
    var runsOutAt: Date? = nil

    private var used: Double { window.used(at: now) }

    /// Only news when it comes before the reset.
    private var runsOut: String? {
        guard let runsOutAt, runsOutAt > now, used < 100, window.resetsAt.map({ runsOutAt < $0 }) ?? true else { return nil }
        return "Runs out about \(DateText.moment(runsOutAt, now: now)) at this pace"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(DS.Font.row)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: DS.Space.md)
                Text(window.amountText(now: now))
                    .font(DS.Font.rowStrong.monospacedDigit())
                    .foregroundStyle(Palette.text)
                    .multilineTextAlignment(.trailing)
            }
            UsageProgressBarView(
                percent: used,
                tint: isStale ? Palette.barNeutral : MenuBarDesign.usageTint(remainingPercent: 100 - used)
            )
            if let reset = window.resetText(now: now) {
                Text(reset)
                    .font(DS.Font.meta)
                    .foregroundStyle(Palette.textSecondary)
            }
            if let runsOut {
                Text(runsOut)
                    .font(DS.Font.meta)
                    .foregroundStyle(MenuBarDesign.warning)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, window.amountText(now: now), window.resetText(now: now), runsOut].compactMap { $0 }.joined(separator: ", "))
    }
}

struct UsageProgressBarView: View {
    let percent: Double
    let tint: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var clamped: Double {
        min(100, max(0, percent))
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Palette.surfaceSunken)
                Capsule()
                    .fill(tint)
                    .frame(width: max(0, proxy.size.width * clamped / 100))
                    .animation(reduceMotion ? nil : DS.Motion.spring, value: clamped)
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}
