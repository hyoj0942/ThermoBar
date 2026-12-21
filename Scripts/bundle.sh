#!/bin/zsh
# Builds a universal (arm64 + x86_64) ThermoBar.app with Command Line Tools only (no Xcode.app).
# Usage: Scripts/bundle.sh [signing identity]   (default "-" = ad-hoc)
set -euo pipefail

ROOT=${0:A:h:h}
IDENTITY=${1:--}
OUT="$ROOT/build"
APP="$OUT/ThermoBar.app"

cd "$ROOT"
for arch in arm64 x86_64; do
  swift build -c release --product ThermoBar --triple "$arch-apple-macosx13.0" --scratch-path ".build/$arch"
  swift build -c release --product tbctl     --triple "$arch-apple-macosx13.0" --scratch-path ".build/$arch"
  swift build -c release --product ThermoBarHelper --triple "$arch-apple-macosx13.0" --scratch-path ".build/$arch"
done

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create ".build/arm64/release/ThermoBar" ".build/x86_64/release/ThermoBar" -output "$APP/Contents/MacOS/ThermoBar"
lipo -create ".build/arm64/release/ThermoBarHelper" ".build/x86_64/release/ThermoBarHelper" -output "$APP/Contents/MacOS/ThermoBarHelper"
lipo -create ".build/arm64/release/tbctl" ".build/x86_64/release/tbctl" -output "$OUT/tbctl"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
install -m 755 "$ROOT/Resources/helper-tool.sh" "$APP/Contents/Resources/helper-tool.sh"

codesign --force --options runtime --sign "$IDENTITY" "$OUT/tbctl"
cp "$OUT/tbctl" "$APP/Contents/MacOS/tbctl"
codesign --force --options runtime --identifier io.thermobar.tbctl --sign "$IDENTITY" "$APP/Contents/MacOS/tbctl"
# Sign inside-out: nested helper first, then the app (its cdhash is what the helper trusts).
codesign --force --options runtime --identifier io.thermobar.helper --sign "$IDENTITY" "$APP/Contents/MacOS/ThermoBarHelper"
codesign --force --options runtime --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"
lipo -info "$APP/Contents/MacOS/ThermoBar"
echo "Built $APP and $OUT/tbctl"
