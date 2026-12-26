#!/bin/bash
# Startup script that turns a stock Ubuntu 22.04 VM into the Linux build image.
# bake.sh runs it, waits for the result, and saves the boot disk. Its only input is versions.env,
# which bake.sh passes in the VM's metadata. After a failure, "bake.sh --resume" restarts the VM with
# the current script, which skips the stages that finished. So each stage must survive a second run.
set -euo pipefail
META=http://metadata.google.internal/computeMetadata/v1/instance
meta() { curl -fsS -H 'Metadata-Flavor: Google' "$META/$1"; }
ATTEMPT="$(meta attributes/attempt)"
report() { curl -fsS -X PUT --data "$ATTEMPT $1" -H 'Metadata-Flavor: Google' "$META/guest-attributes/bake/status"; }
STEP=start
finish() { # runs however the script ends, so a failure always reaches bake.sh
    local rc=$?
    if [ "$rc" = 0 ]; then report ok; else report "failed in $STEP (exit $rc)"; fi
    sleep 2 # lets the console catch up
}
trap finish EXIT
# Google's logger closes the pipe when a line passes 64 KB, which kills the script, and Epic's
# downloader draws its progress as one endless line. So log to a file and copy that to the console.
LOG=/var/log/bake.log
[ ! -e "$LOG" ] || mv "$LOG" "$LOG.$(date +%s)"
exec >"$LOG" 2>&1
tail -n +1 -F "$LOG" 2>/dev/null | stdbuf -oL tr '\r' '\n' >/dev/ttyS0 &
# runuser keeps root's environment, and .NET needs a home directory it can write to.
as_runner() { runuser -u runner -- env HOME=/home/runner "$@"; }
DONE=/var/lib/bake
mkdir -p "$DONE"
stage() { # stage <function>
    STEP="${1//_/ }"
    [ ! -e "$DONE/$1" ] || { echo "=== bake: $STEP is already done"; return 0; }
    echo "=== bake: $STEP"
    report "running: $STEP"
    "$1"
    sync # a resume restarts the VM without a clean shutdown
    touch "$DONE/$1"
    sync
}

meta attributes/versions >/root/versions.env
# shellcheck source=../versions.env
. /root/versions.env
fetch() { # fetch <url> <sha256> <file>
    curl -fsSL --retry 5 -o "$3" "$1"
    echo "$2  $3" | sha256sum -c -
}
cd /root
SCRATCH=/dev/disk/by-id/google-scratch
TOOLCHAIN_DIR=Engine/Extras/ThirdPartyNotUE/SDKs/HostLinux/Linux_x64

system_packages() {
    export DEBIAN_FRONTEND=noninteractive
    systemctl disable --now unattended-upgrades apt-daily.timer apt-daily-upgrade.timer || true
    apt-get update
    # What the UE editor loads when it cooks without a display, plus what Setup.sh and the runner need.
    apt-get install -y --no-install-recommends build-essential git ca-certificates curl jq python3 rsync \
        libasound2 libatk-bridge2.0-0 libatk1.0-0 libcairo2 libdrm2 libfontconfig1 libfreetype6 libgbm1 \
        libglu1-mesa libgtk-3-0 libicu70 libnss3 libpango-1.0-0 libsm6 libvulkan1 libx11-6 libxcomposite1 \
        libxcursor1 libxdamage1 libxi6 libxkbcommon0 libxrandr2 libxss1 mesa-vulkan-drivers xdg-user-dirs
}

github_tools() {
    fetch "https://github.com/cli/cli/releases/download/v$GH_VERSION/gh_${GH_VERSION}_linux_amd64.tar.gz" "$GH_SHA256_LINUX" gh.tgz
    tar xzf gh.tgz && install "gh_${GH_VERSION}_linux_amd64/bin/gh" /usr/local/bin/
    fetch "https://github.com/git-lfs/git-lfs/releases/download/v$GIT_LFS_VERSION/git-lfs-linux-amd64-v$GIT_LFS_VERSION.tar.gz" "$GIT_LFS_SHA256_LINUX" lfs.tgz
    tar xzf lfs.tgz && install "git-lfs-$GIT_LFS_VERSION/git-lfs" /usr/local/bin/
    id runner >/dev/null 2>&1 || useradd --create-home --shell /bin/bash runner
    fetch "https://github.com/actions/runner/releases/download/v$RUNNER_VERSION/actions-runner-linux-x64-$RUNNER_VERSION.tar.gz" "$RUNNER_SHA256_LINUX" runner.tgz
    mkdir -p /opt/actions-runner
    tar xzf runner.tgz -C /opt/actions-runner
    chown -R runner: /opt/actions-runner
}

engine_source() {
    mkfs.ext4 -q -F "$SCRATCH"
    mount "$SCRATCH" /scratch
    mkdir /scratch/ue
    curl -fsSL "https://github.com/UnrealEngine/UnrealEngine/archive/$UE_COMMIT.tar.gz" |
        tar xz --strip-components=1 -C /scratch/ue
    chown -R runner: /scratch/ue
}

engine_setup() {
    as_runner bash -c 'cd /scratch/ue && ./Setup.sh --force'
    [ -d "/scratch/ue/$TOOLCHAIN_DIR/$LINUX_TOOLCHAIN" ] || { echo "Setup.sh did not install $LINUX_TOOLCHAIN"; false; }
}

engine_build() {
    # -resume keeps the steps that an earlier attempt finished.
    # WithDDC=false: release cooks use an empty cache on purpose, so a prebuilt one would only take space.
    as_runner /scratch/ue/Engine/Build/BatchFiles/RunUAT.sh BuildGraph \
        -target="Make Installed Build Linux" -script=Engine/Build/InstalledEngineBuild.xml \
        -set:HostPlatformOnly=true -set:WithLinuxArm64=false -set:WithDDC=false -set:WithClient=false -set:WithServer=false \
        "-set:GameConfigurations=Development;Shipping" -set:WithFullDebugInfo=false -resume -unattended
}

engine_install() {
    # Unreal's C# tools leave compiler servers running from the scratch disk.
    pkill -u runner || true
    mkdir -p /opt/UE
    # Building the game needs none of the engine's debug symbols, which would overflow the disk.
    rsync -a --exclude='*.debug' --exclude='*.sym' --exclude='*.psym' /scratch/ue/LocalBuilds/Engine/Linux/ /opt/UE/
    if [ ! -d "/opt/UE/$TOOLCHAIN_DIR/$LINUX_TOOLCHAIN" ]; then
        mkdir -p "/opt/UE/$TOOLCHAIN_DIR"
        cp -a "/scratch/ue/$TOOLCHAIN_DIR/$LINUX_TOOLCHAIN" "/opt/UE/$TOOLCHAIN_DIR/"
    fi
    chown -R runner: /opt/UE
    [ -x /opt/UE/Engine/Binaries/Linux/UnrealEditor-Cmd ]
    du -sh /opt/UE
    df -h /
}

clean_up() {
    apt-get clean
    rm -rf /root/*.tgz "/root/gh_${GH_VERSION}_linux_amd64" "/root/git-lfs-$GIT_LFS_VERSION" /root/versions.env
    truncate -s 0 /etc/machine-id
    fstrim -av || true
    sync
}

mkdir -p /scratch
stage system_packages
stage github_tools
# After a restart, the finished stages' work is still on this disk.
if [ -e "$DONE/engine_source" ]; then mountpoint -q /scratch || mount "$SCRATCH" /scratch; fi
stage engine_source
stage engine_setup
stage engine_build
stage engine_install
stage clean_up
