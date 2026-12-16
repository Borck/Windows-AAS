#requires -Version 5.1
<#
.SYNOPSIS
  Installs (or upgrades) Windows-AAS from a bundle built by build-package.ps1:
  plugins -> %ProgramData%\WindowsAAS\plugins, then the MSI, then optional
  per-machine settings. Idempotent: safe to re-run for upgrades.
.PARAMETER AdminPort
  Admin UI port on 127.0.0.1 (default 5080). Persisted as a service-level
  environment variable so it survives Settings-page saves.
.PARAMETER AasEnvironmentUrl
  Base URL of the BaSyx aas-environment the service reads from and writes to,
  e.g. http://basyx-server:8281. The service talks only to the environment; the
  environment registers shells/submodels in the registries itself.
.PARAMETER AasUsername / AasPassword
  HTTP Basic credentials for the environment (when it sits behind a reverse proxy).
  The password is a SecureString and is stored DPAPI-protected (machine scope), never
  in clear text. Omit both to keep the credentials already stored.
.PARAMETER NoMqtt
  Do not use MQTT at all. Changes made in the AAS are then read back from the
  environment by polling (every 5 s), so no broker is needed.
.PARAMETER MqttHost / MqttPort / MqttPlain
  Broker the service connects to. -MqttPlain disables TLS (local dev broker only).
.PARAMETER Plugin
  Plugin ids to install (default: every folder under plugins\ in the bundle).
.PARAMETER SkipPlugins
  Install the service only.
.EXAMPLE
  .\install.ps1 -AdminPort 5180 -MqttPort 11883 -MqttPlain
#>
[CmdletBinding()]
param(
  [string] $BundleDir = $PSScriptRoot,
  [string[]] $Plugin,
  [switch] $SkipPlugins,
  [int] $AdminPort,
  [string] $AasEnvironmentUrl,
  [string] $AasUsername,
  [securestring] $AasPassword,
  [switch] $NoMqtt,
  [string] $MqttHost,
  [int] $MqttPort,
  [switch] $MqttPlain
)

$ErrorActionPreference = "Stop"

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).
  IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw "Run this script from an elevated (Administrator) PowerShell." }

$dataRoot = Join-Path $env:ProgramData "WindowsAAS"
$pluginsRoot = Join-Path $dataRoot "plugins"
$overridesPath = Join-Path $dataRoot "settings.overrides.json"
$serviceName = "WindowsAAS"
$msi = Join-Path $BundleDir "WindowsAAS.msi"
if (-not (Test-Path $msi)) { throw "WindowsAAS.msi not found in $BundleDir" }

# 0. Verify bundle integrity when checksums are present.
$sumFile = Join-Path $BundleDir "SHA256SUMS.txt"
if (Test-Path $sumFile) {
  foreach ($line in Get-Content $sumFile) {
    $hash, $rel = $line -split "\s\s", 2
    $actual = (Get-FileHash (Join-Path $BundleDir $rel) -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $hash) { throw "Checksum mismatch: $rel" }
  }
  Write-Host "Bundle checksums OK."
}

# 1. Data root: SYSTEM + Administrators only (STRIDE: the service loads code from
#    plugins\, so ordinary users must not be able to write there).
New-Item -ItemType Directory -Force -Path $pluginsRoot | Out-Null
& icacls $dataRoot /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" | Out-Null
if ($LASTEXITCODE -ne 0) { throw "icacls failed on $dataRoot" }

