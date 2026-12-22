import SwiftUI

/// A provider's published "2x usage" offer. Add an entry to `all` when one is announced.
struct UsagePromotion: Equatable {
    enum Phase: Equatable { case upcoming, active, ended }

    let service: ServiceType
    let multiplier: Int
    let start: Date
    let end: Date
    /// Last moment to use the one-time limit reset that comes with the offer, if any.
    let resetDeadline: Date?
    /// Who and what the offer covers, for the tooltip.
    let details: String

    static let all: [UsagePromotion] = [
        // https://support.claude.com/en/articles/19096155-holiday-2026-usage-promotion
        // Dec 21 11:00 PT to Jan 3 16:00 PT; reset by Dec 24 23:59 PT. All hours, not off-peak only.
        UsagePromotion(
            service: .claude,
            multiplier: 2,
            start: utc("2026-12-21T19:00:00Z"),
            end: utc("2027-01-04T00:00:00Z"),
            resetDeadline: utc("2026-12-25T07:59:00Z"),
            details: "Claude holiday offer: usage counts half toward the 5-hour and weekly limits, at all hours. "
                + "For Pro, Max, Ultra, Team and seat-based Enterprise accounts created before Dec 21, 2026, 10am PT. "
                + "Fable is included on Max, Ultra and premium seats only. API use and usage credits are not covered."
        ),
    ]

    /// The offer to show for a provider: running, else next, else one that ended in the past week.
    static func current(for service: ServiceType, at now: Date = Date(), in offers: [UsagePromotion] = all) -> UsagePromotion? {
        let mine = offers.filter { $0.service == service }
        return mine.first { $0.phase(at: now) == .active }
            ?? mine.filter { $0.phase(at: now) == .upcoming }.min { $0.start < $1.start }
            ?? mine.filter { $0.phase(at: now) == .ended && now.timeIntervalSince($0.end) < 7 * 86_400 }.max { $0.end < $1.end }
    }

    /// The end is exclusive: usage counts at its usual rate from that moment.
    func phase(at now: Date) -> Phase {
        now < start ? .upcoming : now < end ? .active : .ended
    }

    func headline(at now: Date) -> String {
        switch phase(at: now) {
        case .upcoming: return "\(multiplier)x usage starts in \(Self.span(from: now, to: start))"
        case .active: return "\(multiplier)x usage is on · \(Self.span(from: now, to: end)) left"
        case .ended: return "Normal usage · \(multiplier)x offer ended"
        }
    }

    func window(in zone: TimeZone = .current, locale: Locale = .current) -> String {
        "\(Self.stamp(start, zone, locale)) – \(Self.stamp(end, zone, locale)), all day"
    }

    /// Nil once the reset can no longer be used, or before the offer starts.
    func resetNote(at now: Date, in zone: TimeZone = .current, locale: Locale = .current) -> String? {
        guard let resetDeadline, phase(at: now) == .active, now < resetDeadline else { return nil }
        return "Free limit reset: use by \(Self.stamp(resetDeadline, zone, locale))"
    }

    private static func stamp(_ date: Date, _ zone: TimeZone, _ locale: Locale) -> String {
        var style = Date.FormatStyle(locale: locale, timeZone: zone)
        style = style.month(.abbreviated).day().hour().minute()
        return date.formatted(style)
    }

    private static func span(from: Date, to: Date) -> String {
        let minutes = max(1, Int(to.timeIntervalSince(from) / 60))
        let (days, hours) = (minutes / 1440, minutes % 1440 / 60)
        if days > 0 { return hours > 0 ? "\(days)d \(hours)h" : "\(days)d" }
        return hours > 0 ? "\(hours)h \(minutes % 60)m" : "\(minutes)m"
    }

    private static func utc(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
}

/// Says whether a provider's usage is doubled right now, and when that starts or stops.
struct UsagePromotionBanner: View {
    let service: ServiceType

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            if let offer = UsagePromotion.current(for: service, at: context.date) {
                HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
                    Image(systemName: offer.phase(at: context.date) == .active ? "bolt.fill" : "clock")
                        .foregroundStyle(Palette.textSecondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(offer.headline(at: context.date))
                            .font(DS.Font.labelStrong)
                            .foregroundStyle(Palette.text)
                        if let detail = Self.detail(offer, now: context.date) {
                            Text(detail)
                                .foregroundStyle(Palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .font(DS.Font.label)
                .padding(.horizontal, DS.Space.md)
                .padding(.vertical, DS.Space.sm)
                .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: 6))
                .help(offer.details)
                .accessibilityElement(children: .combine)
            }
        }
    }

    static func detail(_ offer: UsagePromotion, now: Date) -> String? {
        switch offer.phase(at: now) {
        case .upcoming: return "From \(DateText.moment(offer.start, now: now)) until \(DateText.moment(offer.end, now: now))"
        case .active:
            let end = "Until \(DateText.moment(offer.end, now: now))"
            guard let deadline = offer.resetDeadline, now < deadline else { return end }
            return end + ". Your free limit reset must be used by \(DateText.moment(deadline, now: now))."
        case .ended: return nil
        }
    }
}
