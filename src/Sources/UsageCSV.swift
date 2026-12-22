import AppKit
import UniformTypeIdentifiers

/// Usage by date as a spreadsheet: one row per day, provider and model.
enum UsageCSV {
    static let header = "Date,Provider,Model,Input tokens,Output tokens,Cache read tokens,Cache write tokens,Total,Unit,Requests,Estimated API cost (USD),Accuracy"

    static func make(_ days: [DailyUsageSummary]) -> String {
        var lines = [header]
        for day in days.sorted(by: { $0.day < $1.day }) {
            for (providerID, model) in day.modelsByCost {
                let fidelity = day.providers.first { $0.providerID == providerID }?.fidelity ?? .exact
                let credits = model.volumeUnit == .credits
                lines.append([
                    day.day.value,
                    UsageProviderNaming.displayName(forProviderID: providerID),
                    model.model,
                    "\(model.inputTokens)", "\(model.outputTokens)", "\(model.cacheReadTokens)", "\(model.cacheWriteTokens)",
                    // Credits are stored as thousandths.
                    credits ? String(format: "%.3f", Double(model.totalVolume) / 1000) : "\(model.totalVolume)",
                    credits ? "credits" : model.volumeUnit == .estimatedTokens ? "estimated tokens" : "tokens",
                    "\(model.requestCount)",
                    String(format: "%.4f", model.estimatedCostUSD),
                    fidelity.caveat ?? "exact",
                ].map(field).joined(separator: ","))
            }
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    static func field(_ value: String) -> String {
        // Model names come from log files, and a leading = + - @ is a formula to a spreadsheet.
        let safe = value.first.map { "=+-@\t\r".contains($0) } == true && Double(value) == nil ? "'" + value : value
        guard safe.contains(where: { ",\"\r\n".contains($0) }) else { return safe }
        return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Asks where to save. Nil when the user cancels.
    @MainActor
    static func save(from start: UsageDayKey, to end: UsageDayKey) -> InlineNotice? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = start == end ? "VibeRouter usage \(start).csv" : "VibeRouter usage \(start) to \(end).csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try Data(make(UsageDailyStore.summaries(from: start, to: end)).utf8).write(to: url, options: .atomic)
            return InlineNotice(text: "Saved \(url.lastPathComponent).")
        } catch {
            return InlineNotice(text: "Could not save the file. Choose another folder and try again.", isError: true, details: error.localizedDescription)
        }
    }
}
