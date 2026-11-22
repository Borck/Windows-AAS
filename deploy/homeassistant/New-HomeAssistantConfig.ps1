#requires -Version 5.1
<#
.SYNOPSIS
  Generates the Home Assistant configuration for Windows-AAS from what the BaSyx
  environment currently holds: a package (REST sensors, controls, display-layout
  picture) and a dashboard (audio devices, displays, layout).
.DESCRIPTION
  Reads the audio and monitor submodels published by the AV plugin
  (urn:windows-aas:av:audio:<n>, urn:windows-aas:av:monitor:<n>) and writes
    windows_aas.yaml            -> <HA config>/packages/
    windows_aas_dashboard.yaml  -> <HA config>/dashboards/
  Re-run it when devices are added or removed. See docs/HOME-ASSISTANT.md.
.PARAMETER EnvironmentUrl
  Base URL of the BaSyx aas-environment as reachable from Home Assistant.
.PARAMETER Credential
  HTTP Basic credentials, used only by this script to read the environment while
  generating (not written to the output).
.PARAMETER NoAuth
  The environment needs no authentication. Otherwise the generated configuration
  authenticates with HTTP Basic using the secrets basyx_user and basyx_password from
  Home Assistant's secrets.yaml.
.PARAMETER FromJson
  Read the submodels from a file in the environment's /submodels response format
  instead of the network (offline use, tests).
.PARAMETER OutDir
  Where to write the two files.
.PARAMETER ScanInterval
  Seconds between reads of each submodel by Home Assistant.
#>
[CmdletBinding()]
param(
  [string] $EnvironmentUrl = "https://basyx.borckla.de",
  [pscredential] $Credential,
  [switch] $NoAuth,
  [string] $FromJson,
  [string] $OutDir = (Join-Path $PSScriptRoot "generated"),
  [int] $ScanInterval = 5
)

$ErrorActionPreference = "Stop"
$EnvironmentUrl = $EnvironmentUrl.TrimEnd('/')

# Authentication lines for rest / rest_command entries (indent = leading spaces).
function Get-AuthLines([int] $indent) {
  if ($NoAuth) { return @() }
  $pad = " " * $indent
  @("${pad}authentication: basic", "${pad}username: !secret basyx_user", "${pad}password: !secret basyx_password")
}

