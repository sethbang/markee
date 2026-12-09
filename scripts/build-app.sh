#!/usr/bin/env bash
# Build the signed Markee.app bundle: vendor + release binaries + icons +
# Quick Look extensions, then sign. `just app` runs this; the release job calls
# it directly so the signing job needs no third-party tool such as `just`.
#
# Usage: scripts/build-app.sh   (run from anywhere; builds <repo>/Markee.app)

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP=Markee.app
BUILD=.build/release

./scripts/fetch-vendor.sh
swift build -c release
./scripts/build-icon.sh

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/Markee" "$APP/Contents/MacOS/Markee"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Resources/DocIcon.icns "$APP/Contents/Resources/DocIcon.icns"
cp -R Resources/web "$APP/Contents/Resources/"
cp -R Resources/cli "$APP/Contents/Resources/"
cp "Resources/Support Markee.md" "$APP/Contents/Resources/Support Markee.md"
cp LICENSE "$APP/Contents/Resources/LICENSE"
cp THIRD-PARTY-NOTICES.md "$APP/Contents/Resources/THIRD-PARTY-NOTICES.md"

for ext in Preview Thumbnail; do
    APPEX="$APP/Contents/PlugIns/QuickLook$ext.appex"
    mkdir -p "$APPEX/Contents/MacOS" "$APPEX/Contents/Resources"
    cp "$BUILD/MarkeeQuickLook$ext" "$APPEX/Contents/MacOS/MarkeeQuickLook$ext"
    cp "Resources/QuickLook$ext-Info.plist" "$APPEX/Contents/Info.plist"
    cp -R Resources/web "$APPEX/Contents/Resources/"
done

./scripts/sign-app.sh "$APP"
echo "Built $APP (not installed — run \`just install\` to replace /Applications/$APP)"
