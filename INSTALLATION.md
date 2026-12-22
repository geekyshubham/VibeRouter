# Install, update and remove VibeRouter

VibeRouter needs macOS 13 or later, on Apple silicon or Intel.

## Install

1. Open [Releases](https://github.com/Geekyshubham/VibeRouter/releases) and download the file for your Mac: `VibeRouter-arm64.dmg` for Apple silicon (M1 and later), or `VibeRouter-x86_64.dmg` for Intel. Apple menu > About This Mac shows which one you have.
2. Open the disk image and drag **VibeRouter** to **Applications**.
3. Open VibeRouter from Applications. Its icon appears in the menu bar.

To check a download, put the `.sha256` file next to it and run `shasum -a 256 -c VibeRouter-arm64.dmg.sha256` in that folder.

### If macOS says it cannot check VibeRouter

Versions up to 1.4.0 were not checked by Apple, so macOS blocks them. Later releases should open normally. If one does not, download it again from the page above before you go on.

To open a copy you trust:

1. Try to open VibeRouter once, then close the message.
2. Open **System Settings > Privacy & Security** and scroll to **Security**.
3. Click **Open Anyway** next to VibeRouter and enter your Mac password. The button is there for about an hour after step 1.

[Apple describes the same steps](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unknown-developer-mh40616/mac). Control-clicking the app no longer works on macOS 15 and later.

## Update

VibeRouter looks for a new version once a day. **Check for Updates** does it right away. Copies from the Releases page install the update themselves. Copies built from source show a link to the download page.

If you used VibeProxy or an early VibeRouter, version 1.5.0 copies your settings and usage history the first time it opens. It does not change or remove the old app.

## Command line

```bash
/Applications/VibeRouter.app/Contents/MacOS/CLIProxyMenuBar cli install-cli
```

This adds `~/.local/bin/viberouter`. If the command is not found, add `export PATH="$HOME/.local/bin:$PATH"` to `~/.zshrc` and open a new terminal window. [docs/CLI.md](docs/CLI.md) lists the commands.

## Build from source

You need the Xcode command line tools (`xcode-select --install`), [Go](https://go.dev/dl/) 1.26 or later and [Node.js](https://nodejs.org) 22 or later.

```bash
git clone --depth 1 https://github.com/Geekyshubham/VibeRouter.git
cd VibeRouter
make app
```

`--depth 1` skips more than 1 GB of old history. The first build also builds the backend and takes several minutes. `make install` puts the app in Applications, and `make help` lists the rest. An app you build yourself opens on your Mac, but other Macs block it.

## Remove

1. In **Settings**, disconnect the tools you connected and use the uninstall section. This takes VibeRouter out of the tools' settings. If you delete the app first, tools can be left pointing at a proxy that is gone.
2. Quit VibeRouter and move it from Applications to the Trash.
3. Delete what is left. **The first folder holds your saved logins, and deleting it signs those accounts out of VibeRouter.**

| What | Where |
|---|---|
| Logins, keys and proxy settings | `~/.cli-proxy-api` |
| Usage history and app copies | `~/Library/Application Support/VibeRouter` |
| Logs | `~/Library/Logs/VibeRouter` |
| Cached numbers | `~/Library/Caches/VibeRouter` and `~/Library/Caches/com.viberouter.app` |
| Preferences | run `defaults delete com.viberouter.app` |
| Command line tool | `~/.local/bin/viberouter` |
| Claude Code through the proxy | `~/bin/claude-viberouter`, `~/.local/bin/claude-viberouter`, `~/.claude-viberouter`, `~/.claude/settings.viberouter.json` |
| Codex and Gemini CLI through the proxy | `~/.codex/viberouter.config.toml`, `~/bin/gemini-viberouter`, `~/.local/bin/gemini-viberouter`, `~/.gemini-viberouter` |
| Launch at login | System Settings > General > Login Items |

If a tool still tries to use VibeRouter, look for `localhost:8317` in its settings and remove that entry: `~/.codex/config.toml`, `~/.config/opencode/opencode.json`, `~/.gemini/settings.json`, `~/.factory/config.json` or `~/.config/amp/settings.json`. VibeRouter's copy of the earlier settings is next to each file and ends in `.viberouter-bak`.

Other programs based on CLIProxyAPI also use `~/.cli-proxy-api`. Keep that folder if you use one.

## Windows

Nobody publishes or tests a Windows download. On a Mac with Go and Node.js you can build one:

```bash
./scripts/build-windows.sh          # dist/VibeRouter-windows-amd64.zip
./scripts/build-windows.sh arm64    # Windows on ARM
```

It has the proxy and its management console, not the usage panel. Tools connect to `http://127.0.0.1:8318/v1`. `README.txt` in the zip explains the rest. The program is not signed, so Windows warns before it opens.
