#!/bin/bash
# Signs a built VibeRouter.app. Runs nothing from the app, so a release can build it without
# access to the certificate and sign it elsewhere.
# usage: sign-app.sh <app> <identity>    ("-" signs ad-hoc)
set -euo pipefail

APP="${1:?usage: sign-app.sh <app> <identity>}"
IDENTITY="${2:?usage: sign-app.sh <app> <identity>}"

xattr -cr "$APP"
if [ "$IDENTITY" = "-" ]; then
    echo "==> Signing ad-hoc: this copy runs on this Mac, but others will block it"
    codesign --force --deep --sign - "$APP"
else
    echo "==> Signing with $IDENTITY"
    # Inside out, because each signature covers what it contains. None of these need an
    # exception to the hardened runtime; the backend is plain Go without cgo.
    SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
    for item in \
        "$SPARKLE/Versions/B/XPCServices/Installer.xpc" \
        "$SPARKLE/Versions/B/XPCServices/Downloader.xpc" \
        "$SPARKLE/Versions/B/Autoupdate" \
        "$SPARKLE/Versions/B/Updater.app" \
        "$SPARKLE" \
        "$APP/Contents/Resources/cli-proxy-api-plus" \
        "$APP"
    do
        keep=()
        # Sparkle's downloader is sandboxed by its own entitlements.
        [[ "$item" != *Downloader.xpc ]] || keep=(--preserve-metadata=entitlements)
        codesign --force --sign "$IDENTITY" --options runtime --timestamp ${keep[@]+"${keep[@]}"} "$item"
    done
fi
codesign --verify --deep --strict "$APP"
