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
            Divider().opacity(0.25)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(Self.tagline)
                        .font(.callout.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)

                    Text(Self.summary)
                        .font(DS.Font.label)
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    featureBullets

                    disclaimer

                    links
                }
                .padding(16)
            }
            Divider().opacity(0.25)
            HStack {
                Spacer()
                Button("Close") { onClose?() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 440, height: 480)
    }

    private var header: some View {
        HStack(spacing: 14) {
            appIcon
            VStack(alignment: .leading, spacing: 3) {
                Text("VibeRouter")
                    .font(.title2.weight(.bold))
                Text(version)
                    .font(DS.Font.label.monospacedDigit())
                    .foregroundStyle(Palette.textSecondary)
                Text("macOS menu bar · AI usage limits · local proxy")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
            }
            Spacer()
        }
        .padding(16)
    }

    @ViewBuilder
    private var appIcon: some View {
        if let nsimage = NSApp.applicationIconImage {
            Image(nsImage: nsimage)
                .resizable()
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        } else if let glyph = IconCatalog.shared.image(named: "glyph.png", resizedTo: NSSize(width: 36, height: 36)) {
            // Stay on-brand even if the app icon is unavailable: the rocket glyph
            // on the accent chip, matching the web BrandMark and menu bar mark.
            Image(nsImage: glyph)
                .foregroundStyle(.white)
                .frame(width: 64, height: 64)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(LinearGradient(
                            colors: [MenuBarDesign.accent, MenuBarDesign.accent.opacity(0.82)],
                            startPoint: .top, endPoint: .bottom
                        ))
                )
        } else {
            Image(systemName: "network")
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(MenuBarDesign.accent)
                .frame(width: 64, height: 64)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color.primary.opacity(0.06)))
        }
    }

    private var featureBullets: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Why VibeRouter")
                .font(DS.Font.labelStrong)
                .foregroundStyle(Palette.textSecondary)
            bullet("Live usage limits & reset countdowns (Codex, Claude Code, Gemini, Kiro, Copilot, more)")
            bullet("Tokens, credits and estimated API cost from the logs on this Mac")
            bullet("Import several accounts and switch between them")
            bullet("Provider status pages and incidents")
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(MenuBarDesign.accent)
                .padding(.top, 1)
            Text(text)
                .font(DS.Font.label)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var disclaimer: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Credits and terms")
                .font(DS.Font.labelStrong)
                .foregroundStyle(Palette.textSecondary)
            ForEach([Self.copyright, Self.trademarks, Self.providerTerms], id: \.self) { paragraph in
                Text(paragraph)
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }

    private var links: some View {
        VStack(alignment: .leading, spacing: 6) {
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
                        .font(DS.Font.labelStrong)
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(DS.Font.label)
                }
            }
            .foregroundStyle(MenuBarDesign.accent)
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
