#!/usr/bin/env bash
# Checks that this Mac can make a release, and reports every problem at once.
set -uo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/../lib.sh"

# The first build copies the installed engine; later ones only need the copy (see engine.sh).
ENGINE="$RELEASE_HOME/UE_$UE_VERSION/Engine"
[ -d "$ENGINE" ] || ENGINE="${JIFFIES_ENGINE_SOURCE:-/Users/Shared/Epic Games/UE_${UE_VERSION%.*}}/Engine"
# A cold build writes about 25 GB, and the app is copied and zipped twice for notarization.
MIN_FREE_GB="${JIFFIES_MIN_FREE_GB:-80}"
problems=0
ok() { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; problems=$((problems + 1)); }
warn() { printf '  warn  %s\n' "$*"; }

if message="$("$BUILD_DIR/mac/find_xcode.sh" "$XCODE_VERSION" 2>&1)"; then
    ok "Xcode $XCODE_VERSION"
    if DEVELOPER_DIR="$message" xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1; then
        ok "Xcode first launch is done"
    else
        bad "Xcode $XCODE_VERSION needs: sudo DEVELOPER_DIR='$message' xcodebuild -runFirstLaunch"
    fi
else
    bad "$message"
fi

found="$(engine_version "$ENGINE" 2>&1)" || true
if [ "$found" = "$UE_VERSION" ]; then ok "Unreal Engine $UE_VERSION"; else bad "Unreal Engine: ${found}, need $UE_VERSION"; fi

free="$(df -g "$HOME" | awk 'NR == 2 {print $4}')"
if [ "$free" -ge "$MIN_FREE_GB" ]; then ok "$free GB free"; else bad "$free GB free, need $MIN_FREE_GB GB"; fi

for tool in git git-lfs gh jq uv uvx; do
    if command -v "$tool" >/dev/null; then ok "$tool"; else bad "$tool is not installed"; fi
done

if [ "$MAC_SIGN" = 1 ]; then
    count="$(security find-identity -v -p codesigning | grep -c '"Developer ID Application: ')"
    if [ "$count" -ge 1 ]; then ok "Developer ID certificate"; else bad "no Developer ID Application certificate in the keychain"; fi
    if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
        ok "notarytool profile $NOTARY_PROFILE"
    else
        bad "no working notarytool profile: xcrun notarytool store-credentials $NOTARY_PROFILE"
    fi
else
    warn "the app will not be signed or notarized (MAC_SIGN=0)"
fi

if (cd "$REPO_ROOT" && grep -q Tools/Build/hooks/pre-push "$(git rev-parse --git-path hooks/pre-push)") 2>/dev/null; then
    ok "pushes are checked first"
else
    warn "pushes are not checked first: run ./build.sh --install-hook"
fi

pin="$(git -C "$PLUGIN_ROOT" rev-parse HEAD)"
if grep -Fq "jefri/unreal-jiffies/.github/workflows/release.yml@$pin" "$REPO_ROOT/.github/workflows/release.yml" 2>/dev/null; then
    ok "workflow and plugin use the same revision"
else
    warn "check the Unreal Jiffies revision in .github/workflows/release.yml"
fi

pmset -g batt | grep -q "AC Power" || warn "running on battery"
if pgrep -qf 'UnrealEditor|UnrealBuildTool'; then warn "Unreal is running; the build will be slower"; fi

[ "$problems" = 0 ] || die "$problems problem(s) above"
log "this Mac is ready"
