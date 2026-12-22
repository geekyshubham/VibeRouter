# Use Factory (Droid) with VibeRouter

This sends Factory's requests through the proxy on your Mac, so they use the accounts and keys you added to VibeRouter.

**Read [Before you connect an account](README.md#before-you-connect-an-account) first.** Several providers do not allow their subscription logins to be used this way, and they can suspend accounts for it. API keys do not have this problem.

## Connect it for me

1. [Install VibeRouter](INSTALLATION.md) and add at least one account in **Settings**.
2. Install [Factory](https://docs.factory.ai/cli) if you have not yet.
3. In VibeRouter's **Settings**, connect **Factory (Droid)**. VibeRouter keeps a copy of `~/.factory/config.json`, then adds the models your accounts offer. Your own custom models stay.
4. Start `droid`, type `/model` and pick a model whose name starts with `VP:`.

VibeRouter keeps this list up to date. Turn models on or off in the **Models** page of the management console.

## Set it up by hand

Copy your key. It is different on every Mac:

```bash
pbcopy < ~/.cli-proxy-api/local-api-key.txt
```

List the models you can use:

```bash
curl -s http://localhost:8317/v1/models -H "Authorization: Bearer $(cat ~/.cli-proxy-api/local-api-key.txt)"
```

Add the ones you want to `custom_models` in `~/.factory/config.json`. Keep entries that are already there. The model names below are examples, so use names from your own list.

```json
{
  "custom_models": [
    {
      "model_display_name": "Claude Opus",
      "model": "claude-opus-5-6",
      "base_url": "http://localhost:8317",
      "api_key": "PASTE-YOUR-KEY-HERE",
      "provider": "anthropic"
    },
    {
      "model_display_name": "GPT (high reasoning)",
      "model": "gpt-6.3-astra(high)",
      "base_url": "http://localhost:8317/v1",
      "api_key": "PASTE-YOUR-KEY-HERE",
      "provider": "openai"
    }
  ]
}
```

- With `"provider": "anthropic"` the address has no `/v1`. With `"provider": "openai"` it ends in `/v1`.
- The key in this file can spend your plans from this Mac. Do not commit or share the file.

GitHub Copilot models are not available. VibeRouter shows Copilot usage only.

## Reasoning

**Claude models:** add `-thinking-` and a number of tokens to the name, for example `claude-sonnet-4-6-thinking-10000`. VibeRouter removes the ending and asks Claude to think for up to that many tokens. It also lets Claude think between tool calls. This is VibeRouter's own notation, not an Anthropic model name.

**GPT models:** add `(low)`, `(medium)`, `(high)` or `(xhigh)` to the name. Not every model has every level.

## If something goes wrong

| Problem | What to do |
|---|---|
| Factory cannot connect | Open VibeRouter and check that the server is running |
| The key is refused | Copy it again with the command above. Older guides used `dummy-not-used`, which no longer works |
| A model is not found | List the models again. It may be turned off in the **Models** page, or its account may be signed out |
| An account asks for a new sign-in | Open **Settings** and sign in to that account again |
| Port 8317 is in use | Quit the other program. VibeRouter names it in **Settings** |

To stop using VibeRouter, disconnect Factory in **Settings**, or remove the entries that contain `localhost:8317`.
