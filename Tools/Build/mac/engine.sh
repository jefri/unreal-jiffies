#!/usr/bin/env bash
# Prints the "Engine" directory of a private copy of the engine, making the copy the first time.
#
# Releases need their own copy because Unreal's build tool allows one build per engine path, and
# AutomationTool fails at once ("conflicting instance", reported as Error_SDKNotFound) when the
# owner's editor or another build holds that lock. The copy also stays on the pinned version when
# the Epic launcher updates the owner's engine.
#
# It is an APFS clone: it shares disk blocks with the original, so it takes almost no space.
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/../lib.sh"
SOURCE="${JIFFIES_ENGINE_SOURCE:-/Users/Shared/Epic Games/UE_${UE_VERSION%.*}}"
COPY="$RELEASE_HOME/UE_$UE_VERSION"

if [ ! -d "$COPY" ]; then
    [ "$(engine_version "$SOURCE/Engine")" = "$UE_VERSION" ] ||
        die "$SOURCE is $(engine_version "$SOURCE/Engine"), and versions.env pins $UE_VERSION"
    log "cloning the engine to $COPY (first time only)" >&2
    PARTIAL="$COPY.partial.$$"
    trap 'rm -rf "$PARTIAL"' EXIT
    mkdir -p "$(dirname "$COPY")"
    # -c fails across volumes instead of silently writing 45 GB.
    cp -Rcp "$SOURCE" "$PARTIAL"
    mv "$PARTIAL" "$COPY"
    trap - EXIT
fi
printf '%s\n' "$COPY/Engine"
