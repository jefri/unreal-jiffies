#!/usr/bin/env bash
# The GitHub release's side of the workflow. Needs GH_TOKEN with contents: write.
# Usage:
#   release.sh prepare <tag>            Create the draft, or reuse the one from an earlier attempt.
#                                       Prints version=... and sha=... for $GITHUB_OUTPUT.
#   release.sh upload <tag> <dir>       Upload one platform's files, replacing an earlier attempt's.
#   release.sh symbols <tag> <sha>      Give BugSplat the symbols it needs to read crash reports. Runs on
#                                       Linux. Needs SYMBOL_UPLOAD_CLIENT_ID and SYMBOL_UPLOAD_CLIENT_SECRET.
#   release.sh publish <tag> <sha>      Verify all three packages, then publish.
#
# Tags starting with release/test- are throwaway: publish verifies them and leaves the draft.
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/lib.sh"
need gh git    # The Windows build VM has no jq, and it runs upload.
export GH_REPO="$GITHUB_REPO"

release_state() { # prints none, draft or published
    local state
    if state="$(gh release view "$1" --json isDraft --jq 'if .isDraft then "draft" else "published" end' 2>&1)"; then
        printf '%s\n' "$state"
    elif [[ "$state" == *"release not found"* ]]; then
        echo none
    else
        die "cannot read release $1: $state"
    fi
}

check_tag() {
    local tag="$1" sha="$2" remote
    # An annotated tag's peeled commit follows the tag object.
    remote="$(git ls-remote origin "refs/tags/$tag" "refs/tags/$tag^{}" | tail -1 | cut -f1)"
    [ -n "$remote" ] && [ "$remote" = "$sha" ] || die "tag $tag now points at ${remote:-nothing}, but this run builds $sha"
}

prepare() {
    local tag="$1" version sha state notes
    version="$(version_from_tag "$tag")"
    case "$version" in
        test-*) ;;
        *) [ "$version" = "$(project_version)" ] || die "tag $tag does not match ProjectVersion $(project_version) in Config/DefaultGame.ini" ;;
    esac
    if [ -n "${GITHUB_ACTIONS:-}" ]; then require_cloud; fi
    if [ "$CRASH_REPORTS" = 1 ] && [ -z "$BUGSPLAT_DATABASE" ]; then die "missing BUGSPLAT_DATABASE"; fi
    sha="$(git rev-parse 'HEAD^{commit}')"
    check_tag "$tag" "$sha"
    state="$(release_state "$tag")"
    case "$state" in
        published) die "$tag is already published; use a new tag" ;;
        draft) log "reusing the draft for $tag" >&2 ;;
        none)
            notes="Built from $sha."
            [ "$MAC_SIGN" = 1 ] || notes="$notes

The macOS app is not notarized. After the first attempt to open it, allow it in System Settings > Privacy & Security."
            gh release create "$tag" --draft --verify-tag --title "$GAME_TITLE $version" --notes "$notes" >&2
            ;;
    esac
    printf 'version=%s\nsha=%s\n' "$version" "$sha"
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        # Use the same validated settings for authentication and for the fleet scripts.
        printf 'project=%s\nproject_number=%s\n' "$GCP_PROJECT" "$GCP_PROJECT_NUMBER"
    fi
}

upload() {
    local tag="$1" dir="$2" version platform valid=false
    version="$(version_from_tag "$tag")"
    [ "$(release_state "$tag")" = draft ] || die "$tag has no draft release"
    local package
    package="$(find "$dir" -maxdepth 1 \( -name '*.zip' -o -name '*.tar.xz' -o -name '*.dmg' \))"
    [ -f "$package" ] && [ -f "$package.sha256" ] && [ -f "$package.json" ] ||
        die "expected one package with its .sha256 and .json in $dir"
    for platform in Mac Win64 Linux; do
        if [ "${package##*/}" = "$(asset_name "$version" "$platform")" ]; then valid=true; fi
    done
    [ "$valid" = true ] || die "unexpected package name for $tag: $package"
    local files=("$package" "$package.sha256" "$package.json")
    if [ "$CRASH_REPORTS" = 1 ]; then
        [ -f "$package.symbols.tar.gz" ] || die "no symbols for $package"
        files+=("$package.symbols.tar.gz")
    fi
    gh release upload "$tag" --clobber "${files[@]}"
}

