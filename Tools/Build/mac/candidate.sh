#!/usr/bin/env bash
# Builds the Mac package before the release, so that the package a person played is the one released.
# Usage:
#   candidate.sh build [commit]             Build the package that a release of this commit would get
#                                           (default: HEAD), and unpack it to play. 14 to 21 minutes.
#   candidate.sh accept [commit]            Record that it was played and is good.
#   candidate.sh use <commit> <version> <toolchain> <dir> <crash-mode>
#                                           For package.sh: put the accepted package's release files
#                                           in <dir>. Fails if there is none that fits exactly.
#
# A package fits only its own commit. The release still checks its commit, engine and checksum.
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/../lib.sh"
need git jq
HOME_DIR="$RELEASE_HOME"
CANDIDATES="$HOME_DIR/candidates"

commit_of() { git -C "$REPO_ROOT" rev-parse --verify --quiet "$1^{commit}" || die "no commit $1"; }

build() {
    local commit dir checkout package
    commit="$(commit_of "$1")"
    dir="$CANDIDATES/$commit"
    [ ! -e "$dir/accepted" ] || die "${commit:0:10} already has an accepted package: $dir"
    if [ -z "${JIFFIES_CANDIDATE_LOCKED:-}" ]; then
        mkdir -p "$CANDIDATES"
        JIFFIES_CANDIDATE_LOCKED=1 exec lockf -t 0 -k "$CANDIDATES/lock" "$BUILD_DIR/mac/candidate.sh" build "$commit"
    fi

    # As clean as the runner's own checkout: nothing uncommitted, ignored or left from another build.
    checkout="$HOME_DIR/candidate-checkout"
    [ -d "$checkout/.git" ] || git clone -q --no-checkout "$REPO_ROOT" "$checkout"
    git -C "$checkout" lfs install --local --skip-repo >/dev/null
    git -C "$checkout" config lfs.storage "$(cd "$REPO_ROOT" && cd "$(git rev-parse --git-common-dir)" && pwd)/lfs"
    git -C "$checkout" fetch -q --force --prune --tags "$REPO_ROOT" "$commit" "+refs/heads/*:refs/remotes/origin/*"
    git -C "$checkout" checkout -q --force --detach "$commit"
    git -C "$checkout" clean -qffdx
    git -C "$checkout" submodule sync --recursive
    git -C "$checkout" submodule update --init --recursive --force
    git -C "$checkout" submodule foreach --quiet --recursive 'git clean -qffdx'

    # An earlier package of this commit that nobody accepted
    rm -rf "${CANDIDATES:?}/${commit:?}"
    caffeinate -i "$checkout/Plugins/UnrealJiffies/Tools/Build/package.sh" Mac "candidate-${commit:0:10}" "$dir"
    package="$(find "$dir" -maxdepth 1 -name '*.dmg')"
    mkdir "$dir/play" "$dir/mount"
    hdiutil attach -quiet -nobrowse -readonly -mountpoint "$dir/mount" "$package"
    ditto "$dir/mount/$PACKAGE_NAME.app" "$dir/play/$PACKAGE_NAME.app"
    hdiutil detach -quiet "$dir/mount" && rmdir "$dir/mount"
    log "play it: open $(find "$dir/play" -maxdepth 1 -name '*.app')"
    log "if it is good: ./build.sh --accept ${commit:0:10}"
}

accept() {
    local commit dir record package
    commit="$(commit_of "$1")"
    dir="$CANDIDATES/$commit"
    record="$(find "$dir" -maxdepth 1 -name '*.dmg.json' 2>/dev/null)" || true
    [ -f "$record" ] || die "${commit:0:10} has no package; run ./build.sh --candidate ${commit:0:10}"
    package="${record%.json}"
    [ "$(sha256 "$package")" = "$(jq -r .sha256 "$record")" ] || die "$package changed after it was built"
    jq -r .sha256 "$record" >"$dir/accepted"
    log "accepted: a release tag on ${commit:0:10} will use $(basename "$package") for the Mac"
}

use() {
    local commit="$1" version="$2" toolchain="$3" out="$4" mode="$5" dir record package sum name game signed=false
    dir="$CANDIDATES/$commit"
    [ -f "$dir/accepted" ] || { log "no accepted package for ${commit:0:10}"; return 1; }
    sum="$(cat "$dir/accepted")"
    record="$(find "$dir" -maxdepth 1 -name '*.dmg.json')"
    package="${record%.json}"
    [ "$MAC_SIGN" = 0 ] || signed=true
    game="$(game_version)"
    if ! jq -e --arg commit "$commit" --arg engine "$UE_VERSION" --arg toolchain "$toolchain" --arg sum "$sum" --arg game "$game" --argjson signed "$signed" --arg mode "$mode" \
        '.commit == $commit and .crash_reporting == $mode and .game_version == $game and .engine == $engine and .toolchain == $toolchain and .signed == $signed and .sha256 == $sum' "$record" >/dev/null; then
        log "the accepted package was built another way: $(jq -c '{commit, game_version, engine, toolchain, signed}' "$record")"
        return 1
    fi
    if [ "$(sha256 "$package")" != "$sum" ]; then
        log "the accepted package changed after it was accepted"
        return 1
    fi
    if [ ! -f "$package.symbols.tar.gz" ]; then
        log "the accepted package has no symbols for its crash reports"
        return 1
    fi
    name="$(asset_name "$version" Mac)"
    # publish compares the stored file with this checksum, so a bad copy cannot be released.
    cp "$package" "$out/$name"
    cp "$package.symbols.tar.gz" "$out/$name.symbols.tar.gz"
    printf '%s  %s\n' "$sum" "$name" >"$out/$name.sha256"
    jq --arg name "$name" '.accepted_as = .package | .package = $name' "$record" >"$out/$name.json"
    log "$name: using the accepted $(basename "$package")"
}

case "${1:-}/$#" in
    build/1|build/2) build "${2:-HEAD}" ;;
    accept/1|accept/2) accept "${2:-HEAD}" ;;
    use/6) use "$2" "$3" "$4" "$5" "$6" ;;
    *) sed -n '3,9s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
