#!/bin/bash
# Builds src/Sources/Resources/cli-proxy-api-plus when it is missing, was built for another
# processor, or is older than its source. The binary is not in git.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARCH="${1:-$(uname -m)}"
BINARY="$PROJECT_DIR/src/Sources/Resources/cli-proxy-api-plus"

reason=""
if [ ! -f "$BINARY" ]; then
  reason="it is missing"
elif ! lipo -archs "$BINARY" 2>/dev/null | grep -qw "$ARCH"; then
  reason="it was not built for $ARCH"
else
  # Tests do not end up in the binary, and the embedded console is written by the build itself.
  newer="$(find "$PROJECT_DIR/third_party/CLIProxyAPI" "$PROJECT_DIR/management-ui" "$PROJECT_DIR/scripts/build-cliproxy-plus.sh" \
    \( -name node_modules -o -name dist -o -name uitest \) -prune -o \
    -type f -newer "$BINARY" ! -name '*_test.go' ! -name management.html ! -name '*.md' ! -name '.DS_Store' -print -quit)"
  [ -z "$newer" ] || reason="${newer#"$PROJECT_DIR"/} is newer"
fi

if [ -z "$reason" ]; then
  echo "The backend is up to date."
  exit 0
fi
echo "Building the backend, because $reason."
for tool in go npm; do
  command -v "$tool" >/dev/null || { echo "Building the backend needs $tool. Install Go and Node.js, then try again." >&2; exit 1; }
done
"$PROJECT_DIR/scripts/build-cliproxy-plus.sh" "$ARCH" "$BINARY"
