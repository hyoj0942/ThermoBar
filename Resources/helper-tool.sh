#!/bin/zsh
# Installs or removes the ThermoBar fan helper (root launch daemon). Runs as root:
# the app calls it through macOS's administrator password dialog.
#   helper-tool.sh install <path/to/ThermoBar.app>
#   helper-tool.sh uninstall
set -euo pipefail

LABEL="io.thermobar.helper"
HELPER="/Library/PrivilegedHelperTools/$LABEL"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
SUPPORT="/Library/Application Support/ThermoBar"
REQ="$SUPPORT/client.requirement"
LOG="/Library/Logs/ThermoBarHelper.log"

[[ $EUID -eq 0 ]] || { echo "must run as root" >&2; exit 1; }

stop_helper() {
  # bootout sends SIGTERM; the helper returns the fans to macOS before exiting.
  launchctl bootout "system/$LABEL" 2>/dev/null || true
  for _ in {1..40}; do launchctl print "system/$LABEL" >/dev/null 2>&1 || break; sleep 0.25; done
}

case "${1:-}" in
install)
  ORIG="${2:?app path required}"
  [[ -d "$ORIG" && ! -L "$ORIG" ]] || { echo "not an app bundle: $ORIG" >&2; exit 1; }

  # The app lives in a folder the user can write. Copy it into a root-only directory first and
  # check, hash and install from that copy only, so nothing can be swapped in between the check
  # and the install.
  STAGE=$(mktemp -d /private/var/tmp/thermobar-install.XXXXXX)
  chmod 700 "$STAGE"
  trap 'rm -rf "$STAGE"' EXIT
  ditto --norsrc "$ORIG" "$STAGE/ThermoBar.app"
  APP="$STAGE/ThermoBar.app"
  SRC="$APP/Contents/MacOS/ThermoBarHelper"
  [[ -f "$SRC" && ! -L "$SRC" && -x "$SRC" ]] || { echo "helper binary not found in $ORIG" >&2; exit 1; }
  # Stable one-line messages: the app maps them to advice (codesign's own last line varies).
  codesign --verify --strict --deep "$APP" 2>/dev/null || { echo "app signature check failed" >&2; exit 1; }
  codesign --verify --strict "$SRC" 2>/dev/null || { echo "app signature check failed" >&2; exit 1; }
  [[ "$(codesign -dv "$SRC" 2>&1 | sed -n 's/^Identifier=//p')" == "$LABEL" ]] \
    || { echo "helper binary has an unexpected identity" >&2; exit 1; }

  # Allow only this exact app build (both architecture slices) to talk to the helper.
  hashes=()
  for arch in arm64 x86_64; do
    h=$(codesign -dvvv --arch "$arch" "$APP" 2>&1 | sed -n 's/^CDHash=//p' | head -1)
    [[ -n "$h" ]] && hashes+=("cdhash H\"$h\"")
  done
  (( ${#hashes} > 0 )) || { echo "could not read the app's cdhash" >&2; exit 1; }

  stop_helper
  install -d -m 755 -o root -g wheel /Library/PrivilegedHelperTools "$SUPPORT"
  install -m 755 -o root -g wheel "$SRC" "$HELPER"
  print -r -- "${(j: or :)hashes}" > "$REQ"
  chown root:wheel "$REQ"; chmod 644 "$REQ"

  cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key><array><string>$HELPER</string></array>
    <key>MachServices</key><dict><key>$LABEL</key><true/></dict>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ExitTimeOut</key><integer>30</integer>
    <key>ProcessType</key><string>Interactive</string>
    <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PLIST
  chown root:wheel "$PLIST"; chmod 644 "$PLIST"
  launchctl bootstrap system "$PLIST" 2>/dev/null || { echo "launchctl bootstrap failed" >&2; exit 1; }
  echo "installed $LABEL"
  ;;
uninstall)
  stop_helper
  rm -f "$PLIST" "$HELPER" "$REQ"
  rmdir "$SUPPORT" 2>/dev/null || true
  echo "removed $LABEL"
  ;;
*)
  echo "usage: $0 install <ThermoBar.app> | uninstall" >&2
  exit 64
  ;;
esac
