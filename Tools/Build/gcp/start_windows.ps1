# Startup script of a Windows build VM: run one GitHub job.
# It must not shut the VM down. A stopped VM loses its deletion timer but still pays for its disk.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# The VM's disk is larger than the image's, and Windows does not extend C: by itself.
$size = (Get-PartitionSupportedSize -DriveLetter C).SizeMax
if ((Get-Partition -DriveLetter C).Size -lt $size) { Resize-Partition -DriveLetter C -Size $size }

# Windows' own TLS looks up revoked certificates on port 80, which the network blocks. Every git
# connection would wait a minute for that to time out.
& 'C:\Program Files\Git\cmd\git.exe' config --system http.sslBackend openssl
if ($LASTEXITCODE -ne 0) { throw 'cannot configure git' }

$jit = Invoke-RestMethod -Headers @{ 'Metadata-Flavor' = 'Google' } `
    -Uri 'http://metadata.google.internal/computeMetadata/v1/instance/attributes/jit-config'

# Startup scripts run as SYSTEM, whose profile Unreal handles badly. Use a local account whose
# password exists only for this boot.
$bytes = New-Object byte[] 24
[Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$password = 'Aa1!' + [Convert]::ToBase64String($bytes)
Set-LocalUser -Name runner -Password (ConvertTo-SecureString $password -AsPlainText -Force)

$action = New-ScheduledTaskAction -Execute 'C:\r\run.cmd' -Argument "--jitconfig $jit" -WorkingDirectory 'C:\r'
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -Priority 4
Register-ScheduledTask -TaskName runner -Action $action -Settings $settings `
    -User "$env:COMPUTERNAME\runner" -Password $password -RunLevel Highest -Force | Out-Null
Start-ScheduledTask -TaskName runner
