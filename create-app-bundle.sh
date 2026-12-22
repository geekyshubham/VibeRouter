#!/bin/bash
# Builds VibeRouter.app in the repository root.
#
#   TARGET_ARCH           arm64 or x86_64. Defaults to this Mac.
#   APP_VERSION           Defaults to the version in src/Info.plist.
#   CODESIGN_IDENTITY     Defaults to the first Developer ID in the keychain. "-" signs ad-hoc.
#   SPARKLE_FEED_URL      With SPARKLE_PUBLIC_ED_KEY, the app installs its own updates.
#   SPARKLE_PUBLIC_ED_KEY Without them it links to the download page instead.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$PROJECT_DIR/src"
# Also named in Makefile, scripts/build-release-artifacts.sh and .github/workflows/release.yml.
APP_NAME="VibeRouter"
APP_DIR="$PROJECT_DIR/$APP_NAME.app"
RESOURCES="$APP_DIR/Contents/Resources"
PLIST="$APP_DIR/Contents/Info.plist"
TARGET_ARCH="${TARGET_ARCH:-$(uname -m)}"
FEED_URL="${SPARKLE_FEED_URL:-}"
PUBLIC_KEY="${SPARKLE_PUBLIC_ED_KEY:-}"

if [ -n "$FEED_URL$PUBLIC_KEY" ] && { [ -z "$FEED_URL" ] || [ -z "$PUBLIC_KEY" ]; }; then
    echo "Set both SPARKLE_FEED_URL and SPARKLE_PUBLIC_ED_KEY, or neither." >&2
    exit 1
fi

VERSION="${APP_VERSION:-$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$SRC_DIR/Info.plist")}"
VERSION="${VERSION#v}"
BUILD_NUMBER="$("$PROJECT_DIR/scripts/build-number.sh" "$VERSION")"

echo "==> VibeRouter $VERSION (build $BUILD_NUMBER) for $TARGET_ARCH"
"$PROJECT_DIR/scripts/ensure-backend.sh" "$TARGET_ARCH"

echo "==> Building the app"
SWIFT_BUILD=(swift build --package-path "$SRC_DIR" -c release --arch "$TARGET_ARCH")
"${SWIFT_BUILD[@]}"
BUILD_DIR="$("${SWIFT_BUILD[@]}" --show-bin-path)"

echo "==> Assembling the bundle"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$RESOURCES" "$APP_DIR/Contents/Frameworks"
cp "$BUILD_DIR/CLIProxyMenuBar" "$APP_DIR/Contents/MacOS/"
# The executable runs as the command line tool when it is started under this name.
ln -s "CLIProxyMenuBar" "$APP_DIR/Contents/MacOS/viberouter"
install_name_tool -add_rpath "@loader_path/../Frameworks" "$APP_DIR/Contents/MacOS/CLIProxyMenuBar"
cp -R "$SRC_DIR/Sources/Resources/" "$RESOURCES/"
cp -R "$BUILD_DIR/Sparkle.framework" "$APP_DIR/Contents/Frameworks/"
cp "$PROJECT_DIR/LICENSE" "$RESOURCES/LICENSE.txt"
"$PROJECT_DIR/scripts/generate-third-party-notices.py" "$RESOURCES/THIRD_PARTY_NOTICES.txt"
echo -n "APPL????" > "$APP_DIR/Contents/PkgInfo"

cp "$SRC_DIR/Info.plist" "$PLIST"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$PLIST"
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$PLIST"
if [ -n "$FEED_URL" ]; then
    plutil -replace SUFeedURL -string "$FEED_URL" "$PLIST"
    plutil -replace SUPublicEDKey -string "$PUBLIC_KEY" "$PLIST"
    plutil -replace SUEnableAutomaticChecks -bool true "$PLIST"
    plutil -replace SUScheduledCheckInterval -integer 86400 "$PLIST"
    # The feed is signed too, so nobody can offer an old or altered release by editing it.
    plutil -replace SUVerifyUpdateBeforeExtraction -bool true "$PLIST"
    plutil -replace SURequireSignedFeed -bool true "$PLIST"
    echo "    Updates from $FEED_URL"
else
    echo "    No update feed: the app links to the download page instead"
fi

CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application[^"]*\)".*/\1/p' | head -1)}"
xattr -cr "$APP_DIR"
if [ -n "$CODESIGN_IDENTITY" ] && [ "$CODESIGN_IDENTITY" != "-" ]; then
    echo "==> Signing with $CODESIGN_IDENTITY"
    # Inside out, because each signature covers what it contains. None of these need an
    # exception to the hardened runtime; the backend is plain Go without cgo.
    SPARKLE="$APP_DIR/Contents/Frameworks/Sparkle.framework"
    for item in \
        "$SPARKLE/Versions/B/XPCServices/Installer.xpc" \
        "$SPARKLE/Versions/B/XPCServices/Downloader.xpc" \
        "$SPARKLE/Versions/B/Autoupdate" \
        "$SPARKLE/Versions/B/Updater.app" \
        "$SPARKLE" \
        "$RESOURCES/cli-proxy-api-plus" \
        "$APP_DIR"
    do
        keep=()
        # Sparkle's downloader is sandboxed by its own entitlements.
        [[ "$item" != *Downloader.xpc ]] || keep=(--preserve-metadata=entitlements)
        codesign --force --sign "$CODESIGN_IDENTITY" --options runtime --timestamp ${keep[@]+"${keep[@]}"} "$item"
    done
else
    echo "==> Signing ad-hoc: this copy runs on this Mac, but others will block it"
    codesign --force --deep --sign - "$APP_DIR"
fi
codesign --verify --deep --strict "$APP_DIR"

echo "==> Built $APP_DIR"
