#requires -Version 5.1
<#
.SYNOPSIS
  Builds the self-contained Windows-AAS install bundle: MSI + all bundled plugins
  + the Docker infrastructure stack + install/uninstall scripts.
.DESCRIPTION
  Output: dist\WindowsAAS-<Version>\ and dist\WindowsAAS-<Version>.zip
    WindowsAAS.msi        service (self-contained win-x64)
    plugins\<plugin-id>\  one published folder per plugin in src\Plugins\
    infra\                docker compose stack (BaSyx, registries, Mosquitto)
    install.ps1, uninstall.ps1, SHA256SUMS.txt
  See docs/PACKAGE-INSTALL.md.
.NOTES
  Requires Windows and the .NET 10 SDK. WiX is restored as a NuGet SDK; no global
  `wix` tool is needed.
#>
param(
  [string] $Version = "0.1.0",
  [string] $Configuration = "Release"
)

$ErrorActionPreference = "Stop"
$root = (Resolve-Path "$PSScriptRoot\..\..").Path
$bundle = Join-Path $root "dist\WindowsAAS-$Version"

function Invoke-Native {
  param([string] $Label)
  if ($LASTEXITCODE -ne 0) { throw "$Label failed (exit code $LASTEXITCODE)." }
}

if (Test-Path $bundle) { Remove-Item -Recurse -Force $bundle }
New-Item -ItemType Directory -Force -Path $bundle | Out-Null

# 1. Service MSI (publishes the service, then builds the MSI).
& (Join-Path $root "deploy\installer\build-msi.ps1") -Configuration $Configuration -Version $Version
Invoke-Native "build-msi.ps1"
$msi = Join-Path $root "deploy\installer\bin\x64\$Configuration\WindowsAAS.msi"
if (-not (Test-Path $msi)) { throw "MSI not found at $msi" }
Copy-Item $msi (Join-Path $bundle "WindowsAAS.msi")

# 2. Plugins: publish each project under src\Plugins, folder named by manifest id.
$stage = Join-Path $root "dist\.stage"
if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
foreach ($proj in Get-ChildItem (Join-Path $root "src\Plugins") -Recurse -Filter *.csproj) {
  $out = Join-Path $stage $proj.BaseName
  Write-Host "Publishing plugin $($proj.BaseName) ..."
  dotnet publish $proj.FullName -c $Configuration -o $out /p:Version=$Version
  Invoke-Native "dotnet publish $($proj.BaseName)"
  $manifest = Get-Content (Join-Path $out "plugin.json") -Raw | ConvertFrom-Json
  $dest = Join-Path $bundle "plugins\$($manifest.id)"
  New-Item -ItemType Directory -Force -Path $dest | Out-Null
  # The host provides WindowsAas.Abstractions; symbols are not needed at runtime.
  Copy-Item (Join-Path $out "*") $dest -Recurse -Exclude "*.pdb"
}
Remove-Item -Recurse -Force $stage

# 3. Infrastructure stack and scripts.
$infra = Join-Path $bundle "infra"
New-Item -ItemType Directory -Force -Path $infra | Out-Null
Copy-Item (Join-Path $root "deploy\docker-compose.yml") $infra
Copy-Item (Join-Path $root "deploy\docker-compose.local.yml") $infra
Copy-Item (Join-Path $root "deploy\basyx") $infra -Recurse
Copy-Item (Join-Path $root "deploy\mosquitto") $infra -Recurse
Copy-Item (Join-Path $PSScriptRoot "install.ps1") $bundle
Copy-Item (Join-Path $PSScriptRoot "uninstall.ps1") $bundle

# 4. Checksums + zip.
$sums = Get-ChildItem $bundle -Recurse -File | Where-Object { $_.Name -ne "SHA256SUMS.txt" } | ForEach-Object {
  $rel = $_.FullName.Substring($bundle.Length + 1)
  "{0}  {1}" -f (Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant(), $rel
}
$sums | Set-Content (Join-Path $bundle "SHA256SUMS.txt") -Encoding ascii

$zip = "$bundle.zip"
if (Test-Path $zip) { Remove-Item $zip }
Compress-Archive -Path "$bundle\*" -DestinationPath $zip
Write-Host "Bundle: $bundle"
Write-Host "Zip:    $zip ($([math]::Round((Get-Item $zip).Length / 1MB, 1)) MB)"
