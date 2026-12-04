#!/bin/zsh
# Builds build/Caffeinater.app (release, stripped, ad-hoc signed).
set -euo pipefail

ROOT="${0:A:h:h}"
APP="$ROOT/build/Caffeinater.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

swiftc -O -swift-version 5 -target arm64-apple-macos12 \
    -o "$APP/Contents/MacOS/Caffeinater" "$ROOT/src/main.swift"
strip -x "$APP/Contents/MacOS/Caffeinater"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Caffeinater</string>
    <key>CFBundleIdentifier</key><string>local.caffeinater</string>
    <key>CFBundleName</key><string>Caffeinater</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>12.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"
echo "Built $APP"
