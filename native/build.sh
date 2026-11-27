#!/bin/sh
# Builds "MR Radar.app", a menu bar app that runs mr-radar.2m.py without SwiftBar.
# Usage: native/build.sh [--install]   (--install copies the app to ~/Applications and opens it)
set -eu
cd "$(dirname "$0")/.."

APP="build/MR Radar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -target arm64-apple-macos13 \
    -o "$APP/Contents/MacOS/MRRadar" native/MRRadar.swift
cp -p mr-radar.2m.py "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>MR Radar</string>
    <key>CFBundleDisplayName</key><string>MR Radar</string>
    <key>CFBundleIdentifier</key><string>com.github.kevalo-be.mr-radar</string>
    <key>CFBundleExecutable</key><string>MRRadar</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

"$APP/Contents/MacOS/MRRadar" --selftest
./mr-radar.2m.py --selftest
codesign --force --sign - "$APP"
echo "built $APP"

if [ "${1:-}" = "--install" ]; then
    pkill -x MRRadar || true
    rm -rf "$HOME/Applications/MR Radar.app"
    mkdir -p "$HOME/Applications"
    cp -R "$APP" "$HOME/Applications/"
    open "$HOME/Applications/MR Radar.app"
    echo "installed ~/Applications/MR Radar.app"
fi
