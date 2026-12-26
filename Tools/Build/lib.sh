# shellcheck shell=bash disable=SC2034
# Shared by the release scripts. Source it; do not run it.
# Works in macOS's bash 3.2, Ubuntu's bash and Git Bash on Windows.

BUILD_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd -- "$BUILD_DIR/../.." && pwd)"
REPO_ROOT="$(cd -- "$PLUGIN_ROOT/../.." && pwd)"
# shellcheck source=versions.env
. "$BUILD_DIR/versions.env"

log() { printf '[release] %s\n' "$*"; }
die() { printf '[release] ERROR: %s\n' "$*" >&2; exit 1; }

# The game owns its identity and service configuration. No credentials belong in this file.
SETTINGS="$REPO_ROOT/Build/UnrealJiffies.env"
[ -f "$SETTINGS" ] || die "missing $SETTINGS (install the plugin in Plugins/UnrealJiffies)"
# shellcheck source=/dev/null
. "$SETTINGS"
[[ "${UE_PROJECT:-}" =~ ^[A-Za-z][A-Za-z0-9_]*$ ]] || die "invalid UE_PROJECT"
[ -f "$REPO_ROOT/$UE_PROJECT.uproject" ] || die "missing $UE_PROJECT.uproject at $REPO_ROOT"
[[ "${GITHUB_REPO:-}" =~ ^[a-zA-Z0-9_-]+/[a-zA-Z0-9_.-]+$ && "${GITHUB_REPO##*/}" != .* ]] || die "invalid GITHUB_REPO"
[ -z "${GITHUB_ACTIONS:-}" ] || [ "${GITHUB_REPOSITORY:-}" = "$GITHUB_REPO" ] || die "wrong GitHub repository for this game"
PACKAGE_NAME="${PACKAGE_NAME:-$UE_PROJECT}"
[[ "$PACKAGE_NAME" =~ ^[A-Za-z0-9_-]+$ ]] || die "invalid PACKAGE_NAME"
GAME_TITLE="${GAME_TITLE:-$PACKAGE_NAME}"
MIN_COOKED_BYTES="${MIN_COOKED_BYTES:-1000000}"
[[ "$MIN_COOKED_BYTES" =~ ^[1-9][0-9]*$ ]] || die "invalid MIN_COOKED_BYTES"
MAC_SIGN="${MAC_SIGN:-0}"
NOTARY_PROFILE="${NOTARY_PROFILE:-$UE_PROJECT-notary}"
RELEASE_HOME="${HOME:?}/.unreal-jiffies/$GITHUB_REPO"
CRASH_REPORTS="${CRASH_REPORTS:-0}"
BUGSPLAT_DATABASE="${BUGSPLAT_DATABASE:-}"
BUGSPLAT_APP="${BUGSPLAT_APP:-$PACKAGE_NAME}"
[[ "$CRASH_REPORTS" =~ ^[01]$ && "$MAC_SIGN" =~ ^[01]$ ]] || die "CRASH_REPORTS and MAC_SIGN must be 0 or 1"

require_cloud() {
    [[ "${GCP_PROJECT:-}" =~ ^[a-z][a-z0-9-]+$ && "${GCP_PROJECT_NUMBER:-}" =~ ^[0-9]+$ ]] ||
        die "configure GCP_PROJECT and GCP_PROJECT_NUMBER for $GITHUB_REPO before releasing"
    GCP_IMAGE_WINDOWS="${GCP_IMAGE_WINDOWS:-$GCP_PROJECT-ue${UE_VERSION//./}-windows-v1}"
    GCP_IMAGE_LINUX="${GCP_IMAGE_LINUX:-$GCP_PROJECT-ue${UE_VERSION//./}-linux-v1}"
}

need() {
    local tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed"
    done
}

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

file_size() { wc -c <"$1" | tr -d '[:space:]'; }

# "release/1.4" -> "1.4". The name reaches file names and shell commands, so its characters are limited.
version_from_tag() {
    local version="${1#release/}"
    [ "$version" != "$1" ] || die "tag '$1' does not start with release/"
    case "$version" in
        ''|.*|*..*|*[!A-Za-z0-9._-]*) die "tag '$1' may only use letters, digits, '.', '_' and '-' after release/" ;;
    esac
    printf '%s\n' "$version"
}

