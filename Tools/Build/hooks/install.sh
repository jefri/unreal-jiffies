#!/usr/bin/env bash
# Makes Git run hooks/pre-push before each push from this clone. Safe to run again.
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/../lib.sh"
cd "$REPO_ROOT"
HOOK="$(git rev-parse --git-path hooks)/pre-push"
# Git LFS puts its own hook there, which hooks/pre-push also does. Anything else is somebody's work.
if [ -e "$HOOK" ] && ! grep -q 'git lfs pre-push' "$HOOK"; then
    die "$HOOK already holds another hook; add a call to Plugins/UnrealJiffies/Tools/Build/hooks/pre-push to it"
fi
mkdir -p "$(dirname "$HOOK")"
# Older commits do not have the tracked hook, and must still upload their Git LFS files.
cat >"$HOOK" <<'SH'
#!/bin/sh
# Written by Plugins/UnrealJiffies/Tools/Build/hooks/install.sh
hook="$(git rev-parse --show-toplevel)/Plugins/UnrealJiffies/Tools/Build/hooks/pre-push"
[ ! -x "$hook" ] || exec "$hook" "$@"
exec git lfs pre-push "$@"
SH
chmod +x "$HOOK"
log "pushes to main and release tags are now checked first"
