#!/usr/bin/env bash
# Signs an .app or a .dmg with Developer ID, notarizes it and staples the ticket. Sign the app before
# it goes into the disk image, so that both open without a network connection.
# Usage: sign.sh <path to .app or .dmg>
#
# Both credentials stay in the login keychain. This script only names them:
#   - a "Developer ID Application" certificate with its private key
#   - a notarytool profile called $NOTARY_PROFILE, stored once with:
#       xcrun notarytool store-credentials $NOTARY_PROFILE
#
# JIFFIES_SIGN_IDENTITY   Certificate name or hash, needed only when the keychain holds several.
set -euo pipefail
TARGET="$1"
. "$(cd -- "$(dirname -- "$0")" && pwd)/../lib.sh"
PROFILE="$NOTARY_PROFILE"
fail() { echo "sign.sh: $*" >&2; exit 1; }

IDENTITY="${JIFFIES_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    FOUND="$(security find-identity -v -p codesigning | grep '"Developer ID Application: ' || true)"
    [ "$(printf '%s' "$FOUND" | grep -c .)" = 1 ] ||
        fail "expected one Developer ID Application certificate; set JIFFIES_SIGN_IDENTITY if there are several"
    IDENTITY="$(printf '%s' "$FOUND" | awk '{print $2}')"
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

notarize() {
    local status id
    xcrun notarytool submit "$1" --keychain-profile "$PROFILE" \
        --wait --timeout 1h --output-format json >"$WORK/result.json" || true
    cat "$WORK/result.json"; echo
    status="$(plutil -extract status raw -o - "$WORK/result.json" 2>/dev/null || true)"
    if [ "$status" != Accepted ]; then
        id="$(plutil -extract id raw -o - "$WORK/result.json" 2>/dev/null || true)"
        [ -z "$id" ] || xcrun notarytool log "$id" --keychain-profile "$PROFILE" || true
        fail "notarization ended as '${status:-no answer}'"
    fi
    xcrun stapler staple "$TARGET"
    xcrun stapler validate "$TARGET"
}

if [ "${TARGET##*.}" = dmg ]; then
    codesign --force --timestamp --sign "$IDENTITY" "$TARGET"
    codesign --verify --strict "$TARGET"
    notarize "$TARGET"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$TARGET"
    exit
fi

APP="$TARGET"
# Keep the entitlements Xcode built in, except the debugger one, which notarization rejects.
codesign -d --entitlements "$WORK/app.entitlements" --xml "$APP" 2>/dev/null || true
if [ -s "$WORK/app.entitlements" ]; then
    /usr/libexec/PlistBuddy -c 'Delete :com.apple.security.get-task-allow' "$WORK/app.entitlements" 2>/dev/null || true
else
    fail "$APP has no entitlements to keep; check the build's Xcode settings"
fi

# Sign from the inside out: loose libraries, then nested bundles, then the app.
sign() { codesign --force --timestamp --options runtime --sign "$IDENTITY" "$@"; }
while IFS= read -r -d '' file; do
    if file -b "$file" | grep -q 'Mach-O'; then sign "$file"; fi
done < <(find "$APP/Contents" -type f \( -name '*.dylib' -o -name '*.so' -o -perm -u+x \) \
    ! -path "$APP/Contents/MacOS/*" -print0)
find "$APP/Contents" -depth -type d \( -name '*.framework' -o -name '*.bundle' -o -name '*.xpc' -o -name '*.app' \) -print0 |
    while IFS= read -r -d '' bundle; do sign "$bundle"; done
MAIN="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist")"
find "$APP/Contents/MacOS" -type f ! -name "$MAIN" -print0 |
    while IFS= read -r -d '' file; do
        if file -b "$file" | grep -q 'Mach-O'; then sign "$file"; fi
    done
sign --entitlements "$WORK/app.entitlements" "$APP"
codesign --verify --deep --strict "$APP"

ditto -c -k --sequesterRsrc --keepParent "$APP" "$WORK/notarize.zip"
notarize "$WORK/notarize.zip"
spctl --assess --type execute --verbose=2 "$APP"
