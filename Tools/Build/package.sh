#!/usr/bin/env bash
# Builds one Shipping package from this checkout and writes the release files for it.
# Usage: package.sh <Win64|Linux|Mac> <version> <output directory>
#
# The output directory is created, and must not already hold files. It receives:
#   <package>, <package>.sha256, <package>.json (what built it, how long each step took)
#   <package>.symbols.tar.gz, which turns the addresses in crash reports into function names
#
# UE_ENGINE          The engine's "Engine" directory. Each platform has a default; on the Mac it is
#                    a private copy of the engine (see mac/engine.sh).
# JIFFIES_XCODE_VERSION   Mac only: use another Xcode for a trial build. Refused in GitHub Actions.
# JIFFIES_CRASH_URL       Send crash reports to this address in a trial build. Refused in GitHub Actions.
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/lib.sh"

[ $# -eq 3 ] || { sed -n '3p' "$0" | sed 's/^# //' >&2; exit 2; }
PLATFORM="$1" VERSION="$(version_from_tag "release/$2")" OUT="$3"
PACKAGE="$(asset_name "$VERSION" "$PLATFORM")"
[ -z "$(ls -A "$OUT" 2>/dev/null)" ] || die "$OUT is not empty"
mkdir -p "$OUT"
OUT="$(cd -- "$OUT" && pwd)"
need git git-lfs

# Paths as the engine's own tools expect them.
native() { if [ "$PLATFORM" = Win64 ]; then cygpath -w "$1"; else printf '%s\n' "$1"; fi; }

case "$PLATFORM" in
    Win64) ENGINE="${UE_ENGINE:-/c/UE/Engine}" UAT=RunUAT.bat ARCHIVED=Windows ;;
    Linux) ENGINE="${UE_ENGINE:-/opt/UE/Engine}" UAT=RunUAT.sh ARCHIVED=Linux ;;
    Mac) ENGINE="${UE_ENGINE:-$("$BUILD_DIR/mac/engine.sh")}" UAT=RunUAT.sh ARCHIVED=Mac ;;
esac

# --- Check the inputs -------------------------------------------------------

[ "$(engine_version "$ENGINE")" = "$UE_VERSION" ] ||
    die "engine is $(engine_version "$ENGINE"), and versions.env pins $UE_VERSION"

case "$PLATFORM" in
    Win64)
        # shellcheck disable=SC2012
        TOOLCHAIN="$(ls -d "/c/Program Files/Microsoft Visual Studio/2022"/*/VC/Tools/MSVC/"$MSVC_VERSION".* \
            "/c/Program Files (x86)/Microsoft Visual Studio/2022"/*/VC/Tools/MSVC/"$MSVC_VERSION".* 2>/dev/null | head -1)" || true
        [ -n "$TOOLCHAIN" ] || die "MSVC $MSVC_VERSION is not installed"
        [ -d "/c/Program Files (x86)/Windows Kits/10/Include/$WINDOWS_SDK_VERSION" ] ||
            die "Windows SDK $WINDOWS_SDK_VERSION is not installed"
        # UBT wants the whole folder name, such as 14.44.35207; it refuses "14.44".
        MSVC_FOLDER="$(basename "$TOOLCHAIN")"
        TOOLCHAIN="MSVC $MSVC_FOLDER, Windows SDK $WINDOWS_SDK_VERSION"
        # UBT otherwise picks the newest compiler and SDK it finds.
        mkdir -p "$REPO_ROOT/Saved/UnrealBuildTool"
        cat >"$REPO_ROOT/Saved/UnrealBuildTool/BuildConfiguration.xml" <<XML
<?xml version="1.0" encoding="utf-8" ?>
<Configuration xmlns="https://www.unrealengine.com/BuildConfiguration">
  <WindowsPlatform>
    <Compiler>VisualStudio2022</Compiler>
    <CompilerVersion>$MSVC_FOLDER</CompilerVersion>
    <WindowsSdkVersion>$WINDOWS_SDK_VERSION</WindowsSdkVersion>
  </WindowsPlatform>
