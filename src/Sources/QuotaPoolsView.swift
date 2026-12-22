import Charts
import SwiftUI

/// All of one provider's accounts taken together, for its short limits (hours) or its long ones (days).
struct LimitPool: Equatable {
    struct Share: Equatable {
        let account: QuotaPoolAccount
        let title: String
    }

    let shares: [Share]
    let isShort: Bool

    var accounts: [QuotaPoolAccount] { shares.map(\.account) }
    /// 0...100, the average over the accounts, so it reads like the numbers in Overview.
    var percentLeft: Double { shares.isEmpty ? 0 : accounts.reduce(0) { $0 + $1.remaining } / Double(shares.count) }

    var title: String {
        let titles = Set(shares.map(\.title))
        if titles.count == 1, let only = titles.first { return only }
        return isShort ? "Limits that reset within a day" : "Weekly and longer limits"
    }

    /// The next moment an account gets something back, and how much of the whole that is.
    func nextReset(now: Date) -> (at: Date, gain: Double)? {
        guard let first = accounts.compactMap(\.resetsAt).filter({ $0 > now }).min() else { return nil }
        // Resets within a minute of each other are one event to the reader.
        let back = accounts.filter { $0.resetsAt.map { abs($0.timeIntervalSince(first)) < 60 } ?? false }
        return (first, back.reduce(0) { $0 + 100 - $1.remaining } / Double(accounts.count))
    }

    /// Nil when no account reports a limit of this length.
    static func make(_ rows: [AccountLimits], short: Bool) -> LimitPool? {
        let shares = rows.compactMap { row -> Share? in
            guard let window = window(of: row, short: short) else { return nil }
            return Share(
                account: QuotaPoolAccount(remaining: 100 - window.used(at: row.now), resetsAt: window.resetsAt,
                                          periodMinutes: window.windowMinutes ?? 10_080),
                title: window.title()
            )
        }
        return shares.isEmpty ? nil : LimitPool(shares: shares, isShort: short)
    }

    /// The fullest limit of that length: the same one Overview puts first.
    private static func window(of row: AccountLimits, short: Bool) -> RateWindow? {
        guard row.used != nil, let usage = row.usage else { return nil }
        let fits = { (window: RateWindow) in (window.windowMinutes.map { $0 <= 1_440 } ?? false) == short }
        if let urgent = row.mostUrgent, fits(urgent) { return urgent }
        return (usage.windows + usage.subAccounts.flatMap(\.windows)).filter { fits($0) && !$0.isArgonPool }
            .max { $0.used(at: row.now) < $1.used(at: row.now) }
    }
}

extension LimitPool {
    static let paceHours: Double = 6

    static func outlookText(burn: Double?, emptyAt: Date?, days: Int, accounts: Int, now: Date) -> String {
        guard let burn else { return "The forecast starts after about 10 minutes of readings." }
        if burn <= 0 { return "Nothing was used in the last \(Int(paceHours)) hours." }
        let pace = "At the pace of the last \(Int(paceHours)) hours, "
        guard let emptyAt else { return pace + "this lasts at least \(days) days." }
        let what = accounts == 1 ? "this runs out" : accounts == 2 ? "both accounts run out" : "all \(accounts) accounts run out"
        return pace + what + " about \(DateText.moment(emptyAt, now: now))."
    }
}

/// The Forecast tab: what is left over all accounts of a provider, and whether it lasts.
struct QuotaPoolsView: View {
    let groups: [(type: ServiceType, rows: [AccountLimits])]
    @ObservedObject private var history = QuotaHistoryStore.shared
    var compact: Bool = false

    var body: some View {
        let cards = groups.filter { $0.rows.contains { $0.used != nil } }
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            if cards.isEmpty {
                Text(groups.contains { $0.rows.contains { $0.condition == .loading } }
                     ? "Reading limits from your accounts"
                     : "A forecast appears here once a connected account reports its limits.")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DS.Space.lg)
                    .cardSurface(tint: Palette.accent)
            }
            ForEach(cards, id: \.type) { group in
                ForecastCard(
                    type: group.type, rows: group.rows,
                    samples: group.rows.compactMap(\.usage?.providerID).first.flatMap { history.samples[$0] } ?? [],
                    compact: compact
                )
            }
        }
    }
}

private struct ForecastCard: View {
    let type: ServiceType
    let rows: [AccountLimits]
    let samples: [QuotaPoolSample]
    let compact: Bool

    private var now: Date { rows.first?.now ?? Date() }

