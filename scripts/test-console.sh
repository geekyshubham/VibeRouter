#!/bin/bash
# Builds the console and runs its browser tests against a throwaway backend, on its own port and
# in its own home folder. Needs Go, Node.js and `npx playwright install chromium`.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT="${PORT:-18451}"
KEY="console-test-key-$RANDOM$RANDOM"
WORK="$(mktemp -d)"
SERVER=""
EMBEDDED="$ROOT/third_party/CLIProxyAPI/internal/managementasset/management.html"
cleanup() {
  [ -z "$SERVER" ] || kill "$SERVER" 2>/dev/null || true
  # Building embeds the console in a tracked file. Leave the checkout as it was.
  [ ! -f "$WORK/management.html" ] || cp "$WORK/management.html" "$EMBEDDED"
  rm -rf "$WORK"
}
trap cleanup EXIT

[ -d "$ROOT/management-ui/node_modules" ] || (cd "$ROOT/management-ui" && npm ci)
(cd "$ROOT/management-ui" && npm run build)
cp "$EMBEDDED" "$WORK/management.html"
cp "$ROOT/management-ui/dist/index.html" "$EMBEDDED"
(cd "$ROOT/third_party/CLIProxyAPI" && CGO_ENABLED=0 go build -o "$WORK/backend" ./cmd/server)

mkdir -p "$WORK/home/auth"
# Made-up accounts for the Accounts page. The proxy address below leads nowhere, so nothing is
# ever sent to a provider.
for kind in claude codex; do
  cat > "$WORK/home/auth/$kind-person@example.com.json" <<JSON
{"type": "$kind", "email": "person@example.com", "access_token": "made-up", "expired": "2099-01-01T00:00:00Z"}
JSON
done
cat > "$WORK/config.yaml" <<YAML
host: "127.0.0.1"
port: $PORT
auth-dir: "$WORK/home/auth"
api-keys: ["console-test-client"]
proxy-url: "http://127.0.0.1:9"
claude-api-key:
  - api-key: "viberouter-kiro" # how the app offers Kiro's models
    base-url: "http://127.0.0.1:9"
    models:
      - {name: "kiro/claude-opus-5.5", alias: "kiro/claude-opus-5.5"}
remote-management:
  allow-remote: false
  secret-key: "$KEY"
YAML
(cd "$WORK" && HOME="$WORK/home" exec ./backend -config "$WORK/config.yaml") > "$WORK/log" 2>&1 &
SERVER=$!
for _ in $(seq 60); do
  curl -fs -o /dev/null "http://127.0.0.1:$PORT/management.html" && break
  kill -0 "$SERVER" 2>/dev/null || break
  sleep 0.5
done
curl -fs -o /dev/null "http://127.0.0.1:$PORT/management.html" || { cat "$WORK/log" >&2; exit 1; }
# Every page against the real backend, then every flow against a pretend one.
node "$ROOT/management-ui/uitest/smoke-readonly.mjs" "$KEY" "http://127.0.0.1:$PORT"
PARTS=()
for part in 1 2 3; do
  PART=$part/3 node "$ROOT/management-ui/uitest/run-ui-tests.mjs" &
  PARTS+=($!)
done
FAILED=0
for pid in "${PARTS[@]}"; do wait "$pid" || FAILED=1; done
exit "$FAILED"
