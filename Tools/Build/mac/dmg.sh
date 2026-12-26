#!/usr/bin/env bash
# Packs an .app into a disk image that shows how to install it.
# Usage: dmg.sh <path to .app> <path to .dmg>
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/../lib.sh"
need uvx
APP="$1" DMG="$2"
HERE="$BUILD_DIR/mac/dmg"
ART="$REPO_ROOT/Build/Mac/DMG"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ICON=""
if [ -f "$ART/badge.png" ]; then
    need uv
    ICON="$WORK/volume.icns"
    uv run --no-project --with "pillow==$PILLOW_VERSION" python "$HERE/volume_icon.py" "$ART/badge.png" "$ICON"
fi
uvx --from "dmgbuild==$DMGBUILD_VERSION" dmgbuild -s "$HERE/settings.py" -D "app=$APP" -D "art=$ART" \
    -D "icon=$ICON" "$GAME_TITLE" "$DMG"

# What players will copy out of it must still be the app that was signed.
MOUNT="$WORK/mount"
mkdir "$MOUNT"
trap 'hdiutil detach -quiet "$MOUNT" 2>/dev/null || true; rmdir "$MOUNT" 2>/dev/null && rm -rf "$WORK"' EXIT
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$MOUNT" "$DMG"
codesign --verify --deep --strict "$MOUNT/$(basename "$APP")"
[ -z "$ICON" ] || cmp -s "$MOUNT/.VolumeIcon.icns" "$ICON" || die "$DMG does not have its drive icon"
[ "$(readlink "$MOUNT/Applications")" = /Applications ] || die "$DMG has no Applications shortcut"
