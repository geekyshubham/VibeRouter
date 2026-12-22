import Foundation

/// The commands that start a tool through VibeRouter while the tool's own command keeps the user's
/// own sign-in. They read the address and key when they run, so no port or key is stored in them.
enum ToolLauncher: String, CaseIterable {
    case claude = "claude-viberouter"
    case gemini = "gemini-viberouter"

    static let appBundleID = "com.viberouter.app"

    /// `~/bin` is where older versions put it; `~/.local/bin` is where Claude Code installs itself.
    func locations(home: URL) -> [URL] {
        ["bin", ".local/bin"].map { home.appendingPathComponent($0).appendingPathComponent(rawValue) }
    }

    /// A file of the same name that the user wrote is left alone.
    private func isOurs(_ url: URL) -> Bool {
        ToolFile.text(url).map { $0.contains("VibeRouter") && $0.contains(settingsMarker) } ?? false
    }

    private var settingsMarker: String {
        switch self {
        case .claude: return "settings.viberouter.json"
        case .gemini: return ".gemini-viberouter"
        }
    }

    /// The command to show the user: the first copy that is ours.
    func installedPath(home: URL) -> String? {
        locations(home: home).first(where: isOurs).map { "~/" + $0.path.dropFirst(home.path.count + 1) }
    }

    func install(home: URL) throws {
        for url in locations(home: home) where !ToolFile.exists(url) || isOurs(url) {
            if ToolFile.text(url) != script { try ToolFile.write(script, to: url, mode: 0o755) }
        }
        guard installedPath(home: home) != nil else {
            throw CLIHarnessAutoconfigure.AutoconfigureError.cannotWrite(locations(home: home)[0].path)
        }
    }

    /// Brings copies written by an older version up to date.
    func refresh(home: URL) throws {
        for url in locations(home: home) where isOurs(url) && ToolFile.text(url) != script {
            try ToolFile.write(script, to: url, mode: 0o755)
        }
    }

    func remove(home: URL) throws {
        for url in locations(home: home) where isOurs(url) { try ToolFile.remove(url) }
    }

    var script: String {
        switch self {
        case .claude: return Self.head(command: "claude", tool: "Claude Code", launcher: rawValue) + Self.claudeSettings + Self.readiness + Self.claudeStart
        case .gemini: return Self.head(command: "gemini", tool: "Gemini CLI", launcher: rawValue) + Self.geminiSettings + Self.readiness + Self.geminiStart
        }
    }

    private static func head(command: String, tool: String, launcher: String) -> String {
        """
        #!/bin/bash
        # Starts \(tool) through VibeRouter. The `\(command)` command keeps your own sign-in.
        # VibeRouter replaces this file when it updates.
        tool="\(tool)"
        fail() { printf '%s\\n' "\(launcher): $1" >&2; exit 1; }
        command -v \(command) >/dev/null 2>&1 || fail "$tool is not installed, or Terminal cannot find it. Install it, then try again."

        """
    }

    private static let claudeSettings = #"""
    settings="$HOME/.claude/settings.viberouter.json"
    load_settings() {
      base_url=$(plutil -extract env.ANTHROPIC_BASE_URL raw -o - "$settings" 2>/dev/null) &&
      api_key=$(plutil -extract env.ANTHROPIC_AUTH_TOKEN raw -o - "$settings" 2>/dev/null)
    }

    """#

    private static let geminiSettings = #"""
    export GEMINI_CLI_HOME="$HOME/.gemini-viberouter"
    load_settings() {
      [ -r "$GEMINI_CLI_HOME/.gemini/.env" ] || return 1
      set -a; . "$GEMINI_CLI_HOME/.gemini/.env"; set +a
      base_url="$GOOGLE_GEMINI_BASE_URL" api_key="$GEMINI_API_KEY"
    }

