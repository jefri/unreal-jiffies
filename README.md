# Unreal Jiffies

A runtime plugin for local gameplay analytics and a build pipeline for Unreal Engine 5.9 games. The plugin, build scripts and release workflow can all be pinned to one commit. Games supply their own event names, product identity and service configuration.

## Install in a game

From the directory containing the game's `.uproject` file, run

```sh
git submodule add https://github.com/jefri/unreal-jiffies.git Plugins/UnrealJiffies
git -C Plugins/UnrealJiffies checkout v1.0.0
git -C Plugins/UnrealJiffies rev-parse HEAD
```

Enable `UnrealJiffies` in the project's `Plugins` list and add `"UnrealJiffies"` to your module dependencies in `.Build.cs`. Include `JiffiesAnalytics.h` where you use it. Clone the game with `--recurse-submodules`, or run `git submodule update --init` after checkout. Pull Git LFS content before packaging.

## Gameplay analytics

Start and end a run from the game's lifecycle. A new run gets a random ID, a zero-based sequence and a fresh event list. Calls to `Record` outside a run do nothing.

```cpp
if (auto* Events = UJiffiesAnalyticsSubsystem::Get(this))
{
    Events->BeginRun(TEXT("run_started"), {{TEXT("difficulty"), TEXT("normal")}});
    Events->Record(TEXT("checkpoint"), {{TEXT("index"), 3}});
    Events->Record(TEXT("run_ended"), {{TEXT("completed"), true}});
    Events->EndRun();
}
```

`BeginRun` records the opening event, an optional `first_run_started` event if its third argument is true, and a hardware event with GPU brand, RAM bucket and scalability preset. The game owns first-run detection and any events deferred between runs. Keep account, save and device identifiers out of fields.

Development builds write UTF-8 JSON lines to `Saved/Analytics/events-YYYY-MM-DD.jsonl` using the UTC date. Each event has `event_id`, `schema_version`, `name`, `run_id`, `seq`, `build` and `fields`. The build comes from Unreal's `ProjectVersion`. Schema 1 supports integers, floats rounded to tenths, booleans, strings and integer arrays. Extend it by adding fields. Keep existing names and meanings stable.

The logger has no network transport. Shipping builds disable it unless compiled with `-ProjectDefine:JIFFIES_PLAYTEST=1`. Guard expensive sampling with `#if JIFFIES_DEV_LOG`. `GetRunEvents()` retains lines until the next run. `JiffiesAnalytics::ToJson` and `WriteLine` support additional local logs.

Use `FJiffiesFrameStats::Add` with frame durations in seconds. `GetRate(0.5f)` and `GetRate(0.01f)` estimate median and 1% low FPS. `GetHitches()` counts frames of at least 100 ms. The library also exposes `TimeBucket`, `RunCountBucket` and `MemoryBucket`.

## Build a package

Add `LinuxPlatform.bPreservePSYM = true;` to the game target for Linux symbols. Set a three-part `ProjectVersion` in `Config/DefaultGame.ini`. Create `Build/UnrealJiffies.env` with LF endings. The scripts source it as Bash. Keep all credentials outside the file.

```sh
UE_PROJECT=Airship
GITHUB_REPO=Example/airship
PACKAGE_NAME=SkyTrip
GAME_TITLE="Sky Trip"
MAC_SIGN=0
CRASH_REPORTS=0
```

`UE_PROJECT` is the base name of the project and its game target. `PACKAGE_NAME` defaults to it and controls filenames and launchers. `GAME_TITLE` defaults to the package name. Set `MIN_COOKED_BYTES` to a lower bound appropriate to the game, default 1000000. Optional disk image art goes in `Build/Mac/DMG/background.png`. A transparent `badge.png` alongside it adds the game badge to the mounted drive icon.

Use `Plugins/UnrealJiffies/build.sh` directly or add a small executable `build.sh` in the game root.

```sh
#!/bin/sh
cd -- "$(dirname -- "$0")" || exit
exec ./Plugins/UnrealJiffies/build.sh "$@"
```

| Mac command | Result |
| --- | --- |
| `./build.sh --check` | Report the local prerequisites and check the workflow pin |
| `./build.sh --lint` | Check game and plugin code for names the Windows compiler rejects |
| `./build.sh --verify [commit]` | Compile Shipping and lint a clean checkout of the commit |
| `./build.sh --local [label]` | Build the working tree in an isolated folder, including uncommitted, non-ignored files. Output goes to `Saved/Releases/<label>` |
| `./build.sh --candidate [commit]` | Build and unpack a clean Mac package to play before release |
| `./build.sh --accept [commit]` | Mark that exact package as tested |
| `./build.sh --release` | Register a single-use Mac runner for a release tag |
| `./build.sh --install-hook` | Verify pushes to main and release tags, then run the Git LFS hook |

Use a fresh label for each local build. The scripts keep the release engine, runners, verification checkouts and candidates in `~/.unreal-jiffies/OWNER/REPO`. The first Mac build makes an APFS clone of the installed engine. Set `JIFFIES_ENGINE_SOURCE` to the folder containing `Engine` for a nonstandard location. Toolchain pins are in [versions.env](Tools/Build/versions.env). Set `JIFFIES_SKIP_VERIFY=1` for a push that should run only the LFS hook.

