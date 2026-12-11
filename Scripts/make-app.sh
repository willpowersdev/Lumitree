#!/bin/sh
# Builds Lumitree.app in the repo root. macOS only grants Bluetooth to an app whose
# Info.plist says why it wants it, so the bare `swift run` binary works only from a terminal
# that already has Bluetooth access.
set -e
cd "$(dirname "$0")/.."
swift build -c release --product Electricitree
app=Lumitree.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/Electricitree "$app/Contents/MacOS/Lumitree"
# The Mac icon files in the asset catalog are already named the way iconutil wants them.
iconset=$(mktemp -d)/AppIcon.iconset
mkdir "$iconset"
cp Resources/Assets.xcassets/AppIcon.appiconset/icon_*.png "$iconset/"
iconutil -c icns -o "$app/Contents/Resources/AppIcon.icns" "$iconset"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Lumitree</string>
    <key>CFBundleDisplayName</key><string>Lumitree</string>
    <key>CFBundleIdentifier</key><string>local.electricitree</string>
    <key>CFBundleExecutable</key><string>Lumitree</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSBluetoothAlwaysUsageDescription</key><string>Lumitree controls the light strands over Bluetooth.</string>
    <key>NSLocalNetworkUsageDescription</key><string>Lumitree reaches the light strands through the bridge on your network.</string>
    <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
PLIST
codesign --force --sign - "$app"
echo "Built $app"
