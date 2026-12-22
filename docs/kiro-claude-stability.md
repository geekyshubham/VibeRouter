# How VibeRouter talks to Kiro

For people who work on the code. Models that start with `kiro/` are handled in the app (`KiroDirectProvider.swift`), not in the Go backend. It translates between Anthropic's Messages format and Kiro's own.

## Accounts

- Every request looks for the Kiro CLI login and every enabled `kiro-*.json` account, so new accounts join without a restart. The same login is used only once.
- The account that last served a model is tried first (`KiroAccountPool`).
- If an account fails before the reply has started, the next one gets the same request. The model never changes, and no other provider is used.
- An account rests after a failure: 30 minutes when it has no credit or its login is refused, 12 hours when it lacks the model (for that model only), and a minute for short-lived errors. A refused login is renewed once first.
- Once text or a tool call has reached the client, a failure ends the reply. Sending it again could run a tool twice.
- The Kiro CLI login and accounts added in VibeRouter are renewed separately, and one never replaces the other.

## What is sent

- System messages come first, in the order they were sent. Kiro has no field for them.
- Images are sent once, scaled down if needed. PDFs and text documents are sent as text, because Kiro does not accept files.
- An attachment that cannot be read in the newest message is refused with a reason. An older one is replaced by a note, so one bad file does not block the conversation.
- Kiro has no setting for temperature, `top_p` or `top_k`. A request that changes one is refused instead of being answered with other settings.
- `max_tokens` and stop sequences are applied by VibeRouter while the reply arrives. The token count for `max_tokens` is an estimate.
- `tool_choice` is applied by offering only the allowed tools and asking for one.
- A conversation that is too long loses its oldest turns first. System messages, the newest turn and an open tool call with its result are kept.

## What comes back

- Text is passed on as it arrives. While Kiro is silent, a ping goes out every ten seconds.
- An error before the first text is a normal HTTP error with a plain message. After that it is an error event in the stream.
- A stream that is cut off, or a tool call without its end, is an error. It is never treated as complete.
- If the client disconnects, the request to Kiro is cancelled.

## Tests

`python3 scripts/verify-kiro-stability.py` runs offline with made-up accounts. `python3 scripts/verify-account-isolation.py KiroRequestTests KiroHistoryRepairTests` covers translation. `src/Verification/verify-kiro-live.py` sends real requests and uses Kiro credits, so it runs only by hand.
