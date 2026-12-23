#!/bin/bash
# Builds ArsenalIsland.app next to this script.
set -euo pipefail
cd "$(dirname "$0")"
APP="ArsenalIsland.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -target "$(uname -m)-apple-macos14.0" -o "$APP/Contents/MacOS/ArsenalIsland" ArsenalIsland.swift
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Arsenal Island</string>
  <key>CFBundleIdentifier</key><string>io.github.topraaman.arsenal-island</string>
  <key>CFBundleExecutable</key><string>ArsenalIsland</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "Built $(pwd)/$APP"