symbols() {
    local tag="$1" sha="$2" version work platform name file
    version="$(version_from_tag "$tag")"
    [ "$CRASH_REPORTS" = 1 ] || { log "BugSplat disabled"; return 0; }
    [ -n "$BUGSPLAT_DATABASE" ] || die "missing BUGSPLAT_DATABASE"
    [ -n "${SYMBOL_UPLOAD_CLIENT_ID:-}" ] && [ -n "${SYMBOL_UPLOAD_CLIENT_SECRET:-}" ] ||
        die "the BugSplat credentials are not set; see the Unreal Jiffies README"
    work="$(mktemp -d)"
    curl -fsSL --retry 5 -o "$work/symbol-upload" \
        "https://github.com/BugSplat-Git/symbol-upload/releases/download/v$SYMBOL_UPLOAD_VERSION/symbol-upload-linux"
    [ "$(sha256 "$work/symbol-upload")" = "$SYMBOL_UPLOAD_SHA256" ] || die "symbol-upload has the wrong checksum"
    chmod +x "$work/symbol-upload"
    for platform in Win64 Linux Mac; do
        name="$(asset_name "$version" "$platform").symbols.tar.gz"
        gh release download "$tag" --dir "$work" --pattern "$name" && [ -f "$work/$name" ] || die "$tag has no $name"
        mkdir "$work/$platform"
        tar -C "$work/$platform" -xzf "$work/$name"
        # The uploader reads the ID of Unreal's Linux symbols only when their name ends in .sym.
        for file in "$work/$platform"/*.psym; do
            [ ! -f "$file" ] || mv "$file" "${file%.psym}.sym"
        done
        # The credentials reach it through the environment.
        "$work/symbol-upload" -b "$BUGSPLAT_DATABASE" -a "$BUGSPLAT_APP" -v "$(crash_version "$sha")" \
            -d "$work/$platform" -f '**/*.{pdb,exe,sym,dSYM}' 2>&1 | tee "$work/log"
        # It succeeds even when it skips a file.
        ! grep -qi skipping "$work/log" || die "BugSplat's uploader skipped a file in $name"
        rm -rf "${work:?}/$name" "${work:?}/$platform"
        log "$name: sent to BugSplat"
    done
    rm -rf "$work"
}

publish() {
    local tag="$1" sha="$2" version assets work platform name want got problems=0
    need jq
    version="$(version_from_tag "$tag")"
    check_tag "$tag" "$sha"
    [ "$(release_state "$tag")" = draft ] || die "$tag has no draft release"
    assets="$(gh release view "$tag" --json assets --jq .assets)"
    work="$(mktemp -d)"
    for platform in Win64 Linux Mac; do
        name="$(asset_name "$version" "$platform")"
        if ! gh release download "$tag" --dir "$work" --pattern "$name.sha256" --pattern "$name.json" ||
            [ ! -f "$work/$name.sha256" ] || [ ! -f "$work/$name.json" ]; then
            log "$name: checksum or build record is missing"; problems=$((problems + 1)); continue
        fi
        want="sha256:$(cut -d' ' -f1 "$work/$name.sha256")"
        # GitHub hashes what it received, so this compares the stored bytes with the built ones.
        got="$(jq -r --arg name "$name" '.[] | select(.name == $name and .state == "uploaded") | .digest // ""' <<<"$assets")"
        if [ "$got" != "$want" ]; then
            log "$name: stored ${got:-nothing}, built $want"; problems=$((problems + 1)); continue
        fi
        if ! jq -e --arg sha "$sha" --arg engine "$UE_VERSION" --arg sum "${want#sha256:}" \
            --arg name "$name" --arg mode "$CRASH_REPORTS" \
            '.commit == $sha and .engine == $engine and .sha256 == $sum and .package == $name and .crash_reporting == $mode' "$work/$name.json" >/dev/null; then
            log "$name: build record does not match this release: $(jq -c '{commit, engine}' "$work/$name.json")"
            problems=$((problems + 1)); continue
        fi
        if [ "$platform" = Mac ] && [ "$MAC_SIGN" = 1 ] && ! jq -e .signed "$work/$name.json" >/dev/null; then
            log "$name: not signed and notarized"; problems=$((problems + 1)); continue
        fi
        log "$name: verified"
    done
    [ "$problems" = 0 ] || die "$problems package(s) did not verify; $tag stays a draft"

    (cd "$work" && cat ./*.sha256 >SHA256SUMS)
    gh release upload "$tag" --clobber "$work/SHA256SUMS"
    rm -rf "$work"
    case "$version" in
        test-*) log "$tag is a test, so it stays a draft" ;;
        *)
            check_tag "$tag" "$sha"
            gh release edit "$tag" --draft=false
            log "published $tag" ;;
    esac
}

case "${1:-}/$#" in
    prepare/2) prepare "$2" ;;
    upload/3) upload "$2" "$3" ;;
    symbols/3) symbols "$2" "$3" ;;
    publish/3) publish "$2" "$3" ;;
    *) sed -n '3,10s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
