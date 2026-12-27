#!/usr/bin/env bash
# Runs one of Unreal's build commands, and again if it lost a race for the build tool's log.
# Every copy of the engine renames the same Trace.uba in the user's Library when the build tool
# starts. When two start together, one finds the file gone and crashes before it does any work.
# Usage: ubt.sh <command> [argument]...        Errors go to the standard output, with the rest.
set -euo pipefail
output="$(mktemp)"
trap 'rm -f "$output"' EXIT
for attempt in 1 2 3 4 5; do
    status=0
    "$@" >"$output" 2>&1 || status=$?
    if [ "$status" = 0 ] || [ "$attempt" = 5 ] || ! grep -q 'EpicGames\.Core\.Log\.BackupLogFile' "$output"; then break; fi
    sleep 1
done
cat "$output"
exit "$status"
