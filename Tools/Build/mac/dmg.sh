#!/usr/bin/env bash
# Packs an .app into a disk image that shows how to install it.
# Usage: dmg.sh <path to .app> <path to .dmg>
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/../lib.sh"
need uvx
APP="$1" DMG="$2"
HERE="$BUILD_DIR/mac/dmg"

uvx --from "dmgbuild==$DMGBUILD_VERSION" dmgbuild -s "$HERE/settings.py" -D "app=$APP" -D "art=$REPO_ROOT/Build/Mac/DMG" "$GAME_TITLE" "$DMG"

# What players will copy out of it must still be the app that was signed.
MOUNT="$(mktemp -d)"
trap 'hdiutil detach -quiet "$MOUNT" 2>/dev/null || true; rmdir "$MOUNT" 2>/dev/null || true' EXIT
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$MOUNT" "$DMG"
codesign --verify --deep --strict "$MOUNT/$(basename "$APP")"
[ "$(readlink "$MOUNT/Applications")" = /Applications ] || die "$DMG has no Applications shortcut"
