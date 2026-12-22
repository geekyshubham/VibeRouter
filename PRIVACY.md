# Privacy

This page describes what VibeRouter 1.5.0 for macOS does. It is written from the source code, which you can check.

**In short:** there is no VibeRouter server. The app has no analytics, no advertising and no crash reporting. Your logins, prompts and usage stay on your Mac, except for what is sent to the providers you use.

## What it reads

VibeRouter looks for logins and usage of apps you already have:

| App | What is read |
|---|---|
| Claude Code | Its login in the Keychain, and the logs and settings in `~/.claude` and `~/.config/claude` |
| Claude desktop app | Its sign-in cookies, when you save or switch its account |
| Codex | Login, settings and logs in `~/.codex` |
| Gemini CLI and Antigravity | Logins and logs in `~/.gemini`, Antigravity's login in the Keychain, and its settings database |
| Kiro | Logins in Kiro's own folders and `~/.aws/sso/cache`, and session logs in `~/.kiro` |
| Cursor, OpenCode, Grok, GitHub Copilot | Logins, and for some of them usage logs or databases |
| CodexBar | API keys for Z.AI in its settings file, when you import accounts |
| T3 Code, Factory, Amp | Their settings, to see whether they use VibeRouter |

The logs contain your conversations. VibeRouter takes token counts, model names, times and similar figures from them and does not send them anywhere.

## What it changes in other apps

- **Switching an account** replaces that app's saved login. The app may be closed and reopened.
- **Renewing a login** saves the new login where the app expects it, so the app stays signed in.
- **Connecting a tool** adds VibeRouter to that tool's settings: `~/.codex/config.toml`, `~/.config/opencode/opencode.json`, `~/.gemini/settings.json`, `~/.factory/config.json`, T3 Code's settings, or for Claude Code a separate `~/.claude/settings.viberouter.json` and the `claude-viberouter` command.
- Before a settings file is changed, a copy ending in `.viberouter-bak` is saved next to it.

## What it stores on your Mac

| What | Where |
|---|---|
| Logins and API keys you added or imported, proxy settings, and the keys for the proxy and its console | `~/.cli-proxy-api` |
| Usage by day, model prices, account status and separate copies of apps you set up | `~/Library/Application Support/VibeRouter` |
| Recent limits and their history | `~/Library/Caches/VibeRouter` |
| Preferences, and the Vercel key if you use Vercel AI Gateway | macOS preferences, `com.viberouter.app` |
| Logs, with email addresses and keys removed | `~/Library/Logs/VibeRouter` and the system log |
| Failed proxy requests, which can include your prompt | `~/.cli-proxy-api/logs`, the newest 10 |

Logins in `~/.cli-proxy-api` are files that only your Mac user can read. They are not encrypted beyond FileVault, so anything that runs as you, and any backup of your home folder, can read them.

[INSTALLATION.md](INSTALLATION.md#remove) explains how to delete all of this.

## What it contacts

Requests go straight from your Mac. Like any web request, they show your IP address to the service.

### Only for the accounts and tools you use

These get the login or key for that account. When a tool uses the proxy, they also get its prompts, files and images.

| For | Address |
|---|---|
| Claude | `api.anthropic.com`, `claude.ai`, `console.anthropic.com` |
| Codex and OpenAI | `chatgpt.com`, `auth.openai.com`, `api.openai.com` |
| Gemini and Antigravity | addresses ending in `googleapis.com`, `accounts.google.com` |
| Kiro | addresses ending in `amazonaws.com`, `kiro.dev` and `awsapps.com` |
| Grok | `x.ai` and its subdomains, `grok.com` |
| Cursor | `cursor.com`, `api2.cursor.sh` |
| GitHub Copilot | `api.github.com`, `github.com` |
| Z.AI | `api.z.ai`, `open.bigmodel.cn` |
| OpenCode | `opencode.ai` |
| Kimi | `auth.kimi.com`, `api.kimi.com` |
| Experiential Labs | `api.experientiallabs.ai` |
| Amp, only while Amp is set up to use VibeRouter | `ampcode.com` |
| Vercel AI Gateway and services you add yourself | the address of that service |

If you turn on **keep sessions warm**, VibeRouter sends a very short request to the providers you choose, about every five hours. It is off by default.

If you copy a sign-in link instead of opening it, the sign-in helper asks `api.ipify.org`, or `ifconfig.me`, `icanhazip.com` or `ipinfo.io` if that fails, for your public IP address. It uses the answer only in instructions for signing in from another computer.

### Regardless of your accounts

None of these get a login, a prompt or an email address.

| Why | Address | How often | Turn it off |
|---|---|---|---|
| New versions of VibeRouter | `api.github.com` or `github.com` | Daily | Automatic update checks in **Settings** |
| Model prices | `models.dev` | Daily | **Auto-update model prices** |
| Provider status | `status.anthropic.com`, `status.openai.com`, `status.cursor.com`, `status.cloud.google.com`, `status.x.ai`, `www.githubstatus.com`, `generativelanguage.googleapis.com`, `www.google.com`, `api.x.ai` | As set under **Status refresh** | **Show Status tab** hides it |
| The proxy's list of models | `raw.githubusercontent.com`, or `models.router-for.me` if that fails | Every 3 hours while the proxy runs | Stop the proxy |
| Antigravity's current version | `antigravity-hub-auto-updater-974169037036.us-central1.run.app` (Google) | While the proxy runs | Stop the proxy |

One exception: with a Grok account, the status check of `api.x.ai` can use that account's login.

Each service handles what it gets under its own privacy policy.

## Reporting a problem

Nothing is sent for you. If you export diagnostics, look through the file before you share it. Issues on GitHub are public.

## Questions and changes

Ask in [Issues](https://github.com/Geekyshubham/VibeRouter/issues), without personal details. Changes to this page are in its [history](https://github.com/Geekyshubham/VibeRouter/commits/main/PRIVACY.md).
