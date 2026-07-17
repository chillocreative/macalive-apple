#!/bin/bash
# Signs, notarizes and staples MacAlive for distribution outside the App Store.
#
# ============================================================================
# THIS SCRIPT HAS NEVER BEEN RUN. Treat every claim in it as unverified.
# ============================================================================
#
# The plan (Fasa 6) asks for notarization to be *prepared*, not performed:
# "sediakan skrip notarize (tak dijalankan lagi)" -- distribution is "guna
# sendiri dulu", use it yourself first. It cannot be run here even to prove it
# works: `security find-identity -v -p codesigning` reports 0 valid identities
# on this machine, and notarization requires a paid Developer ID. So this is a
# structure to fill in later, not a proven pipeline, and it is written to fail
# loudly rather than to look like it succeeded.
#
# What is genuinely known:
#   - The app MUST stay non-sandboxed. `Process` -> `/bin/ps`-style process
#     scanning and `pmset disablesleep` are both impossible inside the sandbox,
#     so a Mac App Store build of MacAlive cannot exist. Notarized Developer ID
#     distribution is the only route, and hardened runtime is mandatory for it.
#   - Sandboxing would also silently move `NSHomeDirectory()` into a container,
#     orphaning any existing `override.json` marker -- i.e. it would strand a
#     Mac that was relying on the marker to recover. Do not "just try" enabling
#     it to see what happens.
#
# What is NOT known, and must be checked the first time this actually runs:
#   - Whether hardened runtime needs any entitlement for what MacAlive does.
#     The reasoning for "no" is that MacAlive never sends Apple events itself:
#     it spawns `/usr/bin/osascript` as a SUBPROCESS (see SudoersInstaller's
#     `runPrivileged`), and that child is what raises the auth prompt, so the
#     `com.apple.security.automation.apple-events` entitlement should belong to
#     nothing here. That is reasoning, not evidence. If the first notarized
#     build's sudoers install prompt fails where the ad-hoc build's succeeded,
#     this assumption is where to look first.
#   - Whether the notary service objects to the `sudo`/`osascript` shell-outs.
#     It should not -- they are ordinary subprocess launches -- but no one has
#     watched it happen.
#
# Usage, once you have a Developer ID:
#
#     xcrun notarytool store-credentials macalive-notary \
#         --apple-id you@example.com --team-id TEAMID --password APP-SPECIFIC-PW
#     IDENTITY="Developer ID Application: Your Name (TEAMID)" \
#         ./Scripts/notarize.sh

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP=".build/MacAlive.app"
ZIP=".build/MacAlive.zip"
PROFILE="${PROFILE:-macalive-notary}"

# Fail before doing any work, and say exactly what is missing. An empty
# IDENTITY would otherwise reach `codesign --sign ""`, whose error does not
# explain that the real problem is you have no certificate.
if [[ -z "${IDENTITY:-}" ]]; then
    echo "error: IDENTITY is not set." >&2
    echo >&2
    echo "This needs a Developer ID Application certificate, which requires a" >&2
    echo "paid Apple Developer account. This machine currently has none --" >&2
    echo "verify with:" >&2
    echo >&2
    echo "    security find-identity -v -p codesigning" >&2
    echo >&2
    echo "If that prints '0 valid identities found', there is nothing this" >&2
    echo "script can do yet. The ad-hoc signature from Scripts/build.sh is" >&2
    echo "enough to run MacAlive on this Mac; notarization is only needed to" >&2
    echo "hand it to someone else." >&2
    exit 1
fi

if ! security find-identity -v -p codesigning | grep -qF "$IDENTITY"; then
    echo "error: no codesigning identity matching: $IDENTITY" >&2
    echo "available:" >&2
    security find-identity -v -p codesigning >&2
    exit 1
fi

echo "==> Building release bundle"
CONFIG=release ./Scripts/build.sh

echo "==> Signing with hardened runtime"
# --options runtime is the hardened runtime, and notarization REFUSES a build
# without it. --timestamp is likewise required: a signature without a secure
# timestamp is rejected. Deliberately NO --entitlements: see the note above on
# why MacAlive is believed to need none. App Sandbox stays off by design.
codesign --force --deep \
    --options runtime \
    --timestamp \
    --sign "$IDENTITY" \
    "$APP"

echo "==> Verifying signature before submitting"
# Catch a bad signature here rather than after a slow round trip to Apple.
codesign --verify --strict --verbose=2 "$APP"

echo "==> Packing"
rm -f "$ZIP"
# ditto, not `zip`: it preserves the bundle's symlinks and extended attributes.
# A `zip -r` archive of a .app can arrive at the notary service subtly broken.
ditto -c -k --keepParent "$APP" "$ZIP"

echo "==> Submitting to the notary service (this takes minutes, not seconds)"
# --wait blocks until Apple reaches a verdict. Without it the script would exit
# on submission and report nothing about whether it passed.
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait

echo "==> Stapling the ticket to the bundle"
# Staple so the app validates offline. Without this it passes only while the
# user's Mac can reach Apple to fetch the ticket.
xcrun stapler staple "$APP"

echo "==> Final verification"
# The real test: what Gatekeeper says on a machine that has never seen this
# app. `spctl` is the closest local approximation.
spctl --assess --type execute --verbose=4 "$APP"
xcrun stapler validate "$APP"

echo
echo "Done. $APP is signed, notarized and stapled."
echo "This script's first successful run is also the first evidence any of the"
echo "above is correct -- update its header comment to say so."