# 2. Plugins (before the MSI, so the first service start already loads them).
#    On an upgrade the running service holds the plugin DLLs open (robocopy would
#    wait on them practically forever), so stop it first; the MSI starts it again.
$existing = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
if ($existing -and $existing.Status -ne "Stopped") {
  Write-Host "Stopping service $serviceName ..."
  Stop-Service -Name $serviceName -Force
  $existing.WaitForStatus("Stopped", [TimeSpan]::FromSeconds(60))
}
if (-not $SkipPlugins) {
  $available = Get-ChildItem (Join-Path $BundleDir "plugins") -Directory -ErrorAction SilentlyContinue
  if ($Plugin) { $available = $available | Where-Object { $Plugin -contains $_.Name } }
  foreach ($p in $available) {
    $dest = Join-Path $pluginsRoot $p.Name
    # /E /PURGE = mirror, but keep the .disabled marker an admin may have set.
    & robocopy $p.FullName $dest /E /PURGE /XF .disabled /R:2 /W:2 /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed for plugin $($p.Name) (exit $LASTEXITCODE)" }
    Write-Host "Plugin installed: $($p.Name)"
  }
  $global:LASTEXITCODE = 0
}

# 3. Machine-specific settings, written before the first start. Merges into any
#    existing overrides file. Urls is only a bootstrap value here: the Settings
#    page rewrites this file without it, so it is also set as a service env var.
if ($AasUsername -xor $AasPassword) { throw "-AasUsername and -AasPassword must be given together." }

# DPAPI (machine scope) with the same entropy as WindowsAas.Security.DpapiSecretProtector,
# so the service can decrypt what is written here ("dpapi:" prefix, base64).
function Protect-Secret([securestring] $secret) {
  Add-Type -AssemblyName System.Security
  $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secret)
  try { $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
  finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
  $cipher = [Security.Cryptography.ProtectedData]::Protect(
    [Text.Encoding]::UTF8.GetBytes($plain),
    [Text.Encoding]::UTF8.GetBytes("WindowsAAS.v1"),
    [Security.Cryptography.DataProtectionScope]::LocalMachine)
  "dpapi:" + [Convert]::ToBase64String($cipher)
}

if ($AdminPort -or $AasEnvironmentUrl -or $AasUsername -or $NoMqtt -or $MqttHost -or $MqttPort -or $MqttPlain) {
  $settings = if (Test-Path $overridesPath) { Get-Content $overridesPath -Raw | ConvertFrom-Json } else { [pscustomobject]@{} }
  function Set-Prop($obj, $name, $value) { $obj | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force }
  if ($AdminPort) { Set-Prop $settings "Urls" "http://127.0.0.1:$AdminPort" }
  if ($AasEnvironmentUrl -or $AasUsername) {
    if (-not $settings.PSObject.Properties["Aas"]) { Set-Prop $settings "Aas" ([pscustomobject]@{}) }
  }
  if ($AasEnvironmentUrl) { Set-Prop $settings.Aas "EnvironmentUrl" $AasEnvironmentUrl.TrimEnd('/') }
  if ($AasUsername) {
    Set-Prop $settings.Aas "Username" $AasUsername
    Set-Prop $settings.Aas "Password" (Protect-Secret $AasPassword)
  }
  if ($NoMqtt -or $MqttHost -or $MqttPort -or $MqttPlain) {
    if (-not $settings.PSObject.Properties["Mqtt"]) { Set-Prop $settings "Mqtt" ([pscustomobject]@{}) }
    if ($NoMqtt) { Set-Prop $settings.Mqtt "Enabled" $false }
    if ($MqttHost) { Set-Prop $settings.Mqtt "Host" $MqttHost }
    if ($MqttPort) { Set-Prop $settings.Mqtt "Port" $MqttPort }
    if ($MqttPlain) { Set-Prop $settings.Mqtt "UseTls" $false }
  }
  $settings | ConvertTo-Json -Depth 8 | Set-Content $overridesPath -Encoding utf8
  Write-Host "Settings written: $overridesPath"
}

# 4. MSI (installs/upgrades the service; Automatic start, LocalSystem).
$log = Join-Path $env:TEMP "WindowsAAS-msi.log"
Write-Host "Installing $msi ..."
$proc = Start-Process msiexec.exe -ArgumentList "/i `"$msi`" /qn /l*v `"$log`"" -Wait -PassThru
if ($proc.ExitCode -notin 0, 3010) { throw "msiexec failed with exit code $($proc.ExitCode). See $log" }

