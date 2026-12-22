import SwiftUI

/// "What did I use on this date": that day's totals and models, and a CSV of any range.
///
/// Reads only the persisted day store via `UsageStore`, so switching dates is a
/// dictionary lookup rather than a filesystem scan.
struct UsageByDateView: View {
    @ObservedObject var usageStore: UsageStore
    @ObservedObject private var settings = AppSettings.shared
    /// Compact trims the model list for the narrow menu bar panel.
    var compact: Bool = false

    @State private var notice: InlineNotice?

    private var summary: DailyUsageSummary { usageStore.dailySummary }

    /// Days before the first recorded one hold no data by definition, so they are not offered.
    private var dateRange: ClosedRange<Date> {
        let today = Calendar.current.startOfDay(for: Date())
        guard let earliest = usageStore.earliestDayWithUsage?.date(), earliest < today else { return today...today }
        return earliest...today
    }

    private var today: UsageDayKey { UsageDayKey(date: Date()) }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            picker
            if summary.isEmpty {
                emptyState
            } else {
                totals
                modelBreakdown
                caveats
            }
            if let notice { InlineNoticeView(notice: notice) { self.notice = nil } }
        }
        .padding(DS.Space.lg)
        .cardSurface(tint: Palette.accent)
    }

    private var picker: some View {
        HStack(spacing: DS.Space.md) {
            Text("Used on")
                .font(DS.Font.title)
                .foregroundStyle(Palette.text)
            DatePicker(
                "Day",
                selection: Binding(
                    get: { usageStore.selectedDay.date() ?? Calendar.current.startOfDay(for: Date()) },
                    set: { usageStore.selectDay(date: $0) }
                ),
                in: dateRange,
                displayedComponents: [.date]
            )
            .labelsHidden()
            .datePickerStyle(.compact)
            .fixedSize()
            if usageStore.selectedDay != today {
                Button("Today") { usageStore.selectDay(date: Date()) }
                    .buttonStyle(.plain)
                    .font(DS.Font.labelStrong)
                    .foregroundStyle(Palette.accent)
            }
            Spacer(minLength: 0)
            exportMenu
        }
    }

    private var exportMenu: some View {
        Menu("Export") {
            Button("This day as CSV…") { notice = UsageCSV.save(from: usageStore.selectedDay, to: usageStore.selectedDay) }
            if let earliest = usageStore.earliestDayWithUsage {
                Button("Last 30 days as CSV…") {
                    let start = Calendar.current.date(byAdding: .day, value: -29, to: Date()).map { UsageDayKey(date: $0) } ?? earliest
                    notice = UsageCSV.save(from: max(start, earliest), to: today)
                }
                Button("Everything since \(DateText.day(earliest)) as CSV…") { notice = UsageCSV.save(from: earliest, to: today) }
            }
        }
        .font(DS.Font.label)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("Export usage by date")
    }

    private var totals: some View {
        HStack(alignment: .top, spacing: DS.Space.lg) {
            stat("Tokens", UsageNumberFormatter.tokens(summary.totalTokens, estimated: summary.totalEstimatedTokens))
            if settings.showCostEstimates {
                stat("At API prices", UsageNumberFormatter.usd(summary.totalCostUSD))
            }
            stat("Requests", UsageNumberFormatter.tokens(summary.totalRequests))
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(DS.Font.label)
                .foregroundStyle(Palette.textSecondary)
            Text(value)
                .font(DS.Font.size(15, .medium).monospacedDigit())
                .foregroundStyle(Palette.text)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var modelBreakdown: some View {
        let rows = summary.modelsByCost
        let shown = rows.prefix(compact ? 5 : 12)
        return VStack(alignment: .leading, spacing: DS.Space.sm) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, row in
                HStack(spacing: DS.Space.sm) {
                    Circle()
                        .fill(UsageProviderNaming.tint(forProviderID: row.providerID))
                        .frame(width: 6, height: 6)
                        .accessibilityLabel(UsageProviderNaming.displayName(forProviderID: row.providerID))
                    Text(row.usage.model)
                        .font(DS.Font.row)
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help("\(row.usage.model), \(UsageProviderNaming.displayName(forProviderID: row.providerID))")
                    Spacer(minLength: DS.Space.sm)
                    Text(UsageNumberFormatter.volume(row.usage.totalVolume, unit: row.usage.volumeUnit))
                        .font(DS.Font.meta)
                        .foregroundStyle(Palette.textSecondary)
                    if settings.showCostEstimates {
                        Text(row.usage.estimatedCostUSD > 0 ? UsageNumberFormatter.usd(row.usage.estimatedCostUSD) : "–")
                            .font(DS.Font.meta)
                            .foregroundStyle(Palette.text)
                            .frame(minWidth: 52 * DS.Font.scale, alignment: .trailing)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if rows.count > shown.count {
                Text("and \(rows.count - shown.count) more in the export")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
            }
        }
    }

    /// Some tools do not record usage per day, so those numbers say so.
    @ViewBuilder
    private var caveats: some View {
        let notes = summary.providers.filter { !$0.models.isEmpty }.compactMap { provider in
            provider.fidelity.caveat.map { "\(UsageProviderNaming.displayName(forProviderID: provider.providerID)): \($0)" }
        }
        ForEach(notes, id: \.self) {
            Text($0)
                .font(DS.Font.label)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            Text(usageStore.selectedDay == today ? "Nothing used yet today" : "Nothing used on this day")
                .font(DS.Font.row)
                .foregroundStyle(Palette.text)
            Text(usageStore.earliestDayWithUsage.map { "Records start on \(DateText.day($0))." }
                 ?? "Use Claude Code, Codex or another tool on this Mac, and its usage appears here.")
                .font(DS.Font.label)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
