#!/usr/bin/env bash
# Owns the Windows and Linux build VMs for one attempt of the release workflow.
# Usage:
#   fleet.sh supervise   Start a VM for each GCP build that still has to run, delete each one as its
#                        build ends, and fail if a build failed.
#   fleet.sh stop        Delete every VM belonging to this workflow run.
#
# It runs beside the build jobs instead of before them, and fails when they fail. "Re-run failed
# jobs" repeats failed jobs but not the ones they needed, so a VM started by an earlier job would
# be missing on a retry and the build would wait 24 hours for it.
#
# Three things delete a VM: this script when the build ends, the workflow's always() step after a
# failure or cancellation, and Compute Engine itself after GCP_MAX_RUN.
#
# Needs: gcloud signed in, GH_TOKEN with actions: write.
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/../lib.sh"
require_cloud
need gcloud gh jq
: "${GITHUB_RUN_ID:?}" "${GITHUB_RUN_ATTEMPT:?}"
POLL_SECONDS="${JIFFIES_POLL_SECONDS:-30}"
# A VM boots and registers in about 3 minutes. After this long without taking its job, replace it.
BOOT_LIMIT_SECONDS="${JIFFIES_BOOT_LIMIT_SECONDS:-900}"
MAX_STARTS=2
gc() { gcloud --project="$GCP_PROJECT" --quiet "$@"; }

vm_name() { printf 'release-%s-%s-%s\n' "$1" "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT"; }

# GitHub prefixes a reusable workflow job with its caller, for example "release / build-linux".
# job_state <platform> [attempt]: "<status> <conclusion>" of build-<platform>, or nothing
job_state() {
    gh api "repos/$GITHUB_REPO/actions/runs/$GITHUB_RUN_ID/attempts/${2:-$GITHUB_RUN_ATTEMPT}/jobs?per_page=100" \
        --jq ".jobs[] | select((.name | split(\" / \") | last) == \"build-$1\") | \"\(.status) \(.conclusion)\""
}

# A retry may list only the jobs it repeats, so look back to the last attempt that ran this one.
already_succeeded() {
    local attempt state
    for ((attempt = GITHUB_RUN_ATTEMPT; attempt >= 1; attempt--)); do
        state="$(job_state "$1" "$attempt")"
        [ -z "$state" ] || break
    done
    [ "$state" = "completed success" ]
}

# A queued job with no VM coming would hold the run open for a day, and GitHub cannot cancel one job.
cancel_if_stranded() {
    local platform
    for platform in windows linux; do
        case "$(job_state "$platform" || true)" in
            queued*|waiting*|pending*)
                echo "::error::No VM will come for the $platform build, so the run is cancelled. Use 'Re-run failed jobs' once the cause is fixed."
                gh run cancel "$GITHUB_RUN_ID" --repo "$GITHUB_REPO" || true
                return
                ;;
        esac
    done
}

vm_zone() { gc compute instances list --filter="name=$(vm_name "$1")" --format='value(zone.basename())'; }

delete_vm() {
    local zone
    zone="$(vm_zone "$1")"
    [ -n "$zone" ] || return 0
    log "deleting $(vm_name "$1")"
    gc compute instances delete "$(vm_name "$1")" --zone="$zone"
}