# 4b. Crash recovery: restart the service if the process dies (the MSI installs it
#     Automatic / LocalSystem, but with no recovery actions). Re-applied on every run
#     because a reinstall resets the service configuration.
& sc.exe failure $serviceName reset= 86400 actions= restart/5000/restart/5000/restart/30000 | Out-Null
if ($LASTEXITCODE -ne 0) { throw "sc failure failed (exit $LASTEXITCODE)" }
& sc.exe failureflag $serviceName 1 | Out-Null
if ($LASTEXITCODE -ne 0) { throw "sc failureflag failed (exit $LASTEXITCODE)" }

# 5. Persist the admin port as a service environment variable, then restart so
#    plugins + settings are picked up.
if ($AdminPort) {
  $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$serviceName"
  Set-ItemProperty -Path $key -Name Environment -Type MultiString -Value @("Urls=http://127.0.0.1:$AdminPort")
}
$restarted = (Get-Date).AddSeconds(-1)
Restart-Service $serviceName
# Without -AdminPort, probe the port an earlier run stored in the service environment.
$url = if ($AdminPort) { "http://127.0.0.1:$AdminPort" } else { "http://127.0.0.1:5080" }
if (-not $AdminPort) {
  $stored = (Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\$serviceName" -Name Environment -ErrorAction SilentlyContinue).Environment |
    Where-Object { $_ -like "Urls=*" } | Select-Object -First 1
  if ($stored) { $url = $stored.Substring(5) }
}

# 6. Verify: service running, UI answering, plugins enabled (service log).
$svc = Get-Service $serviceName
Write-Host "Service $serviceName : $($svc.Status) ($((Get-CimInstance Win32_Service -Filter "Name='$serviceName'").StartMode))"
$ok = $false
for ($i = 0; $i -lt 30 -and -not $ok; $i++) {
  try { $ok = (Invoke-WebRequest $url -UseBasicParsing -TimeoutSec 3).StatusCode -eq 200 } catch { Start-Sleep 2 }
}
Write-Host "Admin UI $url : $(if ($ok) { 'reachable' } else { 'NOT reachable - check the service log' })"

# The LocalSystem service logs to its temp dir: C:\Windows\SystemTemp on current
# Windows 11/Server builds, C:\Windows\Temp on older ones. The bridge (and with it
# the plugins) needs a while: the AV plugin alone takes ~15 s to enumerate devices.
$logDirs = "$env:SystemRoot\SystemTemp\windows-aas", "$env:SystemRoot\Temp\windows-aas"
$bridge = $null
for ($i = 0; $i -lt 40 -and -not $bridge; $i++) {
  $serviceLog = Get-ChildItem $logDirs -Filter "service-*.log" -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if ($serviceLog) {
    # Only lines written after this restart (log lines start with "yyyy-MM-dd HH:mm:ss").
    $bridge = Get-Content $serviceLog.FullName -Tail 400 |
      Where-Object { $_ -match "^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d.*(Bridge started|Bridge failed)" -and [datetime]$_.Substring(0, 19) -ge $restarted } |
      Select-Object -Last 1
  }
  if (-not $bridge) { Start-Sleep 3 }
}
if ($serviceLog) {
  Write-Host "Service log: $($serviceLog.FullName)"
  Get-Content $serviceLog.FullName -Tail 400 | Select-String "Enabled plugin|Failed to enable|Bridge started|Bridge failed|Connected to MQTT" |
    Select-Object -Last 8 | ForEach-Object { Write-Host "  $_" }
}
if (-not $bridge) { Write-Host "Bridge did not report within 2 minutes - check the log above." }
if (-not $ok -or $bridge -match "Bridge failed" -or -not $bridge) { exit 1 }
