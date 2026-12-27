#!/usr/bin/env bash
# Takes what players cannot use out of a built .app: code for Intel Macs, because the game itself is
# only for Apple silicon, and the symbol tables of the game and the crash reporter.
# Run it after dsymutil, which reads those tables. Sign the app afterwards: its signature covers every
# file inside. What this strips gets a signature for this Mac only, with the entitlements it had.
# Usage: slim.sh <path to .app>
set -euo pipefail
APP="$1"

find "$APP/Contents" -type f \( -name '*.dylib' -o -perm -u+x \) -print0 |
    while IFS= read -r -d '' file; do
        archs="$(lipo -archs "$file" 2>/dev/null)" || continue # Not a program or a library
        case " $archs " in
            " arm64 ") ;;
            *" arm64 "*) lipo "$file" -thin arm64 -output "$file" ;;
            *) echo "slim.sh: $file has no Apple silicon code, only $archs" >&2; exit 1 ;;
        esac
        # Libraries keep their tables, which are small. -x keeps the names that other files link to.
        case "$file" in
            */Contents/MacOS/*)
                strip -x "$file" 2>&1 | { grep -v 'will invalidate the code signature' >&2 || true; }
                codesign --force --sign - --preserve-metadata=identifier,entitlements,flags "$file"
                ;;
        esac
    done
