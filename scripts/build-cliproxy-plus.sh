#!/bin/bash
# Build the custom cli-proxy-api-plus binary WITH the VibeRouter management
# UI embedded, from the vendored CLIProxyAPI fork in third_party/CLIProxyAPI.
#
# This REPLACES the old "download the stock upstream binary" step: the stock
# binary ships the upstream management panel, not ours. Building from the fork
# with our management-ui/dist embedded via go:embed guarantees every release
# carries our UI (favicon, branding, provider icons) and is immune to the
# upstream 3h auto-updater.
#
# Usage:  scripts/build-cliproxy-plus.sh [--clean] <arch> [output_path]
#   --clean: refuse to build with uncommitted changes and reinstall the console's
#            packages from the lockfile, so the build matches its commit.
#   arch: arm64 | amd64 | x86_64 | windows-amd64 | windows-arm64 | linux-arm64
# Darwin output defaults to src/Sources/Resources/cli-proxy-api-plus.
# Windows output defaults to dist/viberouter-<arch>.exe so it cannot replace
# the Mac binary the app bundle ships.
# APP_VERSION sets the version the binary reports. Without it, git describe does.
set -euo pipefail

CLEAN=0
if [ "${1:-}" = "--clean" ]; then
  CLEAN=1
  shift
fi

ARCH_IN="${1:?usage: build-cliproxy-plus.sh [--clean] <arm64|amd64|x86_64|windows-amd64|windows-arm64|linux-arm64> [output_path]}"
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${2:-}"
# Callers may pass a relative path. The go build runs inside the module
# directory, so a relative -o would land in the wrong tree.
if [ -n "$OUT" ] && [ "${OUT#/}" = "$OUT" ]; then
  OUT="$PROJECT_DIR/$OUT"
fi

FORK_DIR="$PROJECT_DIR/third_party/CLIProxyAPI"
UI_DIR="$PROJECT_DIR/management-ui"
EMBED_TARGET="$FORK_DIR/internal/managementasset/management.html"

# Darwin stays the default. A windows- prefix selects GOOS without a second flag.
GOOS="darwin"
case "$ARCH_IN" in
  arm64|aarch64) GOARCH="arm64" ;;
  amd64|x86_64)  GOARCH="amd64" ;;
  windows-amd64|windows-x86_64) GOOS="windows"; GOARCH="amd64" ;;
  windows-arm64) GOOS="windows"; GOARCH="arm64" ;;
  linux-arm64) GOOS="linux"; GOARCH="arm64" ;;
  *) echo "Unknown arch: $ARCH_IN (want arm64|amd64|x86_64|windows-amd64|windows-arm64|linux-arm64)" >&2; exit 1 ;;
esac

if [ -z "$OUT" ]; then
  if [ "$GOOS" = "windows" ]; then
    OUT="$PROJECT_DIR/dist/viberouter-${GOARCH}.exe"
    mkdir -p "$(dirname "$OUT")"
  elif [ "$GOOS" = "linux" ]; then
    OUT="$PROJECT_DIR/dist/viberouter-linux-${GOARCH}"
    mkdir -p "$(dirname "$OUT")"
  else
    OUT="$PROJECT_DIR/src/Sources/Resources/cli-proxy-api-plus"
  fi
fi

# This script rewrites the embedded page and the binary, so a build for a second
# arch must not count those two as uncommitted changes.
CHANGES="$(cd "$PROJECT_DIR" && git status --porcelain -- . \
  ":(exclude)${EMBED_TARGET#"$PROJECT_DIR"/}" \
  ":(exclude)src/Sources/Resources/cli-proxy-api-plus")"
if [ "$CLEAN" = 1 ] && [ -n "$CHANGES" ]; then
  echo "Commit or remove these changes first, or build without --clean:" >&2
  echo "$CHANGES" >&2
  exit 1
fi

VERSION="${APP_VERSION:-$(cd "$PROJECT_DIR" && git describe --tags --always)}"
VERSION="${VERSION#v}"
COMMIT="$(cd "$PROJECT_DIR" && git rev-parse --short=12 HEAD)"
[ -z "$CHANGES" ] || COMMIT="$COMMIT-dirty"
BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

echo "==> Building cli-proxy-api-plus ${VERSION} (${COMMIT}) for ${GOOS}/${GOARCH}"

# 1) Build the single-file management UI (produces management-ui/dist/index.html).
if [ "$CLEAN" = 1 ] || [ ! -d "$UI_DIR/node_modules" ]; then
  echo "==> Installing management-ui deps"
  (cd "$UI_DIR" && npm ci)
fi
echo "==> Building management UI"
(cd "$UI_DIR" && npm run build)

# 2) Embed the fresh dist into the vendored fork, stamped with its own checksum.
#    Go code never contains the stamp, so finding it proves this page is inside.
echo "==> Embedding management.html into vendored fork"
STAMP="viberouter-console sha256:$(shasum -a 256 "$UI_DIR/dist/index.html" | cut -d' ' -f1)"
{ cat "$UI_DIR/dist/index.html"; printf '\n<!-- %s -->\n' "$STAMP"; } > "$EMBED_TARGET"

# 3) Cross-compile the server (CGO off → clean cross-compile, no C deps).
echo "==> go build ./cmd/server"
(cd "$FORK_DIR" && GOOS="$GOOS" GOARCH="$GOARCH" CGO_ENABLED=0 go build -trimpath \
  -ldflags "-X 'main.Version=$VERSION' -X 'main.Commit=$COMMIT' -X 'main.BuildDate=$BUILD_DATE'" \
  -o "$OUT" ./cmd/server)
chmod +x "$OUT"

# 4) Fail loudly if the binary does not carry the page built above.
if ! grep -a -q -F "$STAMP" "$OUT"; then
  echo "::error:: the built binary does not contain the console built from management-ui, so it must not ship" >&2
  exit 1
fi

echo "==> OK: $(file -b "$OUT")"
echo "==> Console: $STAMP"
