#!/usr/bin/env bash
# Builds one VM image: a stock OS, the pinned SDKs, and Unreal compiled from Epic's source.
# Usage: bake.sh <windows|linux> <version number> [--keep | --resume], for example: bake.sh linux 1
#
# --keep    If the bake fails, leave the VM running, so that --resume can continue it. The VM costs
#           money until then, and deletes itself 10 hours after it started.
# --resume  Continue a kept VM with the current scripts, from the stage that failed. Implies --keep.
#
# Run it only when versions.env changes. It takes several hours on a c3d-highcpu-30, then prints the
# image name to put in Build/UnrealJiffies.env.
#
# Epic offers no unattended download of the launcher's engine, so the VM compiles the pinned commit
# of the public source. Downloading it accepts Epic's EULA (LICENSE.md in that repository).
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/../lib.sh"
require_cloud
need gcloud
OS="${1:-}" NUMBER="${2:-}" MODE="${3:-}"
[[ "$OS" =~ ^(windows|linux)$ && "$NUMBER" =~ ^[0-9]+$ && "$MODE" =~ ^(--keep|--resume)?$ ]] || { sed -n '3p' "$0" | sed 's/^# //' >&2; exit 2; }

IMAGE="$GCP_PROJECT-ue${UE_VERSION//./}-$OS-v$NUMBER"
VM="bake-$OS-v$NUMBER"
ZONE="${GCP_ZONES%% *}"
case "$OS" in
    windows) BASE=(--image-family=windows-2022 --image-project=windows-cloud) DISK=200 SCRATCH=600
        STARTUP=windows-startup-script-ps1=$BUILD_DIR/images/windows.ps1 ;;
    linux) BASE=(--image-family=ubuntu-2204-lts --image-project=ubuntu-os-cloud) DISK=120 SCRATCH=500
        STARTUP=startup-script=$BUILD_DIR/images/linux.sh ;;
esac
gc() { gcloud --project="$GCP_PROJECT" --quiet "$@"; }

gc compute images describe "$IMAGE" >/dev/null 2>&1 && die "$IMAGE already exists; use the next number"
FINISHED=0
same_vm() {
    [ "$(gc compute instances describe "$VM" --zone="$ZONE" --format='value(id)')" = "$INSTANCE_ID" ]
}
cleanup() {
    [ "$FINISHED" = 1 ] || [ -z "$MODE" ] || return 0
    same_vm || { log "cannot confirm ownership of $VM, leaving it alone"; return 0; }
    [ "$FINISHED" = 1 ] || log "bake did not finish; deleting $VM"
    gc compute instances delete "$VM" --zone="$ZONE" >/dev/null 2>&1 || true
}
fail() {
    local log
    log="$(mktemp -t "bake-$OS")"
    gc compute instances get-serial-port-output "$VM" --zone="$ZONE" >"$log" 2>/dev/null || true
    if [ -n "$MODE" ]; then
        log "$VM is still there and costs money. Fix the script and run: bake.sh $OS $NUMBER --resume"
        log "Or delete it: gcloud --project=$GCP_PROJECT compute instances delete $VM --zone=$ZONE"
    fi
    die "$1 (console output in $log)"
}
STARTED="$(date +%s)" ATTEMPT="$(date +%s)" STATE=""
if [ "$MODE" = --resume ]; then
    info="$(gc compute instances describe "$VM" --zone="$ZONE" --format='value(id,status,labels.purpose)')" || die "there is no $VM to resume"
    read -r INSTANCE_ID STATE PURPOSE <<<"$info"
    [[ "$INSTANCE_ID" =~ ^[0-9]+$ && "$PURPOSE" = image-bake && "$STATE" =~ ^(RUNNING|TERMINATED)$ ]] ||
        die "$VM is not a resumable image bake"
    log "resuming $VM"
    if [ "$STATE" = RUNNING ]; then
        gc compute instances add-metadata "$VM" --zone="$ZONE" --metadata="attempt=$ATTEMPT" \
            --metadata-from-file="$STARTUP,versions=$BUILD_DIR/versions.env"
        gc compute instances reset "$VM" --zone="$ZONE"
    fi # A stopped VM finished its work and only has to be saved.
