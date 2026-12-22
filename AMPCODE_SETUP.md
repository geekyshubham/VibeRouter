# Use Amp with VibeRouter

This sends Amp's model requests through the proxy on your Mac, so they use the accounts and keys you added to VibeRouter.

**Read [Before you connect an account](README.md#before-you-connect-an-account) first.** Several providers do not allow their subscription logins to be used this way, and they can suspend accounts for it. API keys do not have this problem.

## Set it up

1. [Install VibeRouter](INSTALLATION.md) and add at least one account in **Settings**.
2. Point Amp at VibeRouter. This changes one setting and keeps the rest:

   ```bash
   python3 - <<'PY'
   import json, pathlib, shutil
   path = pathlib.Path.home() / ".config/amp/settings.json"
   path.parent.mkdir(parents=True, exist_ok=True)
   settings = {}
   if path.exists():
       shutil.copy2(path, path.with_name(path.name + ".backup"))
       settings = json.loads(path.read_text())
   settings["amp.url"] = "http://localhost:8317"
   path.write_text(json.dumps(settings, indent=2) + "\n")
   PY
   ```

   If it reports a JSON error, the file has comments or a mistake in it and was not changed. Open it and add `"amp.url": "http://localhost:8317"` yourself.
3. Add your Amp key as an access key: copy it from [ampcode.com/settings](https://ampcode.com/settings), open the console from VibeRouter's settings, and add it under **Access keys**. Amp sends this key with every model request, and VibeRouter answers only keys it knows.
4. Run `amp login` while VibeRouter is running. Your browser opens ampcode.com.
5. Try it: `amp "Say hello"`.

## Where Amp's requests go

| Request | Goes to |
|---|---|
| Model requests for a provider you added | That provider, from your Mac |
| Sign-in, threads and account settings | ampcode.com, through VibeRouter |

VibeRouter sends Amp's traffic to ampcode.com only while `amp.url` in Amp's settings points to VibeRouter. If no account can serve a model, the request fails with a message. It is not sent to Amp's paid credits instead.

To choose which providers Amp can use, turn providers on or off in **Settings**. You stay signed in to the ones you turn off.

## If something goes wrong

| Problem | What to do |
|---|---|
| No account available for a model | Add or turn on an account for that provider in **Settings** |
| An account asks for a new sign-in | Open **Settings** and sign in to that account again |
| `amp login` does not finish | Check that VibeRouter is running, then run it again |
| The key is refused | See below |

Model requests are refused when the console does not list the key Amp uses now. `amp login` can give you a new one. Add it under **Access keys** in the console.

## Stop using VibeRouter

Remove the `amp.url` line from `~/.config/amp/settings.json`. Amp then talks to ampcode.com directly.

More about Amp: [Amp manual](https://ampcode.com/manual).