start_vm() {
    local platform="$1" name image startup os_label token jit_file zone error
    name="$(vm_name "$platform")"
    case "$platform" in
        windows) image="$GCP_IMAGE_WINDOWS" startup=windows-startup-script-ps1=$BUILD_DIR/gcp/start_windows.ps1 os_label=Windows ;;
        linux) image="$GCP_IMAGE_LINUX" startup=startup-script=$BUILD_DIR/gcp/start_linux.sh os_label=Linux ;;
    esac

    # A just-in-time registration works for exactly one job and then stops existing.
    token="$("$BUILD_DIR/gcp/github_app.sh")"
    [ -z "${GITHUB_ACTIONS:-}" ] || echo "::add-mask::$token"
    jit_file="$(mktemp)"
    jq -nc --arg name "$name-$(date +%s)" --arg os "$os_label" \
        --arg label "ue-release-$platform-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT" \
        '{name: $name, runner_group_id: 1, labels: ["self-hosted", $os, "X64", $label], work_folder: "_work"}' |
        GH_TOKEN="$token" gh api -X POST "repos/$GITHUB_REPO/actions/runners/generate-jitconfig" --input - \
            --jq .encoded_jit_config >"$jit_file"

    for zone in $GCP_ZONES; do
        log "starting $name in $zone from $image"
        # No service account: nothing on the VM can call Google Cloud, whatever the build runs.
        if error="$(gc compute instances create "$name" --zone="$zone" \
            --machine-type="$GCP_MACHINE_TYPE" --image="$image" \
            --boot-disk-type=hyperdisk-balanced --boot-disk-size="${GCP_DISK_GB}GB" \
            --boot-disk-provisioned-iops="$GCP_DISK_IOPS" --boot-disk-provisioned-throughput="$GCP_DISK_MBPS" \
            --max-run-duration="$GCP_MAX_RUN" --instance-termination-action=DELETE \
            --no-restart-on-failure --no-service-account --no-scopes \
            --network-interface=subnet=release-build,nic-type=GVNIC --tags=release-build \
            --labels="purpose=release,run=$GITHUB_RUN_ID" --metadata=block-project-ssh-keys=true \
            --metadata-from-file="$startup,jit-config=$jit_file" 2>&1)"; then
            rm -f "$jit_file"
            return 0
        fi
        case "$error" in
            *ZONE_RESOURCE_POOL_EXHAUSTED*|*"does not have enough resources"*|*"does not exist in zone"*)
                log "$zone has no capacity" ;;
            *) rm -f "$jit_file"; die "cannot start $name: $error" ;;
        esac
    done
    rm -f "$jit_file"
    die "no zone in '$GCP_ZONES' has capacity for $GCP_MACHINE_TYPE"
}

# One line per platform still being watched: "<platform> <starts so far> <last start time>"
supervise() {
    local watching="" platform state failed=0 next starts started
    for platform in windows linux; do
        if already_succeeded "$platform"; then
            log "$platform already succeeded in an earlier attempt"
        else
            start_vm "$platform"
            watching="$watching$platform 1 $(date +%s)"$'\n'
        fi
    done

    while [ -n "$watching" ]; do
        sleep "$POLL_SECONDS"
        next=""
        while read -r platform starts started; do
            [ -n "$platform" ] || continue
            # One failed API call must not abandon a VM.
            state="$(job_state "$platform")" || { next="$next$platform $starts $started"$'\n'; continue; }
            case "$state" in
                completed*)
                    log "$platform build finished: ${state#completed }"
                    [ "$state" = "completed success" ] || failed=1
                    delete_vm "$platform"
                    continue
                    ;;
                in_progress*) ;;
                *)
                    if [ $(($(date +%s) - started)) -ge "$BOOT_LIMIT_SECONDS" ]; then
                        gc compute instances get-serial-port-output "$(vm_name "$platform")" \
                            --zone="$(vm_zone "$platform")" 2>/dev/null | tail -50 || true
                        delete_vm "$platform"
                        [ "$starts" -lt "$MAX_STARTS" ] || die "the $platform VM did not take its job after $starts tries"
                        log "$platform VM never took its job; starting another"
                        start_vm "$platform"
                        starts=$((starts + 1)) started="$(date +%s)"
                    fi
                    ;;
            esac
            next="$next$platform $starts $started"$'\n'
        done <<<"$watching"
        watching="$next"
    done
    [ "$failed" = 0 ] || die "a GCP build failed; this job fails with it so that 'Re-run failed jobs' starts a new VM"
}

stop() {
    local vms failed=0 name zone
    vms="$(gc compute instances list --filter="labels.run=$GITHUB_RUN_ID AND labels.purpose=release" \
        --format='value(name,zone.basename())')"
    while read -r name zone; do
        [ -n "$name" ] || continue
        log "deleting $name"
        gc compute instances delete "$name" --zone="$zone" || failed=1
    done <<<"$vms"
    [ "$failed" = 0 ] || die "a VM could not be deleted; Compute Engine deletes it $GCP_MAX_RUN after it started"
}

case "${1:-}" in
    supervise) trap cancel_if_stranded EXIT; supervise ;;
    stop) stop ;;
    *) sed -n '3,6s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
