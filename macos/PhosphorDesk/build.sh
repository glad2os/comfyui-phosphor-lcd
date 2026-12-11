#!/bin/sh
# Build Phosphor Desk.app with the Command Line Tools only (no Xcode project): swiftc, a plist, an ad-hoc signature.
#   build.sh            -> build/PhosphorDesk.app
#   build.sh install    -> also copy it to ~/Applications (a stable place for "Launch at login")
#   VERSION=1.2.3 build.sh   sets the app's version; CI passes the desk-vX.Y.Z tag (see .github/workflows/desk-release.yml)
set -eu
VERSION="${VERSION:-0.2.0-dev}"
BUILD_NUMBER="${VERSION%%-*}"   # CFBundleVersion takes only digits and dots
cd "$(dirname "$0")"
APP=build/PhosphorDesk.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# Apple Silicon only: the sensors (PMU tdie, SMC keys) are the M-series ones.
swiftc -O -swift-version 5 -target arm64-apple-macos14 Sources/*.swift -o "$APP/Contents/MacOS/PhosphorDesk" \
  -framework AppKit -framework IOKit -framework QuartzCore -framework SwiftUI -framework ServiceManagement
# The first wallpaper in a fresh gallery; more come from Settings, `phosphor.py desk import` or ComfyUI.
cp ../../docs/lineart_mushrooms_fern.png "$APP/Contents/Resources/lineart.png"
# The ComfyUI graph for new wallpapers comes from the dev tool, so the app and `desk generate` draw the same way.
python3 ../../tools/phosphor.py desk graph > "$APP/Contents/Resources/wallpaper.api.json"
# App icon: the bundled art as a dithered LCD (gen_icon.py), at every size iconutil wants.
ICONSET=build/AppIcon.iconset
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
python3 gen_icon.py build/icon_1024.png
for sz in 16 32 128 256 512; do
  sips -z $sz $sz build/icon_1024.png --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
  sips -z $((sz * 2)) $((sz * 2)) build/icon_1024.png --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.phosphor-desk</string>
  <key>CFBundleName</key><string>Phosphor Desk</string>
  <key>CFBundleDisplayName</key><string>Phosphor Desk</string>
  <key>CFBundleExecutable</key><string>PhosphorDesk</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP" >/dev/null
echo "built $APP"
if [ "${1:-}" = "install" ]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/PhosphorDesk.app"
  cp -R "$APP" "$HOME/Applications/"
  echo "installed $HOME/Applications/PhosphorDesk.app"
fi