function ConvertTo-Base64Url([string] $text) {
  [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

# YAML single-quoted scalar.
function Q([string] $text) { "'" + $text.Replace("'", "''") + "'" }

# --- 1. Read the submodels ---------------------------------------------------
if ($FromJson) {
  $all = (Get-Content $FromJson -Raw | ConvertFrom-Json).result
} else {
  $all = @()
  $url = "$EnvironmentUrl/submodels?limit=500"
  $request = @{ Uri = $url; TimeoutSec = 20 }
  if ($Credential) {
    # Send the header ourselves: Windows PowerShell 5.1 has no -Authentication Basic.
    $plain = $Credential.GetNetworkCredential()
    $token = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($plain.UserName):$($plain.Password)"))
    $request.Headers = @{ Authorization = "Basic $token" }
  }
  $page = Invoke-RestMethod @request
  $all += $page.result
}

function Get-Devices([string] $prefix) {
  foreach ($sm in ($all | Where-Object { $_.id -like "$prefix*" } | Sort-Object { [int]($_.id.Substring($prefix.Length)) })) {
    $values = @{}
    foreach ($e in $sm.submodelElements) { $values[$e.idShort] = [string]$e.value }
    [pscustomobject]@{
      Id      = $sm.id
      B64     = ConvertTo-Base64Url $sm.id
      IdShort = $sm.idShort
      Slug    = "windows_aas_" + $sm.idShort.ToLowerInvariant()
      Name    = "Windows AAS $($sm.idShort)"
      Values  = $values
    }
  }
}

$audio = @(Get-Devices "urn:windows-aas:av:audio:")
$render = @($audio | Where-Object { $_.Values["Direction"] -eq "Render" })
$capture = @($audio | Where-Object { $_.Values["Direction"] -eq "Capture" })
$monitors = @(Get-Devices "urn:windows-aas:av:monitor:")
Write-Host "Found $($render.Count) output, $($capture.Count) input device(s), $($monitors.Count) monitor(s)."

# --- 2. Package ----------------------------------------------------------------
$p = New-Object System.Text.StringBuilder
function Add([string] $line = "") { [void]$p.AppendLine($line) }

# Pull one element out of the submodel JSON.
function Elem([string] $idShort) {
  "{{ (value_json.submodelElements | selectattr('idShort','eq','$idShort') | first).value }}"
}

function Add-RestSensors($dev, [string[]] $elements, [switch] $WithFormat) {
  Add "  - resource: $(Q "$EnvironmentUrl/submodels/$($dev.B64)")"
  foreach ($l in (Get-AuthLines 4)) { Add $l }
  Add "    scan_interval: $ScanInterval"
  Add "    timeout: 10"
  Add "    sensor:"
  foreach ($el in $elements) {
    Add "      - name: $(Q "$($dev.Name) $el")"
    Add "        unique_id: $(Q "$($dev.Slug)_$($el.ToLowerInvariant())")"
    Add "        value_template: $(Q (Elem $el))"
    if ($el -eq "LastUpdate") { Add "        device_class: timestamp" }
  }
  if ($WithFormat) {
    Add "      - name: $(Q "$($dev.Name) Format")"
    Add "        unique_id: $(Q "$($dev.Slug)_format")"
    Add "        value_template: $(Q ("{{ (value_json.submodelElements | selectattr('idShort','eq','SampleRate') | first).value }} Hz, {{ (value_json.submodelElements | selectattr('idShort','eq','Channels') | first).value }} Kanäle, {{ (value_json.submodelElements | selectattr('idShort','eq','BitsPerSample') | first).value }} Bit"))"
  }
}

function Add-SetCall($dev, [string] $path, [string] $valueTemplate, [string] $refreshSensor) {
  Add "          - action: rest_command.windows_aas_set"
  Add "            data:"
  Add "              submodel: $(Q $dev.B64)"
  Add "              path: $(Q $path)"
  Add "              value: $(Q $valueTemplate)"
  Add "          - action: homeassistant.update_entity"
  Add "            target:"
  Add "              entity_id: $refreshSensor"
}

Add "# Generated by deploy/homeassistant/New-HomeAssistantConfig.ps1 - do not edit by hand."
Add "# Source: $EnvironmentUrl   Devices: $($render.Count) out, $($capture.Count) in, $($monitors.Count) monitor(s)"
Add "# Put this file in <HA config>/packages/ (homeassistant: packages: !include_dir_named packages)."
Add ""
Add "# One generic write: PATCH the value of one element in the AAS. Windows-AAS reads"
Add "# it from there and applies it to the PC (takes ~10-25 s) and writes the real value back."
Add "rest_command:"
Add "  windows_aas_set:"
Add "    url: $(Q "$EnvironmentUrl/submodels/{{ submodel }}/submodel-elements/{{ path }}/`$value")"
foreach ($l in (Get-AuthLines 4)) { Add $l }
Add "    method: patch"
Add "    content_type: application/json"
Add "    payload: $(Q '"{{ value }}"')"
Add "    timeout: 10"
Add ""

if ($audio.Count + $monitors.Count -gt 0) {
  Add "rest:"
  foreach ($d in $audio) { Add-RestSensors $d @("Volume", "Muted", "State", "LastUpdate") -WithFormat }
  foreach ($m in $monitors) {
    Add-RestSensors $m @("Resolution", "RefreshRate", "BitDepth", "PositionX", "PositionY", "Primary", "DeviceName", "LastUpdate")
  }
  Add ""
}

Add "template:"
if ($audio.Count -gt 0) {
  Add "  - number:"
  foreach ($d in $audio) {
    $vol = "sensor.$($d.Slug)_volume"
    Add "      - name: $(Q "$($d.Name) Volume Set")"
    Add "        unique_id: $(Q "$($d.Slug)_volume_set")"
    Add "        unit_of_measurement: '%'"
    Add "        min: 0"
    Add "        max: 100"
    Add "        step: 1"
    Add "        state: $(Q "{{ (states('$vol') | float(0) * 100) | round(0) }}")"
    Add "        availability: $(Q "{{ states('$vol') not in ['unknown', 'unavailable'] }}")"
    Add "        icon: mdi:volume-high"
    Add "        set_value:"
    Add-SetCall $d "Volume" "{{ (value | float(0) / 100) | round(4) }}" $vol
  }
  Add "  - switch:"
  foreach ($d in $audio) {
    $muted = "sensor.$($d.Slug)_muted"
    Add "      - name: $(Q "$($d.Name) Mute")"
    Add "        unique_id: $(Q "$($d.Slug)_mute")"
    Add "        state: $(Q "{{ states('$muted') | lower == 'true' }}")"
    Add "        availability: $(Q "{{ states('$muted') not in ['unknown', 'unavailable'] }}")"
    Add "        icon: $(Q "{{ 'mdi:volume-off' if states('$muted') | lower == 'true' else 'mdi:volume-high' }}")"
    Add "        turn_on:"
    Add-SetCall $d "Muted" "true" $muted
    Add "        turn_off:"
    Add-SetCall $d "Muted" "false" $muted
  }
}

if ($monitors.Count -gt 0) {
  Add "  - select:"
  $resolutions = "'3840x2160', '3440x1440', '2560x1600', '2560x1440', '1920x1200', '1920x1080', '1680x1050', '1600x900', '1440x900', '1366x768', '1280x720'"
  $refreshes = "'30', '50', '59', '60', '75', '90', '100', '120', '144', '165', '240'"
  $depths = "'16', '24', '32'"
  foreach ($m in $monitors) {
    foreach ($spec in @(
        @{ Path = "Resolution"; Label = "Resolution"; Options = $resolutions },
        @{ Path = "RefreshRate"; Label = "RefreshRate"; Options = $refreshes },
        @{ Path = "BitDepth"; Label = "BitDepth"; Options = $depths })) {
      $sensor = "sensor.$($m.Slug)_$($spec.Path.ToLowerInvariant())"
      Add "      - name: $(Q "$($m.Name) $($spec.Label) Set")"
      Add "        unique_id: $(Q "$($m.Slug)_$($spec.Path.ToLowerInvariant())_set")"
      Add "        state: $(Q "{{ states('$sensor') }}")"
      Add "        options: $(Q "{{ ([states('$sensor')] + [$($spec.Options)]) | unique | list }}")"
      Add "        availability: $(Q "{{ states('$sensor') not in ['unknown', 'unavailable'] }}")"
      Add "        select_option:"
      Add-SetCall $m $spec.Path "{{ option }}" $sensor
    }
  }

  # Layout picture: an SVG drawn from the monitors' positions and resolutions.
  $mons = ($monitors | ForEach-Object {
      "{'n': '$($_.Id.Substring($_.Id.LastIndexOf(':') + 1))', " +
      "'res': states('sensor.$($_.Slug)_resolution'), " +
      "'x': states('sensor.$($_.Slug)_positionx') | int(0), " +
      "'y': states('sensor.$($_.Slug)_positiony') | int(0), " +
      "'p': states('sensor.$($_.Slug)_primary') | lower == 'true'}"
    }) -join ",`n    "
  Add "  - sensor:"
  Add "      - name: 'Windows AAS Display Layout'"
  Add "        unique_id: 'windows_aas_display_layout'"
  Add "        state: '$($monitors.Count) Bildschirme'"
  Add "        icon: mdi:monitor-multiple"
  Add "        picture: |-"
  $svg = @"
{%- set mons = [
    $mons
  ] -%}
{%- set ns = namespace(x0=0, y0=0, x1=1, y1=1, r=[]) -%}
{%- for m in mons -%}
  {%- set wh = m.res.split('x') -%}
  {%- set w = wh[0] | int(1920) -%}
  {%- set h = (wh[1] | int(1080)) if wh | length > 1 else 1080 -%}
  {%- set ns.x0 = [ns.x0, m.x] | min -%}
  {%- set ns.y0 = [ns.y0, m.y] | min -%}
  {%- set ns.x1 = [ns.x1, m.x + w] | max -%}
  {%- set ns.y1 = [ns.y1, m.y + h] | max -%}
  {%- set ns.r = ns.r + [{'n': m.n, 'x': m.x, 'y': m.y, 'w': w, 'h': h, 'p': m.p, 'res': m.res}] -%}
{%- endfor -%}
{%- set sc = [560 / (ns.x1 - ns.x0), 260 / (ns.y1 - ns.y0)] | min -%}
{%- set ox = 20 + (560 - (ns.x1 - ns.x0) * sc) / 2 -%}
{%- set oy = 20 + (260 - (ns.y1 - ns.y0) * sc) / 2 -%}
{%- set svg -%}
<svg xmlns='http://www.w3.org/2000/svg' width='600' height='300' viewBox='0 0 600 300'><rect width='600' height='300' fill='rgb(28,28,28)'/>
{%- for r in ns.r -%}
  {%- set rx = ox + (r.x - ns.x0) * sc -%}
  {%- set ry = oy + (r.y - ns.y0) * sc -%}
  {%- set rw = r.w * sc -%}
  {%- set rh = r.h * sc -%}
<rect x='{{ rx | round(1) }}' y='{{ ry | round(1) }}' width='{{ rw | round(1) }}' height='{{ rh | round(1) }}' rx='4' fill='{{ "rgb(54,120,196)" if r.p else "rgb(40,84,130)" }}' stroke='white' stroke-width='2'/>
<text x='{{ (rx + rw / 2) | round(1) }}' y='{{ (ry + rh / 2) | round(1) }}' fill='white' font-size='26' font-family='sans-serif' text-anchor='middle'>{{ r.n }}</text>
<text x='{{ (rx + rw / 2) | round(1) }}' y='{{ (ry + rh / 2 + 20) | round(1) }}' fill='rgb(210,210,210)' font-size='12' font-family='sans-serif' text-anchor='middle'>{{ r.res }}</text>
{%- endfor -%}
</svg>
{%- endset -%}
data:image/svg+xml;charset=utf-8,{{ svg | urlencode }}
"@
  foreach ($line in ($svg -split "`r?`n")) { Add "          $line" }
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$packagePath = Join-Path $OutDir "windows_aas.yaml"
[IO.File]::WriteAllText($packagePath, $p.ToString(), (New-Object Text.UTF8Encoding($false)))

# --- 3. Dashboard ---------------------------------------------------------------
$d = New-Object System.Text.StringBuilder
function AddD([string] $line = "") { [void]$d.AppendLine($line) }

function Add-AudioCard($dev) {
  $name = if ($dev.Values["FriendlyName"]) { $dev.Values["FriendlyName"] } else { $dev.IdShort }
  AddD "      - type: entities"
  AddD "        title: $(Q $name)"
  AddD "        show_header_toggle: false"
  AddD "        entities:"
  AddD "          - entity: number.$($dev.Slug)_volume_set"
  AddD "            name: Lautstärke"
  AddD "          - entity: switch.$($dev.Slug)_mute"
  AddD "            name: Stumm"
  AddD "          - entity: sensor.$($dev.Slug)_state"
  AddD "            name: Status"
  AddD "          - entity: sensor.$($dev.Slug)_format"
  AddD "            name: Format"
  AddD "          - entity: sensor.$($dev.Slug)_lastupdate"
  AddD "            name: Zuletzt aktualisiert"
}

AddD "# Generated by deploy/homeassistant/New-HomeAssistantConfig.ps1 - do not edit by hand."
AddD "# Put this file in <HA config>/dashboards/ and register it (docs/HOME-ASSISTANT.md)."
AddD "title: Windows"
AddD "views:"
AddD "  - title: Windows"
AddD "    path: windows"
AddD "    icon: mdi:microsoft-windows"
AddD "    cards:"
AddD "      - type: markdown"
AddD "        content: |"
AddD "          ## Windows-PC"
AddD "          Einstellungen werden über die AAS an den PC übergeben. Es dauert etwa 10–25 Sekunden,"
AddD "          bis Windows sie übernommen hat; danach zeigt die Karte den tatsächlich gesetzten Wert."
AddD ""
AddD "      - type: markdown"
AddD "        title: Bildschirme"
if ($monitors.Count -eq 0) {
  AddD "        content: |"
  AddD "          Der Windows-Dienst meldet derzeit **keine Bildschirme** (ein Dienst hat keinen Desktop)."
  AddD "          Sobald welche in der AAS stehen, Konfiguration neu erzeugen."
} else {
  AddD "        content: Anordnung der Bildschirme (Hauptbildschirm heller)."
  AddD ""
  AddD "      - type: picture-entity"
  AddD "        entity: sensor.windows_aas_display_layout"
  AddD "        show_name: false"
  AddD "        show_state: true"
  foreach ($m in $monitors) {
    $label = "Bildschirm $($m.Id.Substring($m.Id.LastIndexOf(':') + 1))"
    if ($m.Values["DeviceName"]) { $label += " ($($m.Values['DeviceName']))" }
    if ($m.Values["Primary"] -eq "true") { $label += " - Hauptbildschirm" }
    AddD ""
    AddD "      - type: entities"
    AddD "        title: $(Q $label)"
    AddD "        show_header_toggle: false"
    AddD "        entities:"
    AddD "          - entity: select.$($m.Slug)_resolution_set"
    AddD "            name: Auflösung"
    AddD "          - entity: select.$($m.Slug)_refreshrate_set"
    AddD "            name: Bildwiederholrate (Hz)"
    AddD "          - entity: select.$($m.Slug)_bitdepth_set"
    AddD "            name: Farbtiefe (Bit)"
    AddD "          - entity: sensor.$($m.Slug)_positionx"
    AddD "            name: Position X"
    AddD "          - entity: sensor.$($m.Slug)_positiony"
    AddD "            name: Position Y"
    AddD "          - entity: sensor.$($m.Slug)_lastupdate"
    AddD "            name: Zuletzt aktualisiert"
  }
}
AddD ""
AddD "      - type: markdown"
AddD "        title: Audioausgabe"
AddD "        content: $(if ($render.Count) { Q 'Wiedergabegeräte – Lautstärke und Stummschaltung.' } else { Q 'Keine Wiedergabegeräte gemeldet.' })"
foreach ($dev in $render) { AddD ""; Add-AudioCard $dev }
if ($capture.Count -gt 0) {
  AddD ""
  AddD "      - type: markdown"
  AddD "        title: Audioeingabe"
  AddD "        content: 'Aufnahmegeräte – Pegel und Stummschaltung.'"
  foreach ($dev in $capture) { AddD ""; Add-AudioCard $dev }
}

$dashboardPath = Join-Path $OutDir "windows_aas_dashboard.yaml"
[IO.File]::WriteAllText($dashboardPath, $d.ToString(), (New-Object Text.UTF8Encoding($false)))

Write-Host "Wrote $packagePath"
Write-Host "Wrote $dashboardPath"