</Configuration>
XML
        # With these beside the game and the crash reporter, players need not install Visual C++.
        # Taken out now, so that a problem does not wait for the build to end.
        PYTHON="$(windows_python "$ENGINE")"
        mkdir "$OUT/runtime"
        "$PYTHON" "$(native "$BUILD_DIR/vc_runtime.py")" \
            "$(native "$ENGINE/Extras/Redist/en-us/vc_redist.x64.exe")" "$(native "$OUT/runtime")"
        ;;
    Linux)
        # Setup.sh installs the toolchain inside the engine, so nothing else can be picked up.
        SDK="$ENGINE/Extras/ThirdPartyNotUE/SDKs/HostLinux/Linux_x64/$LINUX_TOOLCHAIN"
        [ -d "$SDK" ] || [ -d "${LINUX_MULTIARCH_ROOT:-/nonexistent}" ] || die "$LINUX_TOOLCHAIN is not installed"
        TOOLCHAIN="$LINUX_TOOLCHAIN"
        need xz
        ;;
    Mac)
        if [ -n "${JIFFIES_XCODE_VERSION:-}" ]; then
            [ -z "${GITHUB_ACTIONS:-}" ] || die "JIFFIES_XCODE_VERSION is for trial builds only"
            log "WARNING: trial build with Xcode $JIFFIES_XCODE_VERSION; releases use $XCODE_VERSION"
            XCODE_VERSION="$JIFFIES_XCODE_VERSION"
        fi
        DEVELOPER_DIR="$("$BUILD_DIR/mac/find_xcode.sh" "$XCODE_VERSION")"
        export DEVELOPER_DIR
        TOOLCHAIN="Xcode $XCODE_VERSION, macOS $(sw_vers -productVersion)"
        ;;
esac

IMAGE=none
if [ -n "${GITHUB_ACTIONS:-}" ] && [ "$PLATFORM" != Mac ]; then
    require_cloud
    if [ "$PLATFORM" = Win64 ]; then IMAGE="$GCP_IMAGE_WINDOWS"; else IMAGE="$GCP_IMAGE_LINUX"; fi
