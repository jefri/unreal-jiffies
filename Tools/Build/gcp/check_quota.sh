#!/usr/bin/env bash
# Checks that the project may run both build VMs at once, and bake the larger image.
# Usage: check_quota.sh [--gpus <number>] [--request]
#   --gpus     Check instead that VMs may use this many of versions.env's GPU at once. Releases need none.
#   --request  Ask Google for each limit that is too low. Google may take a day or two to answer.
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/../lib.sh"
require_cloud
need gcloud jq curl
usage() { sed -n '3,5s/^# \{0,1\}//p' "$0" >&2; exit 2; }
REQUEST=0 GPUS=0
while [ $# -gt 0 ]; do
    case "$1" in
        --request) REQUEST=1 ;;
        --gpus) [[ "${2:-}" =~ ^[1-9][0-9]*$ ]] || usage; GPUS="$2"; shift ;;
        *) usage ;;
    esac
    shift
done
WHY="Two short-lived VMs that build game releases in parallel."
[ "$GPUS" = 0 ] || WHY="Short-lived VMs that test game releases on a GPU and render demo videos of the game."
FAMILY="$(cut -d- -f1 <<<"$GCP_MACHINE_TYPE" | tr '[:lower:]' '[:upper:]')"
CPUS=$((2 * ${GCP_MACHINE_TYPE##*-}))
# images/bake.sh gives the Windows bake a 200 GB system disk and a 600 GB scratch disk.
DISK_GB=$((2 * GCP_DISK_GB))
[ "$DISK_GB" -ge 800 ] || DISK_GB=800

quotas="$(mktemp)"
trap 'rm -f "$quotas"' EXIT
api() { # api <method> <path> [body]
    printf 'header = "Authorization: Bearer %s"\n' "$(gcloud auth print-access-token)" |
        curl -sS --fail-with-body -X "$1" -K - -H "x-goog-user-project: $GCP_PROJECT" -H 'Content-Type: application/json' \
            ${3:+--data "$3"} "https://cloudquotas.googleapis.com/v1/projects/$GCP_PROJECT_NUMBER/locations/global/$2"
}

page=""
while :; do
    response="$(api GET "services/compute.googleapis.com/quotaInfos?pageSize=500&pageToken=$page")" ||
        die "cannot read quotas; is cloudquotas.googleapis.com enabled in $GCP_PROJECT? $response"
    jq -c '.quotaInfos[]?' <<<"$response" >>"$quotas"
    page="$(jq -r '.nextPageToken // ""' <<<"$response")"
    [ -n "$page" ] || break
done

# request <quota ID> <value> <vm family or ""> <region or "">
request() {
    local name body
    name="$(tr '[:upper:]' '[:lower:]' <<<"release-$1" | cut -c1-60)"
    body="$(jq -nc --arg why "$WHY" --arg id "$1" --arg value "$2" --arg family "$3" --arg region "$4" \
        --arg email "$(gcloud config get-value account 2>/dev/null)" '{
            service: "compute.googleapis.com", quotaId: $id, contactEmail: $email,
            quotaConfig: {preferredValue: $value},
            dimensions: ({} + (if $region != "" then {region: $region} else {} end)
                            + (if $family != "" then {vm_family: $family} else {} end)),
            justification: $why}')"
    # allowMissing creates the request, or changes the one made earlier.
    api PATCH "quotaPreferences/$name?allowMissing=true" "$body" >/dev/null && printf '        requested %s\n' "$2"
}

short=0
# check <label> <needed> <quota ID> <vm family or ""> <region or "">
# A quota has one value per combination of dimensions. The entry naming this region and family
# wins over a general one; -1 means unlimited.
check() {
    local limit
    limit="$(jq -rs --arg id "$3" --arg region "$GCP_REGION" --arg family "$4" '
        [.[] | select(.quotaId | test("^(" + $id + ")$"; "i")) | .dimensionsInfos[]?
         | (.dimensions // {}) as $d
         | select(($d.region // $region) == $region and ($d.vm_family // $family) == $family
                  and ($family == "" or $d.vm_family != null or (.applicableLocations // [$region] | index($region))))
         | {rank: ($d | length), value: (.details.value // "0" | tonumber)}]
        | sort_by(-.rank) | .[0].value // "missing"' "$quotas")"
    if [ "$limit" = missing ]; then
        printf '  ????  %s: no such quota in the project; look it up in the console\n' "$1"; short=1
    elif [ "$limit" = -1 ] || [ "$limit" -ge "$2" ]; then
        printf '  ok    %s: limit %s, need %s\n' "$1" "$limit" "$2"
    else
        printf '  FAIL  %s: limit %s, need %s\n' "$1" "$limit" "$2"; short=1
        [ "$REQUEST" = 0 ] || request "$3" "$2" "$4" "$5"
    fi
}
if [ "$GPUS" != 0 ]; then
    # Both limits apply. A new project may use one GPU of most kinds in each region, but none in total.
    check "GPUs in all regions" "$GPUS" GPUS-ALL-REGIONS-per-project "" ""
    check "$GCP_GPU GPUs in $GCP_REGION" "$GPUS" "$GCP_GPU-GPUS-per-project-region" "" "$GCP_REGION"
else
    check "$FAMILY vCPUs in $GCP_REGION" "$CPUS" CPUS-PER-VM-FAMILY-per-project-region "$FAMILY" "$GCP_REGION"
    check "vCPUs in all regions" "$CPUS" CPUS-ALL-REGIONS-per-project "" ""
    check "Hyperdisk Balanced GB" "$DISK_GB" HDB-TOTAL-GB-per-project-region "" "$GCP_REGION"
    check "Hyperdisk Balanced MB/s" $((2 * GCP_DISK_MBPS)) HDB-TOTAL-THROUGHPUT-per-project-region "" "$GCP_REGION"
fi
if [ "$short" = 1 ]; then
    [ "$REQUEST" = 1 ] || die "ask for more by adding --request"
    die "waiting for Google: https://console.cloud.google.com/iam-admin/quotas?project=$GCP_PROJECT"
fi