    var body: some View {
        let short = LimitPool.make(rows, short: true)
        let long = LimitPool.make(rows, short: false)
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            HStack(spacing: DS.Space.md) {
                ProviderIcon(type: type)
                Text(type.displayName)
                    .font(DS.Font.title)
                    .foregroundStyle(Palette.text)
                    .accessibilityAddTraits(.isHeader)
                let counted = rows.filter { $0.used != nil }.count
                if counted > 1 {
                    Text("\(counted) accounts together")
                        .font(DS.Font.label)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            if let short { summary(short) }
            if let long {
                summary(long)
                outlook(long)
            }
            if let missing {
                Text(missing)
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(DS.Space.lg)
        .cardSurface(tint: Palette.accent)
        .accessibilityElement(children: .contain)
    }

    private func summary(_ pool: LimitPool) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(pool.title)
                    .font(DS.Font.row)
                    .foregroundStyle(Palette.textSecondary)
                Spacer(minLength: DS.Space.md)
                Text("\(100 - Int(pool.percentLeft.rounded()))% used · \(Int(pool.percentLeft.rounded()))% left")
                    .font(DS.Font.rowStrong.monospacedDigit())
                    .foregroundStyle(Palette.text)
            }
            UsageProgressBarView(percent: 100 - pool.percentLeft, tint: MenuBarDesign.usageTint(remainingPercent: pool.percentLeft))
            if let reset = pool.nextReset(now: now) {
                Text(DateText.reset(reset.at, now: now) + (pool.accounts.count > 1 && reset.gain >= 1 ? " · then \(Int(min(100, pool.percentLeft + reset.gain).rounded()))% left" : ""))
                    .font(DS.Font.meta)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Pace

    @ViewBuilder
    private func outlook(_ pool: LimitPool) -> some View {
        let burn = QuotaPoolMath.burnPerHour(samples, over: LimitPool.paceHours, now: now)
        let horizon: TimeInterval = (compact ? 3 : 7) * 86_400
        let projection = QuotaPoolMath.project(pool.accounts, burnPerHour: burn ?? 0, now: now, horizon: horizon)
        let sentence = LimitPool.outlookText(burn: burn, emptyAt: projection.poolEmptyAt, days: compact ? 3 : 7, accounts: pool.accounts.count, now: now)
        Text(sentence)
            .font(DS.Font.label)
            .foregroundStyle(projection.poolEmptyAt == nil ? Palette.textSecondary : MenuBarDesign.warning)
            .fixedSize(horizontal: false, vertical: true)
        // Without a pace there is nothing to draw but a flat line.
        if let burn, burn > 0 {
            chart(pool, projection: projection, horizon: horizon)
                .frame(height: (compact ? 120 : 180) * DS.Font.scale)
                // The "Now" label is drawn above the chart's own frame.
                .padding(.top, DS.Space.lg)
            HStack(spacing: DS.Space.lg) {
                legend("So far", dashed: false)
                legend("At this pace", dashed: true)
            }
            .accessibilityHidden(true)
        }
    }

    private var missing: String? {
        let signIn = rows.filter { if case .needsSignIn = $0.condition { return true }; return false }.count
        guard signIn > 0 else { return nil }
        return signIn == 1 ? "Not counted: 1 account that needs you to sign in again." : "Not counted: \(signIn) accounts that need you to sign in again."
    }

    // MARK: - Chart

    private struct Point: Identifiable {
        let id: Int
        let at: Date
        let left: Double
    }

    private func points(_ values: [(Date, Double)]) -> [Point] {
        values.enumerated().map { Point(id: $0.offset, at: $0.element.0, left: $0.element.1) }
    }

    private func chart(_ pool: LimitPool, projection: QuotaProjection, horizon: TimeInterval) -> some View {
        // Start at the oldest reading in range, so a fresh install is not days of blank axis.
        let earliest = now.addingTimeInterval(-(compact ? 1 : 3) * 86_400)
        let start = min(samples.map(\.at).filter { $0 >= earliest }.min() ?? now, now.addingTimeInterval(-6 * 3600))
        let count = Double(pool.accounts.count)
        let tint = MenuBarDesign.providerTint(for: type)
        let past = points(samples.filter { $0.at >= start && $0.at <= now && $0.capacity > 0 }.map { ($0.at, $0.remaining / $0.capacity * 100) }
                          + [(now, pool.percentLeft)])
        let ahead = points(projection.points.map { ($0.at, $0.remaining / count) })

        return Chart {
            ForEach(past) { point in
                LineMark(x: .value("Time", point.at), y: .value("Left", point.left), series: .value("Series", "So far"))
                    .foregroundStyle(tint)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
            }
            ForEach(ahead) { point in
                LineMark(x: .value("Time", point.at), y: .value("Left", point.left), series: .value("Series", "At this pace"))
                    .foregroundStyle(tint)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
            RuleMark(x: .value("Now", now))
                .foregroundStyle(Palette.textMuted)
                .lineStyle(StrokeStyle(lineWidth: 1))
                .annotation(position: .top, spacing: 2) {
                    Text("Now").font(DS.Font.label).foregroundStyle(Palette.textSecondary)
                }
            if let empty = projection.poolEmptyAt {
                PointMark(x: .value("Time", empty), y: .value("Left", 0))
                    .foregroundStyle(MenuBarDesign.warning)
                    .symbolSize(30)
            }
        }
        .chartXScale(domain: start...now.addingTimeInterval(horizon))
        .chartYScale(domain: 0...100)
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, 50, 100]) { value in
                AxisGridLine().foregroundStyle(Palette.chartGrid)
                AxisValueLabel {
                    if let v = value.as(Double.self) {
                        Text("\(Int(v))%").font(DS.Font.meta).foregroundStyle(Palette.textSecondary)
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .day)) { value in
                AxisGridLine().foregroundStyle(Palette.chartGrid)
                AxisValueLabel(centered: false) {
                    if let day = value.as(Date.self) {
                        Text(day, format: .dateTime.weekday(.abbreviated)).font(DS.Font.label).foregroundStyle(Palette.textSecondary)
                    }
                }
            }
        }
        .accessibilityLabel("\(type.displayName), percent left over time")
    }

    private func legend(_ title: String, dashed: Bool) -> some View {
        HStack(spacing: DS.Space.sm) {
            Path { path in
                path.move(to: CGPoint(x: 0, y: 1))
                path.addLine(to: CGPoint(x: 16, y: 1))
            }
            .stroke(MenuBarDesign.providerTint(for: type), style: StrokeStyle(lineWidth: 2, dash: dashed ? [4, 3] : []))
            .frame(width: 16, height: 2)
            Text(title)
                .font(DS.Font.label)
                .foregroundStyle(Palette.textSecondary)
        }
    }
}