fi
cd "$REPO_ROOT"
COMMIT="$(git rev-parse HEAD)"
GAME_VERSION="$(game_version)"
if [ -n "${JIFFIES_CRASH_URL:-}" ]; then
    [ -z "${GITHUB_ACTIONS:-}" ] || die "JIFFIES_CRASH_URL is for trial builds only"
    [[ "$JIFFIES_CRASH_URL" =~ ^https?://[a-zA-Z0-9.:/_-]+$ ]] || die "invalid JIFFIES_CRASH_URL"
    CRASH_URL="$JIFFIES_CRASH_URL"
elif [ "$CRASH_REPORTS" = 1 ]; then
    [[ "$BUGSPLAT_DATABASE" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "BUGSPLAT_DATABASE is empty or invalid"
    [[ "$BUGSPLAT_APP" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid BUGSPLAT_APP"
    CRASH_URL="https://$BUGSPLAT_DATABASE.bugsplat.com/post/ue4/$BUGSPLAT_APP/$(crash_version "$COMMIT")"
else
    log "crash uploads disabled"
    CRASH_URL=
fi
CRASH_MODE="$CRASH_REPORTS"
if [ -n "${JIFFIES_CRASH_URL:-}" ]; then CRASH_MODE=trial; fi
missing="$(git lfs ls-files | awk '$2 == "-"' | wc -l | tr -d ' ')"
[ "$missing" = 0 ] || die "$missing Git LFS files are still pointers; run 'git lfs pull'"
if [ -n "${GITHUB_ACTIONS:-}" ]; then
    [ -z "$(git status --porcelain)" ] || die "the checkout has local changes"
    # The owner may have built and played this commit's package already.
    if [ "$PLATFORM" = Mac ] && "$BUILD_DIR/mac/candidate.sh" use "$COMMIT" "$VERSION" "$TOOLCHAIN" "$OUT" "$CRASH_MODE"; then exit 0; fi
fi

# --- Build ------------------------------------------------------------------

# The game copies its [CrashReportClient] settings beside each crash for the reporter to read. The
# address names the commit, so it is written here, to a file that lasts as long as the build.
CRASH_CONFIG="Config/$ARCHIVED/${ARCHIVED}Engine.ini"
# The full version replaces the one in DefaultGame.ini.
VERSION_CONFIG="Config/$ARCHIVED/${ARCHIVED}Game.ini"
for config in "$CRASH_CONFIG" "$VERSION_CONFIG"; do
    [ ! -e "$config" ] || die "$config exists, and this script would overwrite it"
done
trap 'rm -f "$CRASH_CONFIG" "$VERSION_CONFIG"; rmdir "Config/$ARCHIVED" 2>/dev/null || true' EXIT
mkdir -p "Config/$ARCHIVED"
printf '[CrashReportClient]\nDataRouterUrl="%s"\n' "$CRASH_URL" >"$CRASH_CONFIG"
printf '[/Script/EngineSettings.GeneralProjectSettings]\nProjectVersion=%s\n' "$GAME_VERSION" >"$VERSION_CONFIG"

# -DDC=Cold is Epic's empty, separate cache. Cooked data never comes from an earlier build or from
# the editor's cache, at the cost of compiling every shader each time.
ARGS=(BuildCookRun
    "-project=$(native "$REPO_ROOT/${UE_PROJECT}.uproject")" "-target=$UE_PROJECT"
    "-platform=$PLATFORM" -clientconfig=Shipping
    -build -cook -stage -pak -iostore -compressed -nodebuginfo -crashreporter
    -archive "-archivedirectory=$(native "$OUT/archive")"
    "-AdditionalCookerOptions=-DDC=Cold"
    -ubtargs=-WaitMutex # A check before a push may be using the same engine.
    -nop4 -unattended -utf8output)
# Without -package, the Mac's archived app is only the executable, and UAT still reports success.
if [ "$PLATFORM" = Mac ]; then ARGS+=(-package); fi

# Other builds on the same machine would otherwise share and overwrite these logs.
uebp_LogFolder="$(native "$OUT/logs")"
export uebp_LogFolder

log "$PLATFORM $VERSION, game version $GAME_VERSION, from $COMMIT with $TOOLCHAIN"
STARTED=$(date +%s)
if [ "$PLATFORM" = Win64 ]; then
    # Git Bash would rewrite arguments that look like Unix paths.
    MSYS2_ARG_CONV_EXCL='*' "$ENGINE/Build/BatchFiles/$UAT" "${ARGS[@]}"
else
    "$ENGINE/Build/BatchFiles/$UAT" "${ARGS[@]}"
fi
BUILT=$(date +%s)

STAGED="$OUT/archive/$ARCHIVED"
[ -d "$STAGED" ] || die "the build finished without $STAGED"

# UAT can succeed without the game's data in the archive. Games set the floor for their own cooked content.
DATA_BYTES="$(find "$STAGED" -type f \( -name '*.pak' -o -name '*.ucas' \) -exec wc -c {} + | awk '$2 != "total" {sum += $1} END {printf "%d", sum}')"
[ "$DATA_BYTES" -ge "$MIN_COOKED_BYTES" ] || die "the archive holds only $DATA_BYTES bytes of cooked data; the package would not run"

[ -n "$(find "$STAGED" -type f \( -name CrashReportClient -o -name CrashReportClient.exe \))" ] ||
    die "the package holds no crash reporter"

# --- Package ----------------------------------------------------------------

# Players see the package name on what they download, unpack and start. Inside, the names are the project's:
# the launchers and the engine look for them.

# Symbols help nobody who downloads the game, and they can exceed GitHub's file limit.
find "$STAGED" \( -name '*.pdb' -o -name '*.debug' -o -name '*.sym' \) -type f -delete

SIGNED=false
COMMIT_TIME="$(git log -1 --format=%ct)"
case "$PLATFORM" in
    Mac)
        APP="$(find "$STAGED" -maxdepth 1 -name '*.app' -type d)"
        [ "$(printf '%s\n' "$APP" | grep -c .)" = 1 ] || die "expected one .app in $STAGED, found: ${APP:-none}"
        if [ "$APP" != "$STAGED/$PACKAGE_NAME.app" ]; then mv "$APP" "$STAGED/$PACKAGE_NAME.app"; fi
        APP="$STAGED/$PACKAGE_NAME.app"
        BINARY="$APP/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist")"
        plutil -replace CFBundleName -string "$GAME_TITLE" "$APP/Contents/Info.plist"
        plutil -replace CFBundleDisplayName -string "$GAME_TITLE" "$APP/Contents/Info.plist"
        # Unreal puts its own version here. macOS allows three numbers.
        plutil -replace CFBundleShortVersionString -string "$(project_version)" "$APP/Contents/Info.plist"
        [ "$(lipo -archs "$BINARY")" = arm64 ] || die "$BINARY is built for $(lipo -archs "$BINARY"), expected arm64"
        SYMBOLS="${UE_PROJECT}-Mac-Shipping.dSYM"
        rm -rf "Binaries/Mac/$SYMBOLS"
        xcrun dsymutil "$BINARY" -o "Binaries/Mac/$SYMBOLS"
        "$BUILD_DIR/mac/slim.sh" "$APP"
        if [ "$MAC_SIGN" = 1 ]; then
            "$BUILD_DIR/mac/sign.sh" "$APP"
            SIGNED=true
        else
            # The signature covers Info.plist, and macOS runs nothing on Apple silicon without one.
            codesign --force --sign - --preserve-metadata=identifier,entitlements,flags "$APP"
        fi
        codesign --verify --deep --strict "$APP"
        if [ -n "$CRASH_URL" ]; then
            codesign -d --entitlements - --xml "$APP" 2>/dev/null | grep com.apple.security.network.client >/dev/null ||
                die "the app may not open connections, so macOS would block its crash reports"
        fi
        "$BUILD_DIR/mac/dmg.sh" "$APP" "$OUT/$PACKAGE"
        if [ "$MAC_SIGN" = 1 ]; then "$BUILD_DIR/mac/sign.sh" "$OUT/$PACKAGE"; fi
        ;;
    Win64)
        # Windows' own tar writes zip files, and Git Bash has no zip command.
        if [ "$UE_PROJECT" != "$PACKAGE_NAME" ]; then mv "$STAGED/$UE_PROJECT.exe" "$STAGED/$PACKAGE_NAME.exe"; fi
        cp "$OUT/runtime"/*.dll "$STAGED/$UE_PROJECT/Binaries/Win64/"
        cp "$OUT/runtime"/*.dll "$STAGED/Engine/Binaries/Win64/"
        mv "$STAGED" "$OUT/archive/$PACKAGE_NAME"
        /c/Windows/System32/tar.exe -a -cf "$(native "$OUT/$PACKAGE")" -C "$(native "$OUT/archive")" "$PACKAGE_NAME"
        ;;
    Linux)
        if [ "$UE_PROJECT" != "$PACKAGE_NAME" ]; then mv "$STAGED/$UE_PROJECT.sh" "$STAGED/$PACKAGE_NAME.sh"; fi
        mv "$STAGED" "$OUT/archive/$PACKAGE_NAME"
        tar -C "$OUT/archive" --sort=name --owner=0 --group=0 --numeric-owner \
            "--mtime=@$COMMIT_TIME" -cf - "$PACKAGE_NAME" | xz -T0 >"$OUT/$PACKAGE"
        ;;
esac

# Crash reports hold only addresses. BugSplat reads these files to name the functions.
case "$PLATFORM" in
    Win64) SYMBOLS="${UE_PROJECT}-Win64-Shipping.pdb ${UE_PROJECT}-Win64-Shipping.exe" ;;
    Linux) SYMBOLS="${UE_PROJECT}-Linux-Shipping.psym" ;;
    Mac) ;; # Made above, before slim.sh removed what it is made from.
esac
# shellcheck disable=SC2086
tar -C "Binaries/$PLATFORM" -czf "$OUT/$PACKAGE.symbols.tar.gz" $SYMBOLS
[ "$(file_size "$OUT/$PACKAGE.symbols.tar.gz")" -le "$MAX_ASSET_BYTES" ] || die "the symbols are over GitHub's 2 GiB limit"
PACKED=$(date +%s)

SIZE="$(file_size "$OUT/$PACKAGE")"
[ "$SIZE" -le "$MAX_ASSET_BYTES" ] || die "$PACKAGE is $SIZE bytes, over GitHub's 2 GiB limit"
SUM="$(sha256 "$OUT/$PACKAGE")"
printf '%s  %s\n' "$SUM" "$PACKAGE" >"$OUT/$PACKAGE.sha256"
cat >"$OUT/$PACKAGE.json" <<JSON
{
  "package": "$PACKAGE",
  "sha256": "$SUM",
  "bytes": $SIZE,
  "commit": "$COMMIT",
  "game_version": "$GAME_VERSION",
  "crash_reporting": "$CRASH_MODE",
  "engine": "$UE_VERSION",
  "toolchain": "$TOOLCHAIN",
  "image": "$IMAGE",
  "signed": $SIGNED,
  "seconds": { "build_and_cook": $((BUILT - STARTED)), "sign_and_archive": $((PACKED - BUILT)) }
}
JSON
rm -rf "$OUT/archive" "$OUT/logs" "$OUT/runtime"
log "$PACKAGE: $((SIZE / 1048576)) MiB, built in $(((BUILT - STARTED) / 60)) min"
