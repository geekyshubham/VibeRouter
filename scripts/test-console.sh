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
cat > "$WORK/config.yaml" <<YAML
host: "127.0.0.1"
port: $PORT
auth-dir: "$WORK/home/auth"
api-keys: ["console-test-client"]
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
node "$ROOT/management-ui/uitest/run-ui-tests.mjs" "$PORT" "$KEY"