# The version in DefaultGame.ini, such as 1.4.0
project_version() {
    local version
    version="$(tr -d '\r' < "$REPO_ROOT/Config/DefaultGame.ini" | sed -n 's/^ProjectVersion=//p')"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "ProjectVersion in Config/DefaultGame.ini is '$version', expected a version such as 1.4.0"
    printf '%s\n' "$version"
}

# The checked out commit's full version: 1.4.0.61 on main, 1.4.0.61-hazards on a branch. DEVELOPMENT.md
# explains it. Needs the whole history, with its tags.
game_version() {
    local version last bump ref branch
    version="$(project_version)" || exit
    [ "$(git -C "$REPO_ROOT" rev-parse --is-shallow-repository)" = false ] || die "the checkout lacks the history that the revision counts"
    last="$(git -C "$REPO_ROOT" describe --tags --abbrev=0 --match 'release/[0-9]*' --match 'demo-*' HEAD 2>/dev/null)" || true
    # A Mac candidate built on the version bump must already be revision zero before it gets its tag.
    # Adding ProjectVersion for the first time preserves the existing revision count.
    bump="$(git -C "$REPO_ROOT" log -1 --first-parent --format=%H -G '^ProjectVersion=' "${last:+$last..}HEAD" -- Config/DefaultGame.ini)"
    if [ -n "$bump" ] && git -C "$REPO_ROOT" grep -q '^ProjectVersion=' "$bump^" -- Config/DefaultGame.ini 2>/dev/null; then
        last="$bump"
    fi
    version="$version.$(git -C "$REPO_ROOT" rev-list --count "${last:+$last..}HEAD")"
    branch="$(git -C "$REPO_ROOT" branch --show-current)"
    if [ -z "$branch" ]; then
        # Release builds check out a commit and no branch.
        for ref in refs/heads/main refs/remotes/origin/main; do
            if git -C "$REPO_ROOT" merge-base --is-ancestor HEAD "$ref" 2>/dev/null; then branch=main; fi
        done
        [ -n "$branch" ] || branch="$(git -C "$REPO_ROOT" for-each-ref --count=1 --contains HEAD --format='%(refname)' refs/heads refs/remotes/origin)"
    fi
    if [ "$branch" = main ]; then printf '%s\n' "$version"; return; fi
    branch="${branch##*/}"
    printf '%s-%s\n' "$version" "$(printf '%s' "${branch:-detached}" | tr -c 'A-Za-z0-9._-' -)"
}

# asset_name <version> <Win64|Linux|Mac>
asset_name() {
    case "$2" in
        Win64) printf '%s-%s-windows-x64.zip\n' "$PACKAGE_NAME" "$1" ;;
        Linux) printf '%s-%s-linux-x64.tar.gz\n' "$PACKAGE_NAME" "$1" ;;
        Mac) printf '%s-%s-mac-arm64.dmg\n' "$PACKAGE_NAME" "$1" ;;
        *) die "unknown platform '$2'" ;;
    esac
}

# What a crash report calls its build. It is the commit and not the release's version, because an
# accepted Mac package is built before its version is known.
crash_version() { printf '%s\n' "${1:0:10}"; }

# json_number <file> <key>: reads one integer from Epic's flat Build.version.
json_number() {
    sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" "$1" | head -1
}

# 5.9 puts Python in a versioned directory. Older installations omit that level.
windows_python() {
    local root="$1/Binaries/ThirdParty/Python3" executable
    for executable in "$root"/*/Win64/python.exe "$root/Win64/python.exe"; do
        if [ -f "$executable" ]; then printf '%s\n' "$executable"; return; fi
    done
    die "the engine has no Python for Windows under $root"
}

engine_version() {
    local file="$1/Build/Build.version"
    [ -f "$file" ] || die "no engine at $1"
    printf '%s.%s.%s\n' "$(json_number "$file" MajorVersion)" \
        "$(json_number "$file" MinorVersion)" "$(json_number "$file" PatchVersion)"
}
