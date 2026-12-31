# VibeRouter

<p align="center">
  <img src="icon.png" width="128" height="128" alt="VibeRouter">
</p>

<p align="center">
  A macOS menu bar app that shows what you have left on your AI coding plans, when it resets and what it costs.<br>
  It can also switch accounts and run a local proxy for your coding tools.
</p>

<p align="center">
<a href="https://github.com/Geekyshubham/VibeRouter/releases"><img alt="Latest release" src="https://img.shields.io/github/v/release/Geekyshubham/VibeRouter?label=Download&color=6c5ce7"></a>
<a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/License-MIT-28a745"></a>
</p>

VibeRouter is based on [VibeProxy](https://github.com/automazeio/vibeproxy) by Automaze, Ltd., and includes a modified copy of [CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI).

## What it does

| Area | What you get |
|------|----------------|
| **Usage limits** | A card per account with the current limits and a countdown to each reset |
| **Costs** | Tokens and estimated API prices by day, provider and model, counted from the logs on your Mac |
| **Accounts** | Import logins from apps you already use, add more, and switch the account an app is signed in to |
| **Local proxy** | One address on this Mac that Claude Code, Codex, OpenCode, Gemini CLI, Factory and Amp can use |
| **Provider status** | Current incidents from the providers' status pages |
| **Command line** | `viberouter` with JSON output for scripts, and a terminal dashboard. See [docs/CLI.md](docs/CLI.md) |

| Provider | Usage | Through the proxy |
|---|---|---|
| Claude, Codex, Gemini, Antigravity, Kiro, Grok, Z.AI, OpenCode Go, Experiential Labs | Yes | Yes |
| Cursor, GitHub Copilot | Yes | No |
| Kimi, Vercel AI Gateway, other OpenAI-compatible services | No | Yes |

Most providers do not document a way to read plan limits, so many numbers come from the same private addresses their own apps use. They can stop working when a provider changes something.

## Before you connect an account

**Several providers do not allow their subscription logins to be used in other tools, and they can suspend accounts for it.** This covers the local proxy, and for some providers also storing or switching logins. An API key from the provider does not have this problem. Read the rules for the accounts you use:

| Provider | What the provider says | Source |
|---|---|---|
| Anthropic (Claude) | Other developers may not collect or store Claude.ai logins, or route requests through Free, Pro, Max or Ultra plans | [Legal and compliance](https://code.claude.com/docs/en/legal-and-compliance), [Usage policy](https://www.anthropic.com/legal/aup) |
| OpenAI (ChatGPT, Codex) | Apps that use Sign in with ChatGPT may not rotate accounts, get around limits or offer general API access. VibeRouter uses the Codex sign-in, which those terms do not mention | [Sign in with ChatGPT terms](https://openai.com/policies/sign-in-with-chatgpt-terms/) |
| Google Antigravity | Logins may not be used directly in other software | [Terms](https://antigravity.google/terms) |
| Google Gemini CLI | Other software may not use the services behind Gemini CLI | [Terms and privacy](https://geminicli.com/docs/resources/tos-privacy/) |
| Kiro | Requests may not be routed outside Kiro's own apps by other tools | [FAQ](https://kiro.dev/faq/) |
| Z.AI coding plan | Works only in the tools Z.AI supports, and may not be passed on to others | [Subscription terms](https://docs.z.ai/legal-agreement/subscription-terms), [Usage policy](https://docs.z.ai/devpack/usage-policy) |
| OpenCode Go | Several accounts may not be used to get around limits | [Terms](https://opencode.ai/legal/terms-of-service) |
| Kimi | Tools may not hide which client they are | [Community guidelines](https://www.kimi.com/code/docs/en/kimi-code/community-guidelines.html) |
| Cursor | Data may not be extracted from the service | [Terms](https://cursor.com/terms-of-service) |

This is a summary from December 2026, not legal advice. The providers' own pages decide, and they change.

## Install

You need macOS 13 or later. Download the disk image for your Mac from [Releases](https://github.com/Geekyshubham/VibeRouter/releases), open it and drag VibeRouter to Applications. [INSTALLATION.md](INSTALLATION.md) covers what to do if macOS blocks it, updates, building from source and removing it.

There is no Windows download. The code for a small Windows version is in this repository, and [INSTALLATION.md](INSTALLATION.md#windows) explains how to build it.

## Use

1. Open VibeRouter. Its icon appears in the menu bar.
2. Click the icon, open **Settings** and add an account. VibeRouter can import the logins of apps you already use.
3. Click the icon at any time to see your limits.

To give your coding apps every model of your accounts, open **Settings**, then **Apps**, and click **Connect All**. It sets up Claude Code, T3 Code, Codex, OpenCode, Gemini CLI and Droid, and new models appear in them by themselves. VibeRouter keeps a copy of the tool's settings first. Step-by-step guides: [Factory](FACTORY_SETUP.md), [Amp](AMPCODE_SETUP.md).

The proxy listens only on this Mac, at `http://localhost:8317`, and asks for a key that is different on every Mac. A tool you set up by hand needs that key. This copies it:

```bash
pbcopy < ~/.cli-proxy-api/local-api-key.txt
```

### Use a VibeRouter server

VibeRouter can run all day on a Raspberry Pi or another Linux computer. That one is then your VibeRouter, and the Mac app is its client: it sets up the apps on the Mac and gives them the models of the server.

1. Open **Settings**, then **Server**.
2. Enter the address of the server's console and the key you sign in there with. The address must start with `https`.
3. Click **Connect**, then connect your coding apps under **Apps**.

While the server is on, it answers every request, and the app shows its limits. When the server is off, this Mac answers your apps with the same accounts, and they keep the server's list of models. Accounts you add or remove on either one change on both.

Apps that are already connected keep their settings: they still use `http://localhost:8317` with this Mac's key. GitHub Copilot and Cursor accounts stay on the Mac.

A login that Claude Code on this Mac renews is shared without its refresh token. If the Mac is off for some hours, the server needs a sign-in of its own for that account.

### Codex and Gemini CLI

Connecting them leaves `codex` and `gemini` with your own sign-in. To use VibeRouter, run `codex --profile viberouter` or `gemini-viberouter`.

### Claude Code

Connecting Claude Code adds a second command, `claude-viberouter`. It uses the proxy and keeps its own sessions in `~/.claude-viberouter`. The normal `claude` command is not changed.

In auto mode, `claude-viberouter` checks actions with Claude Code's local safety check, because translated models such as Kiro and GPT cannot return Anthropic's own verdict. These checks use your plan's tokens. With a Claude account you can use Anthropic's check instead:

```bash
CLAUDE_CODE_AUTO_MODE_SERVER=1 claude-viberouter --permission-mode auto
```

Anthropic explains [how these checks are billed](https://code.claude.com/docs/en/auto-mode-classifier-billing).

## Privacy

There is no VibeRouter server, no analytics and no crash reporting. Your logins stay on your Mac. [PRIVACY.md](PRIVACY.md) lists what the app reads, changes, stores and contacts.

## Help

Report a problem in [Issues](https://github.com/Geekyshubham/VibeRouter/issues). Never paste tokens, keys or files from `~/.cli-proxy-api` there. Report security problems privately, as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE). © 2025 Automaze, Ltd. © 2026 Geekyshubham. The app includes other open source software; its notices are in About VibeRouter.

VibeRouter is not made, endorsed or supported by any AI provider. Product names and logos belong to their owners.
