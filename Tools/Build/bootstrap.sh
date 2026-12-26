#!/usr/bin/env bash
# One-time setup of the build fleet, in order. Safe to run again: finished steps are skipped.
# Every step that spends money, creates a credential or uses licensed software asks first.
# Usage: bootstrap.sh
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/lib.sh"
require_cloud
need gcloud gh jq terraform python3
TF=(terraform "-chdir=$BUILD_DIR/terraform")

confirm() {
    local answer
    printf '\n%s\nType yes to continue: ' "$1"
    read -r answer
    [ "$answer" = yes ] || die "stopped; nothing further was changed"
}

log "1/6 Google Cloud sign-in"
gcloud auth print-access-token >/dev/null 2>&1 || gcloud auth login
# Terraform uses the same sign-in, for the hour that a token lasts.
GOOGLE_OAUTH_ACCESS_TOKEN="$(gcloud auth print-access-token)"
export GOOGLE_OAUTH_ACCESS_TOKEN
number="$(gcloud projects describe "$GCP_PROJECT" --format='value(projectNumber)')"
[ "$number" = "$GCP_PROJECT_NUMBER" ] || die "$GCP_PROJECT is project number $number, expected $GCP_PROJECT_NUMBER"
[ "$(gcloud billing projects describe "$GCP_PROJECT" --format='value(billingEnabled)')" = True ] ||
    die "$GCP_PROJECT has no billing account"

log "2/6 quota"
# Enabling these is free, and quotas cannot be read without them.
gcloud services enable compute.googleapis.com cloudquotas.googleapis.com --project="$GCP_PROJECT"
"$BUILD_DIR/gcp/check_quota.sh"

log "3/6 Google Cloud resources"
if ! gcloud storage buckets describe "gs://${GCP_PROJECT}-tfstate" >/dev/null 2>&1; then
    confirm "Create the bucket gs://${GCP_PROJECT}-tfstate for Terraform's state (cents per month)?"
    gcloud services enable storage.googleapis.com cloudresourcemanager.googleapis.com serviceusage.googleapis.com --project="$GCP_PROJECT"
    gcloud storage buckets create "gs://${GCP_PROJECT}-tfstate" --project="$GCP_PROJECT" --location="$GCP_REGION" \
        --uniform-bucket-level-access --public-access-prevention
    gcloud storage buckets update "gs://${GCP_PROJECT}-tfstate" --versioning
fi
# Pin the repository and owner by numeric ID in the workload identity policy.
repo="$(gh api "repos/$GITHUB_REPO")"
[ "$(jq -r .full_name <<<"$repo")" = "$GITHUB_REPO" ] || die "check the spelling and case of GITHUB_REPO"
export TF_VAR_project="$GCP_PROJECT" TF_VAR_project_number="$GCP_PROJECT_NUMBER"
export TF_VAR_repository="$GITHUB_REPO" TF_VAR_region="$GCP_REGION"
TF_VAR_repository_id="$(jq -er .id <<<"$repo")"
TF_VAR_repository_owner_id="$(jq -er .owner.id <<<"$repo")"
export TF_VAR_repository_id TF_VAR_repository_owner_id
"${TF[@]}" init -input=false "-backend-config=bucket=${GCP_PROJECT}-tfstate"
"${TF[@]}" apply    # shows the plan and asks

log "4/6 GitHub App"
if [ -z "$(gcloud secrets versions list github-app --project="$GCP_PROJECT" --filter=state=ENABLED --format='value(name)')" ]; then
    confirm "Create a private GitHub App with administration access to $GITHUB_REPO, and store its key in Secret Manager?"
    python3 "$BUILD_DIR/gcp/setup_github_app.py" "$GITHUB_REPO" "$GCP_PROJECT"
fi
"$BUILD_DIR/gcp/github_app.sh" >/dev/null || die "the App cannot get a token; is it installed on $GITHUB_REPO?"

log "5/6 VM images"
for os in linux windows; do
    if [ "$os" = linux ]; then image="$GCP_IMAGE_LINUX"; else image="$GCP_IMAGE_WINDOWS"; fi
    if gcloud compute images describe "$image" --project="$GCP_PROJECT" >/dev/null 2>&1; then
        log "$image exists"
        continue
    fi
    confirm "Bake $image? This downloads and compiles Unreal Engine $UE_VERSION on a paid VM for several hours, under Epic's EULA$([ "$os" = linux ] || echo ' and the Visual Studio Build Tools licence')."
    "$BUILD_DIR/images/bake.sh" "$os" "${image##*-v}"
done

log "6/6 this Mac"
"$BUILD_DIR/hooks/install.sh"
"$BUILD_DIR/mac/preflight.sh"
log "ready. Try it with a throwaway tag: git tag release/test-1 && git push origin release/test-1"
