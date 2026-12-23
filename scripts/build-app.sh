#!/bin/bash
# Builds LeoTube.app into ./build. Usage: scripts/build-app.sh [debug|release]
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/LeoTube.app"
cd "$ROOT"

swift build -c "$CONFIG" --product LeoTube
BIN="$(swift build -c "$CONFIG" --show-bin-path)/LeoTube"

# The app icon as a plain image, for the disk image and builds without Xcode:
# Resources/AppIcon.png (1024², transparent) → AppIcon.icns. The app itself uses
# Resources/AppIcon.icon, below. The README says how to regenerate both.
if [ ! -f Resources/AppIcon.icns ] || [ Resources/AppIcon.png -nt Resources/AppIcon.icns ]; then
  TMP="$(mktemp -d)"
  mkdir -p "$TMP/AppIcon.iconset"
  for s in 16 32 128 256 512; do
    sips -z $s $s Resources/AppIcon.png --out "$TMP/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) Resources/AppIcon.png --out "$TMP/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$TMP/AppIcon.iconset" -o Resources/AppIcon.icns
  rm -rf "$TMP"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/LeoTube"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# Now Playing's turntable. Regenerate it (a few minutes of GPU time) with:
#   swiftc -O scripts/render-turntable.swift -o /tmp/render-turntable && /tmp/render-turntable Resources/Turntable 2000
cp -R Resources/Turntable "$APP/Contents/Resources/Turntable"
# And its cassette player, made the same way by scripts/render-cassette.swift.
cp -R Resources/Cassette "$APP/Contents/Resources/Cassette"

# Translations. English is in the code.
cp -R Resources/*.lproj "$APP/Contents/Resources/"

# The app's icon, with its dark, clear and tinted looks, and its accent color.
# Without them the icon has one look, and the sidebar uses the system's blue.
# actool comes with Xcode, not the Command Line Tools.
if xcrun --find actool >/dev/null 2>&1; then
  xcrun actool Resources/Assets.xcassets Resources/AppIcon.icon --compile "$APP/Contents/Resources" --platform macosx \
    --minimum-deployment-target 26.0 --accent-color AccentColor --app-icon AppIcon \
    --output-partial-info-plist "$(mktemp)" >/dev/null
else
  echo "warning: actool not found (it needs Xcode); building without the accent color and the icon's other looks" >&2
fi
# After actool, which leaves one with only the small sizes.
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Finder/File Provider metadata makes codesign refuse the bundle, and File
# Provider can tag it again at any moment while it sits in Documents.
for attempt in 1 2 3 4 5; do
  xattr -cr "$APP"
  codesign --force --deep --sign - --entitlements Resources/LeoTube.entitlements "$APP" >/dev/null 2>&1 && break
  [ "$attempt" = 5 ] && { echo "error: couldn't sign $APP" >&2; exit 1; }
  sleep 1
done
echo "Built $APP"
