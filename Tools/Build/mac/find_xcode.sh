#!/usr/bin/env bash
# Prints the DEVELOPER_DIR of an installed Xcode with exactly this version.
# Several Xcodes can sit side by side, so the owner's default one never has to change.
# Usage: find_xcode.sh <version>
set -euo pipefail
found=""
for app in /Applications/Xcode*.app; do
    [ -f "$app/Contents/version.plist" ] || continue
    version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/version.plist")"
    if [ "$version" = "$1" ]; then
        printf '%s\n' "$app/Contents/Developer"
        exit 0
    fi
    found="$found $version"
done
echo "Xcode $1 is not in /Applications (found:${found:- none})." >&2
echo "Download it from https://developer.apple.com/download/all/ and save it as /Applications/Xcode_$1.app." >&2
exit 1
