#!/bin/zsh
# Builds ThermoBar.app and installs it into /Applications so it launches like any other app
# (Finder, Launchpad, Spotlight). Re-run after code changes to update the installed copy.
# Usage: Scripts/install.sh [--no-build]
set -euo pipefail

ROOT=${0:A:h:h}
SRC="$ROOT/build/ThermoBar.app"
DEST="/Applications/ThermoBar.app"
BUNDLE_ID="io.thermobar.app"

[[ "${1:-}" == "--no-build" ]] || "$ROOT/Scripts/bundle.sh"
[[ -d "$SRC" ]] || { echo "missing $SRC; run Scripts/bundle.sh" >&2; exit 1; }

# Quit a running copy (installed or from build/) so the files can be replaced.
osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
for _ in {1..20}; do pgrep -f "ThermoBar.app/Contents/MacOS/ThermoBar" >/dev/null || break; sleep 0.25; done

rm -rf "$DEST"
ditto "$SRC" "$DEST"
codesign --verify --strict "$DEST"

# Refresh Launch Services so Finder/Spotlight pick up the new icon and version right away.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"

open "$DEST"
echo "Installed $DEST — ThermoBar is running in the menu bar."
