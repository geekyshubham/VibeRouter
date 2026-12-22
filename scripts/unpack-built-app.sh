#!/bin/bash
# Takes VibeRouter.app, and nothing else, out of the archive made by the build job. That job runs
# package code, so the job with the signing certificate must not let its output touch anything else.
#
# Usage: scripts/unpack-built-app.sh <archive.zip>     (leaves ./VibeRouter.app)
set -euo pipefail

ARCHIVE="${1:?usage: unpack-built-app.sh <archive.zip>}"
APP="VibeRouter.app"
fail() { echo "::error::$1" >&2; exit 1; }

[ ! -e "$APP" ] && [ ! -L "$APP" ] || fail "$APP already exists here."

# Checked before unpacking: every entry stays inside the app.
names="$(zipinfo -1 "$ARCHIVE")"
if grep -qE '(^/|(^|/)\.\.(/|$)|\\)' <<<"$names" || grep -qvE "^(__MACOSX/)?(\._)?$APP(/|\$)" <<<"$names"; then
  fail "The archive contains files outside $APP."
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
ditto -x -k "$ARCHIVE" "$work"
[ -d "$work/$APP" ] && [ ! -L "$work/$APP" ] || fail "The archive has no $APP."

# Frameworks use relative links inside the bundle. A link out of it would sign or package something else.
root="$(cd "$work/$APP" && pwd -P)"
while IFS= read -r -d '' link; do
  target="$(readlink "$link")"
  case "$target" in /*) fail "The app contains a link to $target." ;; esac
  # A folder is entered, because a target ending in ".." has a parent inside the app and still leaves it.
  if [ -d "$link" ]; then folder="$target"; else folder="$(dirname "$target")"; fi
  resolved="$(cd "$(dirname "$link")" && cd "$folder" 2>/dev/null && pwd -P)" || fail "The app contains a broken link."
  case "$resolved/" in "$root"/*) ;; *) fail "The app contains a link that leaves it." ;; esac
done < <(find "$root" -type l -print0)

mv "$work/$APP" "$APP"
