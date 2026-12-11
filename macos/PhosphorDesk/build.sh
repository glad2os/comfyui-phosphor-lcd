#!/bin/sh
# Build Phosphor Desk.app with the Command Line Tools only (no Xcode project): swiftc, a plist, an ad-hoc signature.
set -eu
cd "$(dirname "$0")"
APP=build/PhosphorDesk.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 Sources/*.swift -o "$APP/Contents/MacOS/PhosphorDesk" -framework AppKit -framework IOKit -framework QuartzCore
# Default line art; pick another from the menu bar (Open Line Art…) or pass a path as the first argument.
cp ../../docs/lineart_mushrooms_fern.png "$APP/Contents/Resources/lineart.png"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.phosphor-desk</string>
  <key>CFBundleName</key><string>Phosphor Desk</string>
  <key>CFBundleExecutable</key><string>PhosphorDesk</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP" >/dev/null
echo "built $APP"
