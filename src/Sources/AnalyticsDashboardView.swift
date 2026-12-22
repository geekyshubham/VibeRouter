import SwiftUI

/// What was used and what it would have cost: by day, by provider and by model.
struct AnalyticsDashboardView: View {
    @ObservedObject var usageStore: UsageStore
    @ObservedObject private var settings = AppSettings.shared
    var compact: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? DS.Space.lg : DS.Space.xl) {
            UsageByDateView(usageStore: usageStore, compact: compact)
            if let overview = usageStore.analytics {
                totals(overview)
                if !overview.byProvider.isEmpty { providers(overview) }
                if !overview.topModels.isEmpty || !overview.topEstimatedModels.isEmpty { models(overview) }
                footnote(overview)
            } else if usageStore.isRefreshing {
                HStack(spacing: DS.Space.md) {
                    ProgressView().controlSize(.small)
                    Text("Reading the usage records on this Mac")
                        .font(DS.Font.label)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
        }
    }

    private func totals(_ overview: AnalyticsOverview) -> some View {
        HStack(alignment: .top, spacing: DS.Space.md) {
            StatTile(
                label: settings.historyLabel,
                value: volume(overview.totalTokens30d, estimated: overview.estimatedTokens30d),
                sublabel: Self.totalsSublabel(cost: cost(overview.totalCostUSD30d), estimatedCost: overview.estimatedCostUSD30d, estimated: overview.totalTokens30d > 0 ? overview.estimatedTokens30d : 0)
            )
            if settings.analyticsHistoryDays > 1 {
                StatTile(
                    label: "Today",
                    value: volume(overview.totalTokensSession, estimated: overview.estimatedTokensSession),
                    sublabel: Self.totalsSublabel(cost: cost(overview.totalCostUSDSession), estimatedCost: overview.estimatedCostUSDSession, estimated: overview.totalTokensSession > 0 ? overview.estimatedTokensSession : 0)
                )
            }
        }
    }

    /// Estimates never join an exact total, but they are the headline when there is nothing exact.
    private func volume(_ exact: Int, estimated: Int) -> String {
        exact == 0 && estimated > 0 ? UsageNumberFormatter.volume(estimated, unit: .estimatedTokens) : UsageNumberFormatter.tokens(exact) + " tokens"
    }

    private func cost(_ value: Double) -> Double? { settings.showCostEstimates ? value : nil }

    static func totalsSublabel(cost: Double?, estimatedCost: Double, estimated: Int) -> String? {
        var parts: [String] = []
        if let cost { parts.append(UsageNumberFormatter.usd(cost, estimated: estimatedCost)) }
        if estimated > 0 { parts.append("+" + UsageNumberFormatter.volume(estimated, unit: .estimatedTokens)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(DS.Font.title)
            .foregroundStyle(Palette.text)
            .accessibilityAddTraits(.isHeader)
    }

    // MARK: - Providers

    private func providers(_ overview: AnalyticsOverview) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            sectionTitle("By provider, \(settings.historyLabel.lowercased())")
            ForEach(overview.byProvider) { providerRow($0, overview: overview) }
        }
        .padding(DS.Space.lg)
        .cardSurface(tint: Palette.accent)
    }

    private func providerRow(_ provider: ProviderCostSnapshot, overview: AnalyticsOverview) -> some View {
        // Share only within the same unit: credits never compete with tokens.
        let total = overview.byProvider.filter { $0.volumeUnit == provider.volumeUnit }.reduce(0) { $0 + $1.last30DaysTokens }
        let share = Double(provider.last30DaysTokens) / Double(max(1, total))
        var details: [String] = []
        if settings.showCostEstimates, let today = provider.sessionCostUSD, today >= 0.01, settings.analyticsHistoryDays > 1 {
            details.append("Today \(UsageNumberFormatter.usd(today))")
        }
        if let estimate = ProviderUsageCardView.estimatedTokensPill(provider) { details.append("plus \(estimate.value) tokens") }
        return VStack(alignment: .leading, spacing: DS.Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.md) {
                Text(UsageProviderNaming.displayName(forProviderID: provider.providerID))
                    .font(DS.Font.rowStrong)
                    .foregroundStyle(Palette.text)
                Spacer(minLength: 0)
                Text(UsageNumberFormatter.volume(provider.last30DaysTokens, unit: provider.volumeUnit))
                    .font(DS.Font.row.monospacedDigit())
                    .foregroundStyle(Palette.text)
                if settings.showCostEstimates {
                    Text(provider.last30DaysCostUSD.map(UsageNumberFormatter.usd) ?? "–")
                        .font(DS.Font.meta)
                        .foregroundStyle(Palette.textSecondary)
                        .frame(minWidth: 52 * DS.Font.scale, alignment: .trailing)
                }
            }
            UsageProgressBarView(percent: share * 100, tint: UsageProviderNaming.tint(forProviderID: provider.providerID))
            if let notice = provider.notice {
                Text(notice)
                    .font(DS.Font.meta)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !details.isEmpty {
                Text(details.joined(separator: " · "))
                    .font(DS.Font.meta)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Models

    private func models(_ overview: AnalyticsOverview) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            sectionTitle("By model, \(settings.historyLabel.lowercased())")
            ForEach(Array(overview.topModels.prefix(compact ? 5 : 10).enumerated()), id: \.offset) { modelRow($1) }
            if !overview.topEstimatedModels.isEmpty {
                Text("Estimated, because the tool keeps no exact record")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                ForEach(Array(overview.topEstimatedModels.prefix(compact ? 3 : 6).enumerated()), id: \.offset) { modelRow($1) }
            }
        }
        .padding(DS.Space.lg)
        .cardSurface(tint: Palette.accent)
    }

    private func modelRow(_ model: ModelTokenUsage) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 1) {
                Text(model.model)
                    .font(DS.Font.rowStrong)
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(Self.modelDetailLine(model, format: UsageNumberFormatter.tokens))
                    .font(DS.Font.meta)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !compact, settings.showCostEstimates, let rate = Self.rateLabel(for: model) {
                    Text(rate)
                        .font(DS.Font.meta)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            Spacer(minLength: DS.Space.md)
            VStack(alignment: .trailing, spacing: 1) {
                Text(UsageNumberFormatter.volume(model.totalTokens, unit: model.volumeUnit))
                    .font(DS.Font.rowStrong.monospacedDigit())
                    .foregroundStyle(Palette.text)
                if settings.showCostEstimates {
                    Text(TokenPricingCatalog.isUnpriced(model.model) ? "no price" : UsageNumberFormatter.usd(model.estimatedCostUSD))
                        .font(DS.Font.meta)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            .fixedSize()
        }
        .accessibilityElement(children: .combine)
    }

    /// Estimated rows name how they were estimated; a zero request count is omitted, not shown as "0 msg".
    static func modelDetailLine(_ model: ModelTokenUsage, format: (Int) -> String) -> String {
        switch model.volumeUnit {
        case .credits:
            return "\(model.requestCount) req · credits (local sessions)"
        case .estimatedTokens:
            var parts: [String] = []
            if model.requestCount > 0 {
                let noun = LocalKiroCredits.isProxyEstimateRow(model.model) ? "req, credits not recorded" : "req"
                parts.append("\(model.requestCount) \(noun)")
            }
            parts.append(model.estimateBasis ?? "est. tokens")
            return parts.joined(separator: " · ")
        case .tokens:
            return tokenBreakdownLine(model, format: format)
        }
    }

    /// Uncached input, cache read, cache write, output — the same split for every provider.
    static func tokenBreakdownLine(_ model: ModelTokenUsage, format: (Int) -> String) -> String {
        var parts = ["\(model.requestCount) req", "\(format(model.inputTokens)) in"]
        if model.cacheReadTokens > 0 { parts.append("\(format(model.cacheReadTokens)) cache read") }
        if model.cacheWriteTokens > 0 { parts.append("\(format(model.cacheWriteTokens)) cache write") }
        parts.append("\(format(model.outputTokens)) out")
        return parts.joined(separator: " · ")
    }

    /// Nil for estimate rows that carry no cost, so no list price sits beside a $0 figure.
    static func rateLabel(for model: ModelTokenUsage) -> String? {
        if model.volumeUnit != .credits, TokenPricingCatalog.isUnpriced(model.model) { return "unpriced — model unknown" }
        switch model.volumeUnit {
        case .credits:
            return "credits × overage rate (est.)"
        case .estimatedTokens:
            guard model.estimatedCostUSD > 0 else { return nil }
            return "est. volume · " + TokenPricingCatalog.rate(forModel: model.model).listPriceLabel
        case .tokens:
            return TokenPricingCatalog.rate(forModel: model.model).listPriceLabel
        }
    }

    private func footnote(_ overview: AnalyticsOverview) -> some View {
        var parts = ["Counted from the records your tools keep on this Mac."]
        if settings.showCostEstimates { parts.append("Prices are what the same use would cost through the API. This is not a bill.") }
        if overview.byProvider.contains(where: { $0.volumeUnit == .credits }) { parts.append("Kiro counts credits (cr) instead of tokens.") }
        return Text(parts.joined(separator: " "))
            .font(DS.Font.label)
            .foregroundStyle(Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
