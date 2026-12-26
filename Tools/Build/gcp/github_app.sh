#!/usr/bin/env bash
# Prints a one-hour GitHub token that can administer only this repository.
# The workflow's own token cannot register runners, so a private GitHub App does it.
# Its key is kept in Google Secret Manager, where only the release workflow can read it.
# Usage: github_app.sh            (needs gcloud signed in with access to the secret)
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/../lib.sh"
require_cloud
need gcloud jq openssl curl

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
api() { # api <method> <path> <bearer> [body]
    # The token goes through stdin, not the command line, where other processes could read it.
    printf 'header = "Authorization: Bearer %s"\n' "$3" |
        curl -fsS --retry 3 -X "$1" -K - -H 'Accept: application/vnd.github+json' \
            ${4:+--data "$4"} "https://api.github.com/$2"
}

secret="$(gcloud secrets versions access latest --secret=github-app --project="$GCP_PROJECT")"
app_id="$(jq -r .id <<<"$secret")"
now="$(date +%s)"
unsigned="$(printf '{"alg":"RS256","typ":"JWT"}' | b64url).$(
    printf '{"iat":%d,"exp":%d,"iss":"%s"}' "$((now - 60))" "$((now + 300))" "$app_id" | b64url)"
signature="$(printf '%s' "$unsigned" | openssl dgst -sha256 -sign <(jq -r .pem <<<"$secret") -binary | b64url)"
jwt="$unsigned.$signature"

installation="$(api GET "repos/$GITHUB_REPO/installation" "$jwt" | jq -r .id)"
body="$(jq -nc --arg repo "${GITHUB_REPO#*/}" '{repositories: [$repo], permissions: {administration: "write"}}')"
api POST "app/installations/$installation/access_tokens" "$jwt" "$body" | jq -r .token
