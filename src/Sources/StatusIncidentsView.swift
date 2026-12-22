import SwiftUI

/// Whether the providers themselves are working, for the accounts that are connected.
struct StatusIncidentsView: View {
    @ObservedObject var usageStore: UsageStore
    var compact: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            if usageStore.providerStatuses.isEmpty {
                Text(usageStore.isRefreshingStatus
                     ? "Asking your providers how they are doing"
                     : "Connect an account to see whether its provider is working.")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DS.Space.lg)
                    .cardSurface(tint: Palette.accent)
            } else {
                ForEach(usageStore.providerStatuses) { card($0) }
                if let checked = usageStore.lastStatusRefreshAt {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text("Checked \(Freshness.age(checked, now: context.date))")
                            .font(DS.Font.label)
                            .foregroundStyle(Palette.textSecondary)
                    }
                }
            }
        }
    }

    private func card(_ status: ProviderStatusSnapshot) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            HStack(spacing: DS.Space.md) {
                Image(systemName: status.level == .none ? "checkmark.circle.fill"
                      : status.level == .unknown ? "questionmark.circle" : "exclamationmark.triangle.fill")
                    .foregroundStyle(MenuBarDesign.statusDotColor(status.level))
                    .accessibilityHidden(true)
                Text(status.displayName)
                    .foregroundStyle(Palette.text)
                Spacer(minLength: 0)
                Text(MenuBarDesign.statusDotHelp(status.level))
                    .foregroundStyle(status.level == .unknown ? Palette.textSecondary : MenuBarDesign.statusDotColor(status.level))
            }
            .font(DS.Font.rowStrong)
            // The provider's own sentence only matters when something is wrong.
            if status.level != .none, let description = status.description, !description.isEmpty {
                Text(description)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(status.incidents.prefix(compact ? 2 : 5)) { incident in
                VStack(alignment: .leading, spacing: 1) {
                    Text(incident.name)
                        .foregroundStyle(Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(incident.status.replacingOccurrences(of: "_", with: " ").capitalized)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            if let url = status.pageURL {
                Link("Open the \(status.displayName) status page", destination: url)
                    .foregroundStyle(Palette.accent)
            }
        }
        .font(DS.Font.label)
        .padding(DS.Space.lg)
        .cardSurface(tint: Palette.accent)
        .accessibilityElement(children: .contain)
    }
}
