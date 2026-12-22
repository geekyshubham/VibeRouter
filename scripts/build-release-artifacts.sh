#!/bin/bash
# Builds the zip, disk image and checksums for both processors into dist/, to try a release
# locally. Published releases come from .github/workflows/release.yml, which also notarises them.
# Takes the same variables as create-app-bundle.sh.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
OUT_DIR="${OUT_DIR:-dist}"
mkdir -p "$OUT_DIR"

for arch in arm64 x86_64; do
  TARGET_ARCH="$arch" ./create-app-bundle.sh
  name="VibeRouter-$arch"
  rm -f "$OUT_DIR/$name.zip"
  ditto -c -k --sequesterRsrc --keepParent VibeRouter.app "$OUT_DIR/$name.zip"
  ./scripts/make-dmg.sh VibeRouter.app "$OUT_DIR/$name.dmg"
  for file in "$name.zip" "$name.dmg"; do
    (cd "$OUT_DIR" && shasum -a 256 "$file" > "$file.sha256")
  done
done
ls -lh "$OUT_DIR"