else
    log "starting $VM"
    INSTANCE_ID="$(gc compute instances create "$VM" --zone="$ZONE" --machine-type="$GCP_MACHINE_TYPE" "${BASE[@]}" \
        --boot-disk-type=hyperdisk-balanced --boot-disk-size="${DISK}GB" \
        --boot-disk-provisioned-iops="$GCP_DISK_IOPS" --boot-disk-provisioned-throughput="$GCP_DISK_MBPS" \
        --create-disk="name=$VM-scratch,device-name=scratch,size=${SCRATCH}GB,type=hyperdisk-balanced,provisioned-iops=$GCP_DISK_IOPS,provisioned-throughput=$GCP_DISK_MBPS,auto-delete=yes" \
        --max-run-duration=10h --instance-termination-action=DELETE --no-restart-on-failure \
        --no-service-account --no-scopes \
        --network-interface=subnet=release-build,nic-type=GVNIC --tags=release-build,image-bake --labels=purpose=image-bake \
        --metadata="enable-guest-attributes=TRUE,block-project-ssh-keys=true,attempt=$ATTEMPT" \
        --metadata-from-file="$STARTUP,versions=$BUILD_DIR/versions.env" --format='value(id)')"
    [[ "$INSTANCE_ID" =~ ^[0-9]+$ ]] || die "could not identify $VM"
fi
# A failed create may mean another bake already owns this name.
trap cleanup EXIT

LAST="" ENDED=0
while [ "$STATE" != TERMINATED ]; do
    sleep 60
    STATUS="$(gc compute instances get-guest-attributes "$VM" --zone="$ZONE" --query-path=bake/status \
        --format='value(value)' 2>/dev/null || true)"
    # Each report starts with its attempt, so a resumed VM's old result is not mistaken for a new one.
    case "$STATUS" in "$ATTEMPT "*) STATUS="${STATUS#* }" ;; *) STATUS="" ;; esac
    if [ "$STATUS" != "$LAST" ]; then log "$((($(date +%s) - STARTED) / 60)) min: ${STATUS:-no status}"; LAST="$STATUS"; fi
    case "$STATUS" in
        ok) break ;;
        failed*)
            fail "$STATUS" ;;
    esac
    # The VM reports its own failures, unless its script was killed. The console shows that it ended,
    # and a second look a minute later rules out a result that arrived in between.
    if [ -n "$STATUS" ] && gc compute instances get-serial-port-output "$VM" --zone="$ZONE" 2>/dev/null |
        awk '/=== bake: / {ended = 0} /Finished running startup scripts/ {ended = 1} END {exit !ended}'; then
        ENDED=$((ENDED + 1))
        [ "$ENDED" -lt 2 ] || fail "the script on $VM ended without a result"
    fi
    # A failed query says nothing about the VM, so only a clear answer ends the bake.
    if STATE="$(gc compute instances describe "$VM" --zone="$ZONE" --format='value(status)' 2>&1)"; then
        [ "$STATE" = RUNNING ] || die "$VM is $STATE"
    elif [[ "$STATE" == *"was not found"* ]]; then
        die "$VM no longer exists"
    fi
done

log "saving $IMAGE"
same_vm || die "$VM disappeared or was replaced"
gc compute instances stop "$VM" --zone="$ZONE" || fail "could not stop $VM"
gc compute images create "$IMAGE" --source-disk="$VM" --source-disk-zone="$ZONE" \
    --storage-location="$GCP_REGION" --labels="engine-commit=$UE_COMMIT,purpose=release" \
    --description="Unreal Engine $UE_VERSION at $UE_COMMIT. Built by Tools/Build/images/bake.sh." || {
    # A laptop that sleeps loses its connection while Google carries on, so ask before giving up.
    for try in 1 2 3 4 5 6; do
        [ "$(gc compute images describe "$IMAGE" --format='value(status)' 2>/dev/null)" = READY ] && break
        [ "$try" = 6 ] && fail "could not save $IMAGE"
        sleep 30
    done
}
FINISHED=1
gc compute images describe "$IMAGE" --format='value(diskSizeGb, archiveSizeBytes)'
log "done in $((($(date +%s) - STARTED) / 60)) min. Set GCP_IMAGE_$(tr '[:lower:]' '[:upper:]' <<<"$OS")=$IMAGE in Build/UnrealJiffies.env"
