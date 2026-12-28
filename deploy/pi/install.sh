#!/bin/bash
# Install or update VibeRouter on a 64-bit Raspberry Pi. Usage: sudo ./install.sh <viberouter-linux-arm64>
set -euo pipefail

BINARY="${1:?usage: sudo ./install.sh <viberouter-linux-arm64>}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOME_DIR=/var/lib/viberouter
CONFIG="$HOME_DIR/config.yaml"
KEYS="$HOME_DIR/keys.txt"

[ "$(id -u)" = 0 ] || { echo "Run this with sudo." >&2; exit 1; }
[ "$(uname -m)" = aarch64 ] || { echo "This needs the 64-bit Raspberry Pi OS." >&2; exit 1; }

apt-get update -qq
apt-get install -y -qq ca-certificates openssl poppler-utils

id viberouter >/dev/null 2>&1 || useradd --system --home-dir "$HOME_DIR" --shell /usr/sbin/nologin viberouter
install -d -m 700 -o viberouter -g viberouter "$HOME_DIR" "$HOME_DIR/accounts"
install -m 755 "$BINARY" /usr/local/bin/viberouter
install -m 644 "$HERE/viberouter.service" /etc/systemd/system/viberouter.service

PUBLIC_HOST=""
if command -v tailscale >/dev/null; then
  PUBLIC_HOST="$(tailscale status --json 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))' 2>/dev/null || true)"
fi
[ -n "$PUBLIC_HOST" ] || { echo "Sign in to Tailscale first (sudo tailscale up), then run this again." >&2; exit 1; }

if [ ! -e "$CONFIG" ]; then
  umask 077
  DEVICE_KEY="vr-$(openssl rand -hex 24)"
  ADMIN_KEY="$(openssl rand -hex 24)"
  cat > "$CONFIG" <<YAML
host: "127.0.0.1"
public-host: "$PUBLIC_HOST"
port: 8317
auth-dir: "$HOME_DIR/accounts"
api-keys:
  - "$DEVICE_KEY"
remote-management:
  allow-remote: false
  secret-key: "$ADMIN_KEY"
YAML
  printf 'API key for your devices: %s\nConsole key: %s\n' "$DEVICE_KEY" "$ADMIN_KEY" > "$KEYS"
  chown viberouter:viberouter "$CONFIG"
  chown root:root "$KEYS"
fi

systemctl daemon-reload
systemctl enable --quiet viberouter
systemctl restart viberouter
for _ in $(seq 1 40); do
  (exec 3<>/dev/tcp/127.0.0.1/8317) 2>/dev/null && READY=1 && break
  sleep 0.25
done
[ "${READY:-}" = 1 ] || { journalctl -u viberouter -n 30 --no-pager >&2; exit 1; }

tailscale serve --bg 8317
echo "VibeRouter is ready at https://$PUBLIC_HOST for your Tailscale devices."
echo "Your keys: sudo cat $KEYS"
