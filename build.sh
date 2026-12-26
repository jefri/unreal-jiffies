#!/bin/sh
# Usage: ./build.sh OPTION
#   --release  Offer this Mac to GitHub for one release build, then stop.
#   --candidate [COMMIT]  Build the Mac package for a release of COMMIT (default: HEAD), to play first.
#   --accept [COMMIT]     Mark that package as good. The release then uploads it instead of building.
#   --check    Check that this Mac can make a release, and change nothing.
#   --verify   Check that a commit's code compiles for release and passes the lint (default: HEAD).
#              About a minute. Pushes to main and release tags do this first.
#   --lint     Find names that only the Windows compiler rejects. Takes half a minute, compiles nothing.
#   --local    Build a package into Saved/Releases/VERSION (default: local).
#   --install-hook  Make pushes from this clone run --verify.
# The first build clones the installed engine to ~/.unreal-jiffies/OWNER/REPO (see Tools/Build/mac/engine.sh).

cd -- "$(dirname -- "$0")" || exit
[ "$(uname -s)" = Darwin ] || { echo "build.sh runs on macOS. See the Unreal Jiffies README." >&2; exit 1; }

case "${1:-}" in
    --release) exec Tools/Build/mac/runner.sh ;;
    --candidate) exec Tools/Build/mac/candidate.sh build "${2:-HEAD}" ;;
    --accept) exec Tools/Build/mac/candidate.sh accept "${2:-HEAD}" ;;
    --check) exec Tools/Build/mac/preflight.sh ;;
    --verify) exec Tools/Build/mac/verify.sh "${2:-HEAD}" ;;
    --install-hook) exec Tools/Build/hooks/install.sh ;;
    --lint) exec uv run --script Tools/Build/check_shadowing.py ;;
    --local) exec Tools/Build/mac/local.sh "${2:-local}" ;;
    -h|--help) sed -n '2,12s/^# \{0,1\}//p' "$0" ;;
    *) sed -n '2,12s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
