# Startup script that turns a stock Windows Server 2022 VM into the Windows build image.
# bake.sh runs it, waits for the result, and saves the boot disk. Its only input is versions.env,
# which bake.sh passes in the VM's metadata. After a failure, "bake.sh --resume" restarts the VM with
# the current script, which skips the stages that finished. So each stage must survive a second run.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version Latest
[Net.ServicePointManager]::SecurityProtocol = 'Tls12'

$meta = 'http://metadata.google.internal/computeMetadata/v1/instance'
$flavor = @{ 'Metadata-Flavor' = 'Google' }
function Get-Meta($path) { Invoke-RestMethod -Headers $flavor -Uri "$meta/$path" }
function Report($text) { Invoke-RestMethod -Method Put -Headers $flavor -Uri "$meta/guest-attributes/bake/status" -Body "$attempt $text" | Out-Null }
function Stage($name, [scriptblock]$work) {
    $done = "C:\bake\$name.done"
    if (Test-Path $done) { Write-Output "=== bake: $name is already done"; return }
    $script:stage = $name
    Write-Output "=== bake: $name"
    Report "running: $name"
    & $work
    # A resume restarts the VM without a clean shutdown.
    Get-Volume | Where-Object DriveLetter -in 'C', 'S' | Write-VolumeCache
    New-Item -Force $done | Out-Null
}
# Google's logger stops reading when a line passes 64 KB, and Epic's downloader draws its progress as
# one endless line. So programs write to a file, which is copied to the console in short lines.
function Run($file, [string[]]$arguments, [int[]]$ok = @(0), [int]$minutes = 600) {
    $log = [IO.Path]::GetTempFileName()
    $process = Start-Process -FilePath $file -ArgumentList $arguments -PassThru -NoNewWindow `
        -RedirectStandardOutput $log -RedirectStandardError "$log.err"
    $null = $process.Handle # without this, ExitCode stays empty
    $reader = New-Object IO.StreamReader ([IO.File]::Open($log, 'Open', 'Read', 'ReadWrite'))
    $deadline = (Get-Date).AddMinutes($minutes)
    do {
        $ended = $process.WaitForExit(5000)
        $reader.ReadToEnd() -split '[\r\n]+' | Where-Object { $_ } | Write-Output
        if (-not $ended -and (Get-Date) -gt $deadline) {
            Get-CimInstance Win32_Process | ForEach-Object { "$($_.ProcessId) parent $($_.ParentProcessId): $($_.Name) $($_.CommandLine)" }
            throw "$file did not end within $minutes minutes"
        }
    } until ($ended)
    $reader.Close()
    Get-Content "$log.err" -Tail 50 | Write-Output
    if ($process.ExitCode -notin $ok) { throw "$file exited with $($process.ExitCode)" }
}

# A startup script runs at every boot, and the finished image must not bake itself again.
if (Test-Path C:\bake-done) { exit 0 }
$attempt = Get-Meta 'attributes/attempt'
$stage = 'start'

try {
    $v = @{}
    (Get-Meta 'attributes/versions') -split "`n" | Where-Object { $_ -match '^([A-Z0-9_]+)=(.*)$' } |
        ForEach-Object { [void]($_ -match '^([A-Z0-9_]+)=(.*)$'); $v[$Matches[1]] = $Matches[2].Trim().Trim('"') }
    New-Item -ItemType Directory -Force C:\bake | Out-Null
    Set-Location C:\bake
    function Fetch($url, $sha256, $file) {
        & curl.exe -fsSL --retry 5 -o $file $url
        if ($LASTEXITCODE -ne 0) { throw "download failed: $url" }
        if ((Get-FileHash $file -Algorithm SHA256).Hash -ne $sha256) { throw "wrong checksum: $url" }
    }

    # The VM runs only this project's code and accepts no connections. Scanning every file it compiles
    # costs a lot of time.
    # The scanner starts some time after this script does.
    foreach ($try in 1..12) {
        try { Add-MpPreference -ExclusionPath C:\, S:\; Write-Output 'virus scanning is off for C: and S:'; break }
        catch { if ($try -eq 12) { Write-Output "virus scanning stays on: $_" } else { Start-Sleep 10 } }
    }

    Stage 'system settings' {
        Set-ItemProperty HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem LongPathsEnabled 1
        # The editor loads Media Foundation, which Windows Server leaves out.
        Install-WindowsFeature Server-Media-Foundation, NET-Framework-45-Core | Out-Null
        Stop-Service wuauserv; Set-Service wuauserv -StartupType Disabled
    }

    Stage 'Git and GitHub tools' {
        Fetch "https://github.com/git-for-windows/git/releases/download/$($v.GIT_WINDOWS_TAG)/$($v.GIT_WINDOWS_FILE)" $v.GIT_WINDOWS_SHA256 git.exe
        # Includes Git LFS and Git Bash, which runs the build script.
        Run .\git.exe @('/VERYSILENT', '/NORESTART', '/SUPPRESSMSGBOXES', '/COMPONENTS=gitlfs')
        Fetch "https://github.com/cli/cli/releases/download/v$($v.GH_VERSION)/gh_$($v.GH_VERSION)_windows_amd64.zip" $v.GH_SHA256_WINDOWS gh.zip
        Expand-Archive -Force gh.zip C:\gh
        # Git\bin comes first so that "bash" is Git Bash and never the WSL launcher in System32.
        $path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
        [Environment]::SetEnvironmentVariable('Path', "C:\Program Files\Git\bin;$path;C:\Program Files\Git\cmd;C:\gh\bin", 'Machine')
        & 'C:\Program Files\Git\cmd\git.exe' config --system core.longpaths true
    }

    Stage 'GitHub runner' {
        Fetch "https://github.com/actions/runner/releases/download/v$($v.RUNNER_VERSION)/actions-runner-win-x64-$($v.RUNNER_VERSION).zip" $v.RUNNER_SHA256_WINDOWS runner.zip
        Expand-Archive -Force runner.zip C:\r
        # start_windows.ps1 replaces this password at every boot.
        $password = ConvertTo-SecureString ('Aa1!' + [guid]::NewGuid()) -AsPlainText -Force
        if (-not (Get-LocalUser runner -ErrorAction SilentlyContinue)) {
            New-LocalUser -Name runner -Password $password -PasswordNeverExpires | Out-Null
            Add-LocalGroupMember -Group Administrators -Member runner
        }
    }

    Stage 'Visual Studio build tools' {
        & curl.exe -fsSL --retry 5 -o vs.exe https://aka.ms/vs/17/release/vs_buildtools.exe
        if ($LASTEXITCODE -ne 0) { throw 'download failed: Visual Studio' }
        # Microsoft publishes no checksum for this file, so check who signed it.
        $signature = Get-AuthenticodeSignature vs.exe
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') { throw 'vs_buildtools.exe is not signed by Microsoft' }
        Run .\vs.exe @('--quiet', '--wait', '--norestart', '--nocache',
            '--add', $v.MSVC_COMPONENT, '--add', $v.WINDOWS_SDK_COMPONENT,
            '--add', 'Microsoft.VisualStudio.Workload.MSBuildTools',
            '--add', 'Microsoft.Net.Component.4.8.SDK', '--add', 'Microsoft.Net.Component.4.6.2.TargetingPack') @(0, 3010)
        $msvc = Get-ChildItem "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Tools\MSVC" -Directory
        if (@($msvc).Count -ne 1 -or -not $msvc.Name.StartsWith("$($v.MSVC_VERSION).")) { throw "expected only MSVC $($v.MSVC_VERSION); found $($msvc.Name)" }
        # The folder name does not change with updates, so read the compiler's own version as Unreal does.
        $cl = (Get-Item "$($msvc.FullName)\bin\Hostx64\x64\cl.exe").VersionInfo
        $build = [version]"$($cl.ProductMajorPart).$($cl.ProductMinorPart).$($cl.ProductBuildPart)"
        if ($build -lt [version]$v.MSVC_MIN_BUILD) { throw "MSVC $build is older than $($v.MSVC_MIN_BUILD), which Unreal bans" }
        if (-not (Test-Path "C:\Program Files (x86)\Windows Kits\10\Include\$($v.WINDOWS_SDK_VERSION)")) { throw 'the pinned Windows SDK is missing' }
    }

    Stage 'debugging tools' {
        # Unreal strips its symbol files with pdbcopy.exe, which Visual Studio's SDK leaves out.
        & curl.exe -fsSL --retry 5 -o sdk.exe 'https://go.microsoft.com/fwlink/?linkid=2196241'
        if ($LASTEXITCODE -ne 0) { throw 'download failed: Windows SDK' }
        $signature = Get-AuthenticodeSignature sdk.exe
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') { throw 'sdk.exe is not signed by Microsoft' }
        Run .\sdk.exe @('/features', 'OptionId.WindowsDesktopDebuggers', '/quiet', '/norestart') @(0, 3010) 20
        if (-not (Test-Path 'C:\Program Files (x86)\Windows Kits\10\Debuggers\x64\pdbcopy.exe')) { throw 'pdbcopy.exe is missing' }
    }

    Stage 'engine source' {
        if (-not (Test-Path S:\)) {
            $disk = Get-Disk | Where-Object PartitionStyle -eq 'RAW' | Select-Object -First 1
            $disk | Initialize-Disk -PartitionStyle GPT -PassThru |
                New-Partition -DriveLetter S -UseMaximumSize | Format-Volume -FileSystem NTFS -Confirm:$false | Out-Null
        }
        New-Item -ItemType Directory -Force S:\ue | Out-Null
        & curl.exe -fsSL --retry 5 -o S:\ue.tar.gz "https://github.com/UnrealEngine/UnrealEngine/archive/$($v.UE_COMMIT).tar.gz"
        if ($LASTEXITCODE -ne 0) { throw 'download failed: engine source' }
        Run tar.exe @('-xzf', 'S:\ue.tar.gz', '--strip-components=1', '-C', 'S:\ue')
        Remove-Item S:\ue.tar.gz
    }

    Stage 'engine setup' {
        # Setup.bat does the same, but it hangs without a desktop. The editor needs both runtimes.
        Run S:\ue\Engine\Binaries\DotNET\GitDependencies\win-x64\GitDependencies.exe @('--force', '--root=S:\ue')
        $redist = 'S:\ue\Engine\Extras\Redist\en-us'
        Run "$redist\vc_redist.x64.exe" @('/quiet', '/norestart') @(0, 1638, 3010) 10
        Run msiexec.exe @('/i', "$redist\GameInputRedist.msi", '/qn', '/norestart', '/l*v', 'C:\bake\gameinput.log') @(0, 1638, 3010) 10
    }

    Stage 'engine build' {
        # -resume keeps the steps that an earlier attempt finished.
        # WithDDC=false: release cooks use an empty cache on purpose, so a prebuilt one would only take space.
        Run cmd.exe @('/c', 'S:\ue\Engine\Build\BatchFiles\RunUAT.bat', 'BuildGraph',
            '-target="Make Installed Build Win64"', '-script=Engine/Build/InstalledEngineBuild.xml',
            '-set:HostPlatformOnly=true', '-set:Use2022Toolchain=true', '-set:WithDDC=false', '-set:WithClient=false', '-set:WithServer=false',
            '"-set:GameConfigurations=Development;Shipping"', '-set:WithFullDebugInfo=false', '-resume', '-unattended')
    }

    Stage 'engine install' {
        # robocopy reports success with any code below 8.
        Run robocopy.exe @('S:\ue\LocalBuilds\Engine\Windows', 'C:\UE', '/E', '/MT:32', '/NFL', '/NDL', '/NJH', '/NP') (0..7)
        if (-not (Test-Path C:\UE\Engine\Binaries\Win64\UnrealEditor-Cmd.exe)) { throw 'the installed engine has no editor' }
    }

    $stage = 'clean up'
    Write-Output "=== bake: $stage"
    Optimize-Volume -DriveLetter C -ReTrim
    Set-Location C:\
    # Compiler servers that outlive the build may hold this folder open, which is harmless.
    Remove-Item -Recurse -Force C:\bake -ErrorAction SilentlyContinue
    New-Item C:\bake-done | Out-Null
    Report 'ok'
} catch {
    Write-Output "bake failed: $_"
    Report "failed in ${stage}: $_"
    exit 1
}
