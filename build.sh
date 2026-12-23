#!/bin/zsh
# Builds PhoneDrop.app and installs it into /Applications.
set -e
cd "$(dirname "$0")"
swift build -c release
APP=build/PhoneDrop.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/PhoneDrop "$APP/Contents/MacOS/PhoneDrop"
if [ ! -f build/AppIcon.icns ]; then
  swift tools/icon.swift build/icon.png
  mkdir -p build/AppIcon.iconset
  for sz in 16 32 128 256 512; do
    sips -z $sz $sz build/icon.png --out build/AppIcon.iconset/icon_${sz}x${sz}.png >/dev/null
    sips -z $((sz*2)) $((sz*2)) build/icon.png --out build/AppIcon.iconset/icon_${sz}x${sz}@2x.png >/dev/null
  done
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>PhoneDrop</string>
<key>CFBundleDisplayName</key><string>PhoneDrop</string>
<key>CFBundleIdentifier</key><string>local.phonedrop</string>
<key>CFBundleExecutable</key><string>PhoneDrop</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>PhoneDrop receives the photos your phone sends.</string>
<key>NSBonjourServices</key><array><string>_phonedrop._tcp</string></array>
<key>CFBundleURLTypes</key><array><dict>
<key>CFBundleURLName</key><string>local.phonedrop.send</string>
<key>CFBundleURLSchemes</key><array><string>phonedrop</string></array>
</dict></array>
</dict></plist>
PL
codesign --force --deep -s - "$APP"
rm -rf /Applications/PhoneDrop.app
cp -R "$APP" /Applications/
echo "Installed /Applications/PhoneDrop.app"
