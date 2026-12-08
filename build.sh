#!/bin/bash

# YouTube Ad Skipper v9 - Build Script

set -e
cd "$(dirname "$0")"

APP=build/YouTubeAdSkipper.app

echo "🔨 Building YouTube Ad Skipper v9..."

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"

cp YouTubeAdSkipper/Info.plist "$APP/Contents/"

swiftc \
    -O \
    -swift-version 5 \
    -o "$APP/Contents/MacOS/YouTubeAdSkipper" \
    -target arm64-apple-macos12.0 \
    -sdk "$(xcrun --show-sdk-path)" \
    -framework Cocoa \
    -framework Quartz \
    -framework ApplicationServices \
    YouTubeAdSkipper/main.swift \
    YouTubeAdSkipper/AppDelegate.swift

# Sign the whole bundle (ad-hoc) so macOS ties permissions to this bundle ID.
codesign --force --sign - --identifier com.emikuszewski.YouTubeAdSkipper "$APP"

echo ""
echo "✅ Build complete: $APP"
echo ""
echo "To install:"
echo "  1. Quit the running app (menu bar icon → Quit), then:"
echo "     rm -rf /Applications/YouTubeAdSkipper.app"
echo "     mv $APP /Applications/"
echo ""
echo "  2. In Chrome: View → Developer → Allow JavaScript from Apple Events"
echo ""
echo "  3. Open the app — it appears in your menu bar. Grant Accessibility"
echo "     permission, and click OK when asked to let it control Chrome."
echo ""
echo "  Note: after a rebuild, macOS may require re-enabling Accessibility"
echo "  (remove and re-add the app in Privacy & Security → Accessibility)."
echo ""
