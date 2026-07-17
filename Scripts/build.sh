#!/bin/bash
# Builds MacAlive and assembles a launchable .app bundle at .build/MacAlive.app
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CONFIG="${CONFIG:-release}"
APP=".build/MacAlive.app"

swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/MacAlive"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BIN" "$APP/Contents/MacOS/MacAlive"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Resources/ holds bundle payload (MacAlive.icns, runtime data); Info.plist is
# not one of them -- it belongs at Contents/, one level up, and is copied above.
find Resources -type f ! -name Info.plist -exec cp {} "$APP/Contents/Resources/" \;

# Ad-hoc signature. App Sandbox stays OFF by design: it would block process
# scanning and pmset. Real signing identity + hardened runtime comes at notarization.
codesign --force --sign - "$APP"

echo "Built $ROOT/$APP"
