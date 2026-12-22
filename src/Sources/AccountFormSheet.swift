import SwiftUI

/// The forms for accounts that cannot simply sign in through the browser.
struct AccountFormSheet: View {
    let form: AccountActions.Form
    @ObservedObject private var actions = AccountActions.shared
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var startURL = ""
    @State private var region = KiroAWSAuth.defaultRegion

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            Text(title)
                .font(DS.Font.heading)
                .foregroundStyle(Palette.text)
                .accessibilityAddTraits(.isHeader)
            Text(help)
                .font(DS.Font.row)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            fields
            HStack(spacing: DS.Space.md) {
                if case .zaiKey = form {
                    Link("Get a key at z.ai", destination: URL(string: "https://z.ai/manage-apikey/apikey-list")!)
                        .foregroundStyle(Palette.accent)
                }
                Spacer(minLength: 0)
                Button("Cancel") { dismiss() }
                    .buttonStyle(SoftActionButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(action) {
                    submit()
                    dismiss()
                }
                .buttonStyle(ProminentActionButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit)
            }
        }
        .font(DS.Font.row)
        .padding(DS.Space.xxl)
        .frame(width: 480 * DS.Font.scale)
        .background(Palette.background)
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    @ViewBuilder
    private var fields: some View {
        switch form {
        case .pasteTokens:
            TextEditor(text: $text)
                .font(.system(size: 12 * DS.Font.scale, design: .monospaced))
                .frame(height: 200)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Palette.hairline, lineWidth: 1))
                .accessibilityLabel("Sign-in JSON")
        case .zaiKey, .customKey:
            SecureField("API key", text: $text)
                .textFieldStyle(.roundedBorder)
        case .kiroOrganization:
            LabeledContent {
                TextField("Start URL", text: $startURL, prompt: Text("https://company.awsapps.com/start")).textFieldStyle(.roundedBorder).labelsHidden()
            } label: {
                Text("Start URL").frame(width: 76 * DS.Font.scale, alignment: .leading)
            }
            LabeledContent {
                TextField("AWS region", text: $region, prompt: Text("us-east-1")).textFieldStyle(.roundedBorder).labelsHidden()
            } label: {
                Text("AWS region").frame(width: 76 * DS.Font.scale, alignment: .leading)
            }
            // An empty form is not a mistake yet.
            if !startURL.isEmpty, let problem = organizationProblem {
                Text(problem).font(DS.Font.label).foregroundStyle(MenuBarDesign.danger)
            }
        }
    }

    private var organization: (url: String, region: String) {
        (startURL.trimmingCharacters(in: .whitespacesAndNewlines), region.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var organizationProblem: String? {
        do {
            try KiroAWSAuth.validateLogin(region: organization.region, startURL: organization.url)
            return nil
        } catch { return error.localizedDescription }
    }

    private var canSubmit: Bool {
        if case .kiroOrganization = form { return organizationProblem == nil }
        return !trimmed.isEmpty
    }

    private func submit() {
        switch form {
        case .pasteTokens(let type): actions.addPastedTokens(text, to: type)
        case .zaiKey: actions.addZAIKey(trimmed)
        case .customKey(let provider): actions.addKey(trimmed, to: provider)
        case .kiroOrganization(let copyLink):
            actions.signIn(.kiro, command: .kiroOrganizationLogin(startURL: organization.url, region: organization.region), copyLink: copyLink)
        }
    }

    private var title: String {
        switch form {
        case .pasteTokens(let type): return "Add \(type.displayName) from JSON"
        case .zaiKey: return "Add a Z.AI key"
        case .customKey(let provider): return "Add a \(provider.title) key"
        case .kiroOrganization: return "Sign in to Kiro with your organization"
        }
    }

    private var action: String {
        switch form {
        case .pasteTokens: return "Add account"
        case .zaiKey, .customKey: return "Add key"
        case .kiroOrganization(let copyLink): return copyLink ? "Copy sign-in link" : "Continue in browser"
        }
    }

    private var help: String {
        switch form {
        case .pasteTokens(let type): return Self.pasteHelp(type)
        case .zaiKey: return "The key is saved on this Mac only."
        case .customKey: return "The key is saved on this Mac only."
        case .kiroOrganization: return "Your administrator can give you the start URL and the region."
        }
    }

    static func pasteHelp(_ type: ServiceType) -> String {
        switch type {
        case .codex: return "Paste everything in the file ~/.codex/auth.json from a computer where Codex is signed in."
        case .claude: return "Paste the Claude Code credentials, the text that starts with claudeAiOauth, from a computer where it is signed in."
        case .cursor: return "Paste Cursor's sign-in as JSON. It needs accessToken, refreshToken and email."
        case .gemini, .antigravity: return "Paste the Google sign-in as JSON, usually the file oauth_creds.json. It needs access_token and refresh_token."
        case .copilot: return "Paste GitHub Copilot's sign-in as JSON. It needs access_token."
        case .zai: return "Paste a Z.AI key, or JSON with an api_key field."
        default: return "Paste the sign-in file of \(type.displayName) as JSON. It needs access_token, and refresh_token when there is one."
        }
    }
}
