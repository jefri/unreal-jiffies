#!/usr/bin/env bash
# Build the working tree, including local edits. A precompiled header in the editor checkout
# may point to a different engine. Keep generated files and temporary ini overrides separate.
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/../lib.sh"
version="$(version_from_tag "release/${1:-local}")"
cd "$REPO_ROOT"
mkdir -p "$RELEASE_HOME"
workspace="$(mktemp -d "$RELEASE_HOME/local.XXXXXXXX")"
trap 'rm -rf "$workspace"' EXIT
git clone -q --no-checkout "$REPO_ROOT" "$workspace"
git -C "$workspace" read-tree HEAD

# Copy the working files, including materialized LFS content. Skip files deleted since HEAD.
working_files() {
    local prefix="$1" path
    git -C "$REPO_ROOT/$prefix" ls-files -z --cached --others --exclude-standard --deduplicate |
        while IFS= read -r -d '' path; do
            path="$prefix$path"
            if [ -f "$path" ] || [ -L "$path" ]; then
                printf './%s\0' "$path"
            elif [ -e "$path/.git" ]; then
                working_files "$path/"
            fi
        done
}
working_files "" | tar -cf - --null -T - | tar -xf - -C "$workspace"

caffeinate -i "$workspace/Plugins/UnrealJiffies/Tools/Build/package.sh" Mac "$version" "$REPO_ROOT/Saved/Releases/$version"
