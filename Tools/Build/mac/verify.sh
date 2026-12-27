#!/usr/bin/env bash
# Checks that a commit's code can be released, before a release finds out: compiles the Shipping
# game, which rejects code that only works in the editor, and runs the lint for Windows.
# Started by ./build.sh --verify, and by hooks/pre-push. Takes about a minute the first time, and
# no time for code that has already passed.
# Usage: verify.sh [commit]        Default: HEAD. Changes that are not committed are not checked.
#
# It works in its own checkouts in ~/.unreal-jiffies/OWNER/REPO/verify, without the game's content, so it
# sees exactly what was committed and never mixes with the editor's build files.
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/../lib.sh"
need git uv shasum
cd "$REPO_ROOT"
# Git tells its hooks which repository to use, which would override the checkouts below.
# shellcheck disable=SC2046
unset $(git rev-parse --local-env-vars)
export GIT_LFS_SKIP_SMUDGE=1

COMMIT="$(git rev-parse --verify --quiet "${1:-HEAD}^{commit}")" || die "no commit ${1:-HEAD}"
WORK="$RELEASE_HOME/verify"
mkdir -p "$WORK"
if [ -z "${JIFFIES_VERIFY_LOCKED:-}" ]; then
    # One at a time. The system frees the lock even if this is killed.
    JIFFIES_VERIFY_LOCKED=1 exec lockf -k "$WORK/lock" "$BUILD_DIR/mac/verify.sh" "$COMMIT"
fi

# What the result depends on: the code, its settings, and these scripts.
KEY="$( (git ls-tree "$COMMIT" Source Config Plugins Build "$UE_PROJECT.uproject"
    cat "$BUILD_DIR/versions.env" "$BUILD_DIR/check_shadowing.py" "$0") | shasum -a 256 | cut -d' ' -f1)"
if [ "$(cat "$WORK/passed" 2>/dev/null)" = "$KEY" ]; then
    log "the code in ${COMMIT:0:10} has already passed"
    exit 0
fi

checkout() { # checkout <name>
    [ -d "$WORK/$1/.git" ] || git clone -q --no-checkout "$REPO_ROOT" "$WORK/$1"
    git -C "$WORK/$1" fetch -q "$REPO_ROOT" "$COMMIT"
    git -C "$WORK/$1" checkout -q --force --detach "$COMMIT"
    git -C "$WORK/$1" submodule sync --recursive
    git -C "$WORK/$1" submodule update --init --recursive --force
    git -C "$WORK/$1" clean -qfd    # keeps ignored files, so the next compile is quicker
}
# Two checkouts, because both steps run Unreal's build tool, on different copies of the engine.
checkout shipping
checkout lint
ENGINE="$("$BUILD_DIR/mac/engine.sh")"
DEVELOPER_DIR="$("$BUILD_DIR/mac/find_xcode.sh" "$XCODE_VERSION")"

log "checking the code in ${COMMIT:0:10}: Shipping compile and lint, about a minute"
uv run --script "$BUILD_DIR/check_shadowing.py" "$WORK/lint" >"$WORK/lint.log" 2>&1 &
LINT=$!
problems=0
DEVELOPER_DIR="$DEVELOPER_DIR" "$BUILD_DIR/mac/ubt.sh" "$ENGINE/Build/BatchFiles/Mac/Build.sh" "$UE_PROJECT" Mac Shipping \
    "-Project=$WORK/shipping/$UE_PROJECT.uproject" -WaitMutex >"$WORK/shipping.log" 2>&1 || {
    problems=1
    # An error inside an engine template names the game's line in a note that says "requested here".
    grep -E 'error:|/shipping/Source/.*requested here' "$WORK/shipping.log" || tail -20 "$WORK/shipping.log"
    log "the Shipping game does not compile: $WORK/shipping.log"
}
wait "$LINT" || {
    problems=1
    tail -20 "$WORK/lint.log"
    log "the lint failed: $WORK/lint.log"
}
[ "$problems" = 0 ] || die "${COMMIT:0:10} cannot be released"
printf '%s\n' "$KEY" >"$WORK/passed"
log "the code in ${COMMIT:0:10} compiles for release"
