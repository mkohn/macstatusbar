#!/bin/bash
# Builds build/GPUMonitor.app. Pass --install to put it in /Applications and open it.
set -euo pipefail
cd "$(dirname "$0")/.."

INSTALL=false
case "${1:-}" in
  "") ;;
  --install) INSTALL=true ;;
  *) echo "Usage: $0 [--install]" >&2; exit 2 ;;
esac

BUNDLE_ID=local.gpumonitor
COMMIT=$(git describe --always --dirty --exclude '*' 2>/dev/null || echo unknown)
# The version is the latest release tag, such as v1.2. Without one it's 0.0.
TAG=$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)
VERSION=${TAG#v}
VERSION=${VERSION:-0.0}
BUILD=$(date -u +%Y%m%d.%H%M)

swift build -c release
APP=build/GPUMonitor.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/GPUMonitor" "$APP/Contents/MacOS/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>GPU Monitor</string>
  <key>CFBundleExecutable</key><string>GPUMonitor</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>GPUMonitorCommit</key><string>$COMMIT</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --options runtime --sign - "$APP"
codesign --verify --strict "$APP"
echo "Built $APP $VERSION ($COMMIT)"

$INSTALL || exit 0

# INSTALL_DIR is only overridden to test this script.
DIR=${INSTALL_DIR:-/Applications}
TARGET=$DIR/GPUMonitor.app
NEW=$DIR/.GPUMonitor.new.app
OLD=$DIR/.GPUMonitor.old.app

if [[ -e "$TARGET" ]]; then
  FOUND=$(plutil -extract CFBundleIdentifier raw "$TARGET/Contents/Info.plist" 2>/dev/null || true)
  if [[ "$FOUND" != "$BUNDLE_ID" ]]; then
    echo "$TARGET is a different app (${FOUND:-unknown}); not replacing it." >&2
    exit 1
  fi
fi

# Whatever goes wrong, put the previous copy back.
cleanup() {
  if [[ -e "$OLD" && ! -e "$TARGET" ]]; then mv "$OLD" "$TARGET"; fi
  rm -rf "$NEW" "$OLD"
}
trap cleanup EXIT

# An interrupted install may have left the only good copy under its temporary name.
if [[ -e "$OLD" && ! -e "$TARGET" ]]; then mv "$OLD" "$TARGET"; fi
rm -rf "$NEW" "$OLD"
ditto "$APP" "$NEW"
codesign --verify --strict "$NEW"

is_running() { pgrep -U "$UID" -x GPUMonitor >/dev/null; }
wait_until() { for _ in {1..50}; do if "$@"; then return 0; fi; sleep 0.2; done; return 1; }
has_quit() { ! is_running; }

pkill -U "$UID" -x GPUMonitor || true
wait_until has_quit || { echo "GPU Monitor didn't quit; nothing was changed." >&2; exit 1; }

if [[ -e "$TARGET" ]]; then mv "$TARGET" "$OLD"; fi
mv "$NEW" "$TARGET"

# `open` hands this shell's environment to the app, so start from an empty one.
env -i HOME="$HOME" USER="$USER" LOGNAME="$USER" PATH=/usr/bin:/bin:/usr/sbin:/sbin open "$TARGET"
wait_until is_running || { echo "Installed $TARGET, but it didn't start." >&2; exit 1; }
echo "Installed and opened $TARGET"
