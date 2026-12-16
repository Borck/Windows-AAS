#requires -Version 5.1
<#
.SYNOPSIS
  Removes the Windows-AAS service. Plugins, settings and data under
  %ProgramData%\WindowsAAS are kept unless -RemoveData is given.
#>
[CmdletBinding()]
param([switch] $RemoveData)

$ErrorActionPreference = "Stop"
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).
  IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw "Run this script from an elevated (Administrator) PowerShell." }

$uninstallKeys = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
                 "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
$entry = Get-ItemProperty $uninstallKeys -ErrorAction SilentlyContinue |
  Where-Object { $_.DisplayName -eq "Windows-AAS" -and $_.Publisher -eq "Christian Borck" } |
  Select-Object -First 1

if ($entry) {
  $code = $entry.PSChildName
  if ($code -notmatch '^\{[0-9A-Fa-f-]{36}\}$') { $code = $entry.UninstallString -replace '^.*(\{[0-9A-Fa-f-]{36}\}).*$', '$1' }
  $p = Start-Process msiexec.exe -ArgumentList "/x $code /qn" -Wait -PassThru
  if ($p.ExitCode -notin 0, 3010) { throw "msiexec /x failed with exit code $($p.ExitCode)" }
  Write-Host "Windows-AAS service uninstalled."
} else {
  Write-Host "Windows-AAS is not installed (no uninstall entry found)."
}

if ($RemoveData) {
  Remove-Item -Recurse -Force (Join-Path $env:ProgramData "WindowsAAS") -ErrorAction SilentlyContinue
  Write-Host "Removed $env:ProgramData\WindowsAAS."
}