## Release workflow

Create `.github/workflows/release.yml` in the **game** repository. Replace `PLUGIN_COMMIT` with the full SHA printed at installation. Update the submodule and the workflow pin together.

```yaml
name: Release
on:
  push:
    tags: ['release/*']
permissions: {}
jobs:
  release:
    permissions:
      actions: write
      contents: write
      id-token: write
    uses: jefri/unreal-jiffies/.github/workflows/release.yml@PLUGIN_COMMIT
    secrets:
      BUGSPLAT_CLIENT_SECRET: ${{ secrets.BUGSPLAT_CLIENT_SECRET }}
```

1. Use a dedicated Google Cloud project with billing. Set `GCP_PROJECT` and `GCP_PROJECT_NUMBER` in the game settings. To keep them outside the repository, export them locally and set the two GitHub Actions variables instead. The fleet uses a project-specific Terraform state bucket, workload identity provider, runner app, network and pinned VM images. The build VMs have no Google service account.
2. With `gh`, `gcloud`, Terraform, Python 3, jq, uv, Git LFS and the pinned Xcode installed, run `Plugins/UnrealJiffies/Tools/Build/bootstrap.sh`. Review the Terraform plan and prompts for paid resources, credentials and software licenses. Install the private GitHub App on the game repository only. The workflow uses [GitHub OIDC for reusable workflows](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-with-reusable-workflows) to restrict Google access to that game's release tags.
3. Run `./build.sh --release` on the Mac. Push `release/test-1` for a dry run. It performs the builds and verification and leaves the release as a draft. Real tags must match the three numbers in `ProjectVersion`, for example `release/1.2.0`.
4. The workflow checks the remote tag, prepares a draft, starts temporary Windows and Linux runners, and builds all three packages with a cold cache. An accepted Mac candidate must match the commit, game version, engine, toolchain, signing mode, crash reporting mode and checksum. Retry with **Re-run failed jobs** so the VM supervisor also restarts.
5. The publish job checks stored digests against checksums and build records for all three platforms, enforces configured signing, and adds `SHA256SUMS`. A failed check leaves the draft unpublished.

The packaged version counts commits since the most recent version bump, numeric `release/` tag or `demo-` tag. Each starts at revision zero. The first declaration of `ProjectVersion` preserves the existing count. A branch other than main adds the final component of its name. Use a full history with tags.

For new images, run `Tools/Build/images/bake.sh linux 2` or `windows 2` from the plugin and set `GCP_IMAGE_LINUX` or `GCP_IMAGE_WINDOWS` in the game settings to the printed image name. The default is `<project>-ue590-<platform>-v1`. A failed bake with `--keep` can be resumed with `--resume` and incurs costs while the VM remains.

### Package size

Linux packages are `.tar.xz` files, and the Mac disk image uses LZMA. `Tools/Build/mac/slim.sh` removes Intel code and symbol tables from the Mac app after its symbols are saved, and before it is signed. Windows packages hold the Visual C++ files that the game needs, but not Microsoft's installers. To cut more, disable the engine plugins and shader features that the game does not use.

### Signing and crash reports

Mac apps are signed ad hoc by default. Set `MAC_SIGN=1` to require Developer ID signing and notarization of both app and disk image. Store credentials with `xcrun notarytool store-credentials <profile>`. Set `NOTARY_PROFILE` in game settings or use the default `<UE_PROJECT>-notary`.

Crash uploads are off by default. To use BugSplat, configure the game's Unreal Crash Report Client and privacy notice, give sandboxed Mac builds the network client entitlement, and set `CRASH_REPORTS=1`, `BUGSPLAT_DATABASE` and optionally `BUGSPLAT_APP` in the game settings. Store `BUGSPLAT_CLIENT_ID` as a repository variable and `BUGSPLAT_CLIENT_SECRET` as a secret. Use a client limited to symbols. Only pass this secret to games that use BugSplat.

Packaging sets the report address for the duration of the build. Reports and symbols use the first ten characters of the commit. A local `JIFFIES_CRASH_URL` override is refused in Actions. The pipeline produces a separate symbols archive. With reporting enabled it attaches the archive to the GitHub release and uploads symbols to BugSplat. Use a private game repository for private symbols. The game's consent settings control crash submissions independently of gameplay analytics.

## Optional web analytics

For a downloads page, import `countVisits` from `Site/visits.mjs` and call it once after the DOM loads. Use `data-version` on the body and `data-scroll` and `data-download` for sections and links. The client observes privacy controls and counts a section after one second in view.

In a Cloudflare Worker, export `visitsWorker(["features", "downloads"])` from `Site/worker.mjs` as the default handler. Pass the allowed section names and optionally the download labels. Bind Analytics Engine as `EVENTS`. The same-origin `/event` endpoint stores only event, allowlisted detail and version. No website code runs in Unreal.

## Tests

Run `uv run Tools/Build/tests/test_build.py` and `node --test Site/visits.test.mjs` from this repository. The build tests simulate GitHub, Google Cloud and package tools. Run the `UnrealJiffies.Analytics` automation group from a host game's Unreal Editor with a separate test user directory. Automation keeps events in memory and skips all writes to the local analytics directory.
