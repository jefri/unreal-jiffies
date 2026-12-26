#!/usr/bin/env bash
# Offers this Mac to GitHub for one release job, then unregisters it.
# Started by ./build.sh --release.
#
# Each start registers a new single-job runner with the owner's gh login, so there is no
# registration to expire: GitHub's 14-day removal of idle runners never applies. Jobs that
# were queued while the Mac was offline start as soon as this runs, for up to 24 hours.
#
# The runner, its checkout and its copy of the engine live in ~/.unreal-jiffies/OWNER/REPO, never in the owner's working folder.
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/../lib.sh"
need gh jq curl

HOME_DIR="$RELEASE_HOME"
RUNNER_DIR="$HOME_DIR/runner-$RUNNER_VERSION"
HOOK="$HOME_DIR/job_guard.sh"

"$BUILD_DIR/mac/preflight.sh"

mkdir -p "$HOME_DIR"
LOCK="$HOME_DIR/lock"
if ! mkdir "$LOCK" 2>/dev/null; then
    die "a release runner is already open on this Mac. If not, remove $LOCK"
fi
RUNNER_ID=""
cleanup() {
    rmdir "$LOCK" 2>/dev/null || true
    # Fails harmlessly when the job ran, because GitHub has already removed the runner.
    [ -z "$RUNNER_ID" ] || gh api -X DELETE "repos/$GITHUB_REPO/actions/runners/$RUNNER_ID" >/dev/null 2>&1 || true
}
trap cleanup EXIT

if [ ! -x "$RUNNER_DIR/run.sh" ]; then
    log "installing GitHub runner $RUNNER_VERSION"
    archive="$HOME_DIR/runner.tar.gz"
    curl -fsSL -o "$archive" \
        "https://github.com/actions/runner/releases/download/v$RUNNER_VERSION/actions-runner-osx-arm64-$RUNNER_VERSION.tar.gz"
    [ "$(sha256 "$archive")" = "$RUNNER_SHA256_MAC" ] || die "the runner download has the wrong checksum"
    mkdir -p "$RUNNER_DIR"
    tar xzf "$archive" -C "$RUNNER_DIR"
    rm "$archive"
    # Older versions hold only a runner and its build checkout.
    find "$HOME_DIR" -maxdepth 1 -type d -name 'runner-*' ! -path "$RUNNER_DIR" -exec rm -rf {} +
fi

# A copy, so a branch checked out in the working folder cannot change the guard mid-job.
install -m 0555 "$BUILD_DIR/mac/job_guard.sh" "$HOOK"
export ACTIONS_RUNNER_HOOK_JOB_STARTED="$HOOK" JIFFIES_GITHUB_REPO="$GITHUB_REPO"

registration="$(gh api -X POST "repos/$GITHUB_REPO/actions/runners/generate-jitconfig" \
    -f "name=ue-release-mac-$(date +%Y%m%d-%H%M%S)" -F runner_group_id=1 \
    -f 'labels[]=self-hosted' -f 'labels[]=ue-release-mac' -f work_folder=_work)"
RUNNER_ID="$(jq -r .runner.id <<<"$registration")"
JIT="$(jq -r .encoded_jit_config <<<"$registration")"
unset registration

log "waiting for one release job; press Ctrl-C to stop"
cd "$RUNNER_DIR"
caffeinate -i ./run.sh --jitconfig "$JIT"
