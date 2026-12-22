import SwiftUI
import AppKit

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

extension NSColor {
    /// Appearance-resolving NSColor, for AppKit surfaces such as window chrome.
    static func adaptive(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(hex: dark) : NSColor(hex: light)
        }
    }
    /// Same step as `Palette.background`, so the title bar and content read as one surface.
    static let paletteBackground = NSColor.adaptive(light: 0xF5F5F4, dark: 0x161617)
}

extension Color {
    /// Resolves per view appearance, so the light/dark override applies live.
    static func adaptive(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(hex: dark, alpha: darkAlpha)
                : NSColor(hex: light, alpha: lightAlpha)
        })
    }
}

/// Graphite ramp with one cobalt signal accent. Surfaces stay neutral; color
/// belongs to data (provider series, quota state) and the one primary action.
enum Palette {
    static let background = Color.adaptive(light: 0xF5F5F4, dark: 0x161617)
    static let surface = Color.adaptive(light: 0xFFFFFF, dark: 0x1E1E20)
    static let surfaceSunken = Color.adaptive(light: 0xEDEDEC, dark: 0x27272A)
    static let hairline = Color.adaptive(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.09, darkAlpha: 0.09)
    static let text = Color.adaptive(light: 0x1B1B1D, dark: 0xEDEDEF)
    static let textSecondary = Color.adaptive(light: 0x5C5C61, dark: 0xA3A3A9)
    /// Every text color here clears 4.5:1 on background, surface and surfaceSunken in both themes.
    /// ContrastTests checks it.
    static let textMuted = Color.adaptive(light: 0x69696E, dark: 0x8F8F96)
    /// The accent as text and icons.
    static let accent = Color.adaptive(light: 0x2A63D8, dark: 0x7DA8FF)
    /// The accent as a fill: the main button, switches and the brand mark. The console uses the same values.
    static let accentFill = Color.adaptive(light: 0x2E66D9, dark: 0x396DD9)
    static let onAccent = Color.white
    /// The main button of something that cannot be undone.
    static let dangerFill = Color.adaptive(light: 0xC4373A, dark: 0xC4373A)
    /// The groove of a segmented control, and the segment that is picked. The pick is always the lighter one.
    static let track = Color.adaptive(light: 0xEBEBEA, dark: 0x111112)
    static let raised = Color.adaptive(light: 0xFFFFFF, dark: 0x38383C)
    static let chartGrid = Color.adaptive(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.06, darkAlpha: 0.07)
    static let barNeutral = Color.adaptive(light: 0xB4B4B9, dark: 0x55555B)
}

enum MenuBarDesign {
    /// Grows with the text size setting, so larger text does not truncate.
    static var panelWidth: CGFloat { (392 * DS.Font.scale).rounded() }
    static let panelMaxHeight: CGFloat = 760
    static let cornerRadius: CGFloat = 16
    static let cardCornerRadius: CGFloat = 12
    static let cardPadding: CGFloat = 12
    static let sectionSpacing: CGFloat = 12

    static let accent = Palette.accent
    static let success = Color.adaptive(light: 0x1A7945, dark: 0x4CC38A)
    static let warning = Color.adaptive(light: 0x9B5B00, dark: 0xF0A63A)
    static let danger = Color.adaptive(light: 0xC23639, dark: 0xF2716C)

    /// Used for icons, bars and text, so each one is readable as text in both themes.
    static func providerTint(for serviceType: ServiceType) -> Color {
        switch serviceType {
        case .claude: return Color.adaptive(light: 0xA35431, dark: 0xE08A5E)
        case .codex: return Color.adaptive(light: 0x1B7756, dark: 0x3FC08F)
        case .gemini: return Color.adaptive(light: 0x2063D8, dark: 0x6F9EF5)
        case .copilot: return Color.adaptive(light: 0x5252F1, dark: 0x8484F5)
        case .antigravity: return Color.adaptive(light: 0x7445D6, dark: 0xA488F2)
        case .kimi: return Color.adaptive(light: 0x2359F8, dark: 0x6B8FFA)
        case .kiro: return Color.adaptive(light: 0xB44617, dark: 0xF5864F)
        // xAI is neutral; it still has to read on both themes.
        case .grok: return Color.adaptive(light: 0x55555B, dark: 0xCFCFD6)
        case .qwen: return Color.adaptive(light: 0x7340F2, dark: 0x9D79F6)
        case .zai: return Color.adaptive(light: 0x1E7766, dark: 0x2EB89E)
        case .cursor: return Color.adaptive(light: 0x866300, dark: 0xF2C33A)
        case .codebuddy, .codebuddyCN: return Color.adaptive(light: 0x0B6BC1, dark: 0x2692F3)
        case .gitlab: return Color.adaptive(light: 0xC6331F, dark: 0xE56A59)
        case .kilo: return Color.adaptive(light: 0x2E7741, dark: 0x59BF73)
        case .windsurf: return Color.adaptive(light: 0x007387, dark: 0x00B8D9)
        case .qoder: return Color.adaptive(light: 0x5D4EF0, dark: 0x8B80F4)
        case .trae: return Color.adaptive(light: 0x0D67CE, dark: 0x3D91F3)
        case .zed: return Color.adaptive(light: 0x82643C, dark: 0xB28C59)
        case .opencodeGo: return Color.adaptive(light: 0x167580, dark: 0x45C2CF)
        case .experientialLabs: return Color.adaptive(light: 0x8C3DE1, dark: 0xAE77EA)
        }
    }

    static let openCodeTint = Color.adaptive(light: 0xA5530B, dark: 0xF28C33)

    static func usageTint(remainingPercent: Double) -> Color {
        if remainingPercent > 50 { return success }
        if remainingPercent > 20 { return warning }
        return danger
    }

    /// Statuspage / health-probe indicator colors for Overview provider dots.
    static func statusDotColor(_ level: ProviderStatusLevel?) -> Color {
        guard let level else { return Palette.textMuted.opacity(0.6) }
        switch level {
        case .none: return success
        case .minor, .maintenance: return warning
        case .major, .critical: return danger
        case .unknown: return Palette.textMuted
        }
    }

    static func statusDotHelp(_ level: ProviderStatusLevel?) -> String {
        guard let level else { return "No status feed for this provider" }
        switch level {
        case .none: return "Service is working"
        case .minor: return "Service is having problems"
        case .maintenance: return "Service is under maintenance"
        case .major: return "Service is partly down"
        case .critical: return "Service is down"
        case .unknown: return "Service status unknown"
        }
    }
}

/// Popover body: the ramp's base step under a hairline.
struct GlassPanelBackground: View {
    var body: some View {
        RoundedRectangle(cornerRadius: MenuBarDesign.cornerRadius, style: .continuous)
            .fill(Palette.background)
            .overlay(
                RoundedRectangle(cornerRadius: MenuBarDesign.cornerRadius, style: .continuous)
                    .strokeBorder(Palette.hairline, lineWidth: 1)
            )
    }
}

/// Card: one surface step up from the panel, with a hairline. `tint` is kept
/// for call-site compatibility; cards no longer wash in provider color.
struct GlassCardBackground: View {
    let tint: Color
    var cornerRadius: CGFloat = MenuBarDesign.cardCornerRadius

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Palette.surface)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Palette.hairline, lineWidth: 1)
            )
    }
}
