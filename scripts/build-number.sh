#!/bin/bash
# Prints the CFBundleVersion for a version, so that a newer version always has a higher number.
# Sparkle offers an update only when this number rises. It used to be the commit count, which
# drops in a shallow clone or after the history is cleaned up.
#   1.5.0-rc.2 -> 1050002    1.5.0 -> 1050099    1.5.1 -> 1050199
set -euo pipefail

VERSION="${1:?usage: build-number.sh <version>}"
if ! [[ "$VERSION" =~ ^([0-9]+)\.([0-9]{1,2})\.([0-9]{1,2})(-[a-z]+\.([0-9]{1,2}))?$ ]]; then
  echo "Not a version this project can number: '$VERSION' (want 1.2.3 or 1.2.3-rc.1)" >&2
  exit 1
fi
# 10# because a part such as 08 would otherwise be read as octal.
PRE="${BASH_REMATCH[5]:-99}"
if [ -n "${BASH_REMATCH[4]}" ] && [ "$((10#$PRE))" -ge 99 ]; then
  echo "Pre-release number must be below 99: '$VERSION'" >&2
  exit 1
fi
echo "$((10#${BASH_REMATCH[1]} * 1000000 + 10#${BASH_REMATCH[2]} * 10000 + 10#${BASH_REMATCH[3]} * 100 + 10#$PRE))"
