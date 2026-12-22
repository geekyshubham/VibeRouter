import AppKit
import SwiftUI
import XCTest
@testable import CLIProxyMenuBar

/// Text has to be readable on every surface it is drawn on, in both themes.
final class ContrastTests: XCTestCase {
    func testEveryTextColorClearsFourPointFive() throws {
        let surfaces: [(String, Color)] = [("background", Palette.background), ("surface", Palette.surface), ("sunken", Palette.surfaceSunken),
                                          ("track", Palette.track)]
        var texts: [(String, Color)] = [
            ("text", Palette.text), ("secondary", Palette.textSecondary), ("muted", Palette.textMuted), ("accent", Palette.accent),
            ("success", MenuBarDesign.success), ("warning", MenuBarDesign.warning), ("danger", MenuBarDesign.danger), ("opencode", MenuBarDesign.openCodeTint),
        ]
        texts += ServiceType.allCases.map { ($0.rawValue, MenuBarDesign.providerTint(for: $0)) }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            for (surfaceName, surface) in surfaces {
                for (textName, text) in texts {
                    let ratio = try contrast(text, surface, name)
                    XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(textName) on \(surfaceName), \(name.rawValue): \(ratio)")
                }
            }
            for fill in [Palette.accentFill, Palette.dangerFill] {
                XCTAssertGreaterThanOrEqual(try contrast(Palette.onAccent, fill, name), 4.5)
            }
        }
    }

    func testNoTextIsSmallerThanElevenPoints() throws {
        // The system styles below are 10 pt on a Mac, and fixed sizes skip the text size setting.
        let banned = #"\.caption|\.footnote|font\(\.system\(size: (\d|10)[^\d]|\.foregroundStyle\(\.(secondary|tertiary|orange)\)"#
        // The verification script compiles a copy of this file and runs it from the repository root.
        let beside = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let folder = FileManager.default.fileExists(atPath: beside.path) ? beside : URL(fileURLWithPath: "src/Sources")
        let screens = ["MenuBarPanelView", "ProviderUsageCardView", "UsageProgressBarView", "QuotaPoolsView", "AnalyticsDashboardView",
                       "UsageByDateView", "StatusIncidentsView", "SettingsView", "SettingsForm", "SettingsAccountsPane", "SettingsGeneralPane", "SettingsAlertsPane",
                       "SettingsAdvancedPane", "AccountFormSheet", "AppInstancesView", "Welcome", "FoundAccountsSection", "AccountSwitching",
                       "ProxyControls", "DesignSystem", "UsagePromotion"]
        for screen in screens {
            let source = try String(contentsOf: folder.appendingPathComponent("\(screen).swift"), encoding: .utf8)
            for (index, line) in source.components(separatedBy: "\n").enumerated() where line.range(of: banned, options: .regularExpression) != nil {
                XCTFail("\(screen).swift:\(index + 1) uses a style that is too small or too faint: \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
    }

    private func contrast(_ a: Color, _ b: Color, _ appearance: NSAppearance.Name) throws -> Double {
        let (x, y) = (try luminance(a, appearance), try luminance(b, appearance))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private func luminance(_ color: Color, _ appearance: NSAppearance.Name) throws -> Double {
        var resolved: NSColor?
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance { resolved = NSColor(color).usingColorSpace(.sRGB) }
        let rgb = try XCTUnwrap(resolved)
        let linear = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map { c -> Double in
            let c = Double(c)
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }
}
