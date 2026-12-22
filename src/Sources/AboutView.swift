import SwiftUI
import AppKit

/// Product About panel — keyword-rich copy for support, App Store–style credibility,
/// and consistency with the GitHub About / README SEO description.
struct AboutView: View {
    var onClose: (() -> Void)?

    private var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "v\(short) (\(build))"
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Palette.hairline).frame(height: 1)
            SettingsForm {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    Text(Self.tagline)
                        .font(DS.Font.title)
                        .foregroundStyle(Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                    paragraph(Self.summary)
                }
                SettingsGroup {
                    feature("gauge.with.needle", "Live usage limits and reset times (Codex, Claude Code, Gemini, Kiro, Copilot and more)")
                    feature("chart.bar", "Tokens, credits and estimated API cost from the logs on this Mac")
                    feature("person.2", "Import several accounts and switch between them")
                    feature("waveform.path.ecg", "Provider status pages and incidents")
                } header: { SettingHeader("Why VibeRouter") }
                links
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    SettingHeader("Credits and terms")
                    ForEach([Self.copyright, Self.trademarks, Self.providerTerms], id: \.self) { paragraph($0) }
                }
            }
            Rectangle().fill(Palette.hairline).frame(height: 1)
            HStack {
                Spacer()
                Button("Close") { onClose?() }
                    .buttonStyle(SoftActionButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
            .padding(DS.Space.lg)
        }
        .frame(width: 460, height: 540)
        .background(Palette.background)
        .textSizeRoot()
    }

    private var header: some View {
        HStack(spacing: DS.Space.lg) {
            BrandMark(size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text("VibeRouter")
                    .font(DS.Font.heading)
                    .foregroundStyle(Palette.text)
                    .accessibilityAddTraits(.isHeader)
                Text(version)
                    .font(DS.Font.label.monospacedDigit())
                    .foregroundStyle(Palette.textSecondary)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(DS.Space.xl)
    }

    private func paragraph(_ text: String) -> some View {
        Text(text)
            .font(DS.Font.label)
            .foregroundStyle(Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func feature(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: DS.Space.md) {
            Image(systemName: symbol)
                .font(DS.Font.size(13))
                .foregroundStyle(Palette.textSecondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(text)
                .font(DS.Font.row)
                .foregroundStyle(Palette.text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var links: some View {
        SettingsGroup {
            linkRow(title: "GitHub · Releases", url: "https://github.com/Geekyshubham/VibeRouter/releases")
            linkRow(title: "Report an issue", url: "https://github.com/Geekyshubham/VibeRouter/issues")
            linkRow(title: "Source repository", url: "https://github.com/Geekyshubham/VibeRouter")
            linkRow(title: "Original project: VibeProxy by Automaze", url: "https://github.com/automazeio/vibeproxy")
            linkRow(title: "Privacy", url: "https://github.com/Geekyshubham/VibeRouter/blob/main/PRIVACY.md")
            fileRow(title: "License", resource: "LICENSE")
            fileRow(title: "Third-party notices", resource: "THIRD_PARTY_NOTICES")
        }
    }

    @ViewBuilder
    private func linkRow(title: String, url: String) -> some View {
        if let destination = URL(string: url) {
            Link(destination: destination) {
                HStack {
                    Text(title)
                        .font(DS.Font.row)
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(DS.Font.label)
                }
                .contentShape(Rectangle())
            }
            .foregroundStyle(Palette.accent)
            .buttonStyle(.plain)
        }
    }

    /// The build puts these files in the bundle. A plain `swift build` does not, so it shows no link.
    @ViewBuilder
    private func fileRow(title: String, resource: String) -> some View {
        if let file = Bundle.main.url(forResource: resource, withExtension: "txt") {
            linkRow(title: title, url: file.absoluteString)
        }
    }

    // MARK: - Product copy

    static let tagline =
        "Usage limits, costs and accounts for your AI coding tools, in the menu bar."

    static let summary =
        "Shows what is left on Claude Code, Codex, Gemini, Antigravity, Kiro, Grok, Z.AI, OpenCode, Cursor and GitHub Copilot, and when it resets. A local proxy can serve models from connected accounts to your tools. Cursor and GitHub Copilot are shown for usage only."

    static let copyright =
        "© 2025 Automaze, Ltd. © 2026 Geekyshubham. MIT License. VibeRouter is based on VibeProxy by Automaze and includes CLIProxyAPI."

    static let trademarks =
        "Product names and logos belong to their owners. VibeRouter is not affiliated with or endorsed by them."

    static let providerTerms =
        "Several providers do not allow a subscription sign-in to be used in other tools, and may suspend the account. Check your provider's terms before you connect it to the proxy."
}

// MARK: - Presenter

enum AboutWindowController {
    private static var window: NSWindow?

    static func show() {
        if let window, window.isVisible {
            window.bringToFront()
            return
        }

        let panel = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "About VibeRouter"
        panel.isReleasedWhenClosed = false
        panel.center()
        panel.contentView = NSHostingView(rootView: AboutView {
            panel.close()
        })
        panel.bringToFront()
        window = panel
    }
}
