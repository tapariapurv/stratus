#!/bin/sh
# Builds Stratus.app next to this script. Requires Xcode command line tools.
set -e
cd "$(dirname "$0")"
APP=Stratus.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos13" Stratus.swift -o "$APP/Contents/MacOS/Stratus"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Stratus</string>
<key>CFBundleIdentifier</key><string>local.stratus</string>
<key>CFBundleName</key><string>Stratus</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>${VERSION:-1.0}</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSHumanReadableCopyright</key><string>Original work. Not affiliated with Cloudy, Apple, Google, Dropbox, Microsoft or Box.</string>
</dict></plist>
EOF
codesign -s - --force "$APP"
echo "Built $APP"