    """#

    /// The key goes to curl on standard input, because every user of the Mac can read arguments.
    /// `/healthz` is answered by the server behind the proxy, so one address checks both.
    private static let readiness = #"""
    load_settings || fail "$tool is not connected to VibeRouter. Open VibeRouter, go to Settings, and press Connect next to $tool."
    status() {
      printf 'header = "Authorization: Bearer %s"\n' "$api_key" |
        curl --config - --noproxy '*' --connect-timeout 1 --max-time "$2" -s -o /dev/null -w '%{http_code}' "$base_url$1"
    }
    proxy_state() {
      case "$(status /healthz 3)" in
        200) ;;
        ""|000) echo down; return ;;
        *) echo broken; return ;;
      esac
      case "$(status /v1/models 15)" in
        200) echo ready ;;
        401|403) echo refused ;;
        *) echo broken ;;
      esac
    }
    viberouter_cli="$VIBEROUTER_CLI"
    if [ -z "$viberouter_cli" ]; then
      app=$(osascript -l JavaScript -e 'ObjC.import("AppKit"); var url = $.NSWorkspace.sharedWorkspace.URLForApplicationWithBundleIdentifier("\#(appBundleID)"); url.isNil() ? "" : url.path.js' 2>/dev/null)
      [ -n "$app" ] && viberouter_cli="$app/Contents/MacOS/viberouter"
    fi
    state=$(proxy_state)
    if [ "$state" = down ] || [ "$state" = broken ]; then
      [ -x "$viberouter_cli" ] || fail "VibeRouter is not running, and this Mac cannot find the app. Install or open VibeRouter, then try again."
      echo "Starting VibeRouter..." >&2
      "$viberouter_cli" server start --json >/dev/null 2>&1
      for attempt in {1..20}; do
        state=$(proxy_state)
        [ "$state" = ready ] || [ "$state" = refused ] && break
        sleep 1
      done
    fi
    # Refresh the model list, so models added or turned off since the last start are right. This
    # also renews the access key if it changed.
    if [ -x "$viberouter_cli" ]; then
      "$viberouter_cli" harness refresh --json >/dev/null 2>&1
      if [ "$state" = refused ]; then load_settings; state=$(proxy_state); fi
    fi
    case "$state" in
      ready) ;;
      refused) fail "VibeRouter did not accept the access key. Open VibeRouter, go to Settings, disconnect and connect $tool, then try again." ;;
      down) fail "VibeRouter's proxy is not running at $base_url. Open VibeRouter, start the proxy, then try again." ;;
      *) fail "VibeRouter is open, but its proxy is not working. Open VibeRouter, restart the proxy, then try again." ;;
    esac

    """#

    private static let claudeStart = #"""
    # Claude Code saves /model choices in its config folder. A separate folder keeps VibeRouter's
    # choices out of the user's own sign-in.
    export CLAUDE_CONFIG_DIR="$HOME/.claude-viberouter"
    mkdir -p "$CLAUDE_CONFIG_DIR"
    unset CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC
    export CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY=1
    export CLAUDE_CODE_GATEWAY_HINT_HEADERS=1
    # Kiro, GPT and other translated models cannot return Anthropic's safety verdicts. Keep auto
    # mode's local check on. Set this to 1 to use the server check with a Claude model.
    export CLAUDE_CODE_AUTO_MODE_SERVER="${CLAUDE_CODE_AUTO_MODE_SERVER:-0}"
    export API_TIMEOUT_MS="${API_TIMEOUT_MS:-1800000}"
    echo "Starting Claude Code through VibeRouter. Use 'claude' for your own sign-in."
    exec claude --settings "$settings" "$@"

    """#

    private static let geminiStart = #"""
    echo "Starting Gemini CLI through VibeRouter. Use 'gemini' for your own sign-in." >&2
    exec gemini "$@"

    """#
}

/// GUI apps do not get the shell's PATH, so look where installers put command-line tools.
enum ToolLocator {
    static func executable(_ names: [String], home: URL = FileManager.default.homeDirectoryForCurrentUser,
                           searchPath: String? = ProcessInfo.processInfo.environment["PATH"],
                           systemFolders: [String] = ["/opt/homebrew/bin", "/usr/local/bin"]) -> URL? {
        let fm = FileManager.default
        var folders = [".local/bin", ".bun/bin", ".volta/bin", ".npm-global/bin", ".opencode/bin", ".factory/bin", ".claude/local"]
            .map { home.appendingPathComponent($0).path }
        folders += systemFolders
        folders += (searchPath ?? "").split(separator: ":").map(String.init)
        let nvm = home.appendingPathComponent(".nvm/versions/node")
        let versions = (try? fm.contentsOfDirectory(atPath: nvm.path)) ?? []
        // Newest Node version first.
        folders += versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { nvm.appendingPathComponent("\($0)/bin").path }
        for name in names {
            if let folder = folders.first(where: { fm.isExecutableFile(atPath: $0 + "/" + name) }) {
                return URL(fileURLWithPath: folder + "/" + name)
            }
        }
        return nil
    }
}
