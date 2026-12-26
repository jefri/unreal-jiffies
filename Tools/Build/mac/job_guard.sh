#!/usr/bin/env bash
# GitHub's runner calls this before any step of a job (ACTIONS_RUNNER_HOOK_JOB_STARTED).
# A failure here ends the job, so nothing but the release workflow can use the owner's Mac.
# GitHub sets these variables itself, and a workflow cannot override them.
set -euo pipefail
expected="${JIFFIES_GITHUB_REPO:?}/.github/workflows/release.yml@refs/tags/release/"
deny() { echo "::error::Refused by job_guard.sh: $*"; exit 1; }
[ "${GITHUB_REPOSITORY:-}" = "$JIFFIES_GITHUB_REPO" ] || deny "repository '${GITHUB_REPOSITORY:-}'"
[ "${GITHUB_EVENT_NAME:-}" = push ] || deny "event '${GITHUB_EVENT_NAME:-}'"
case "${GITHUB_WORKFLOW_REF:-}" in
    "$expected"?*) ;;
    *) deny "workflow '${GITHUB_WORKFLOW_REF:-}'" ;;
esac
case "${GITHUB_REF:-}" in
    refs/tags/release/?*) ;;
    *) deny "ref '${GITHUB_REF:-}'" ;;
esac
