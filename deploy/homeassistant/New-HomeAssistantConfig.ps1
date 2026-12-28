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
.PARAMETER ScenesFile
  The display scenes (Work, Gaming, ...) as JSON, see scenes.json next to this script.
  Scenes live in Home Assistant: each button sends its arrangement to the PC, which
  only offers the display capabilities (urn:windows-aas:av:displays).
  Besides "displays" (and "align") a scene may have "before" and "after" (lists of Home
  Assistant actions, run before the arrangement is sent / after Windows has applied it)
  and "audioOutput" (part of the playback device's name that becomes the Windows default
  output, urn:windows-aas:av:audiorouting). Each scene becomes the script
  script.windows_aas_szene_<name>, started by its button and by the selector.
.PARAMETER WakeOnLanMac
  MAC address of the PC's network adapter (aa:bb:cc:dd:ee:ff). Adds a "PC starten" button
  to the Szenen view. The button entity is created by Home Assistant's own Wake on LAN
  integration (Settings > Devices & services > Add integration > Wake on LAN, same MAC);
  this script only references it (button.wake_on_lan_<mac with underscores>).
#>
[CmdletBinding()]
param(
  [string] $EnvironmentUrl = "https://basyx.borckla.de",
  [pscredential] $Credential,
  [switch] $NoAuth,
  [string] $FromJson,
  [string] $OutDir = (Join-Path $PSScriptRoot "generated"),
  [int] $ScanInterval = 5,
  [string] $ScenesFile = (Join-Path $PSScriptRoot "scenes.json"),
  [string] $WakeOnLanMac
)

$ErrorActionPreference = "Stop"
$EnvironmentUrl = $EnvironmentUrl.TrimEnd('/')
if ($WakeOnLanMac -and $WakeOnLanMac -notmatch '^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$') {
  throw "WakeOnLanMac '$WakeOnLanMac' is not a MAC address (aa:bb:cc:dd:ee:ff)."
}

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
  $all = (Get-Content $FromJson -Raw -Encoding UTF8 | ConvertFrom-Json).result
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
# Display layout: the AV plugin publishes the displays' capabilities and takes a
# complete arrangement (ApplyLayout) as one JSON text.
$displaysId = "urn:windows-aas:av:displays"
$displaysSm = $all | Where-Object { $_.id -eq $displaysId } | Select-Object -First 1
$displaysCtl = [pscustomobject]@{ B64 = ConvertTo-Base64Url $displaysId }
# Audio routing: which playback/recording device is the Windows default. Each direction
# is offered only when the service publishes its list (Outputs / Inputs) and its
# write-only trigger (SetDefaultOutput / SetDefaultInput).
$routingId = "urn:windows-aas:av:audiorouting"
$routingSm = $all | Where-Object { $_.id -eq $routingId } | Select-Object -First 1
$routingB64 = ConvertTo-Base64Url $routingId
$routingNames = @(if ($routingSm) { $routingSm.submodelElements | ForEach-Object { $_.idShort } })
$hasOutputs = ($routingNames -contains "Outputs") -and ($routingNames -contains "SetDefaultOutput")
$hasInputs = ($routingNames -contains "Inputs") -and ($routingNames -contains "SetDefaultInput")
# Power control (opt-in plugin of the service): actions such as shutdown or restart.
$powerId = "urn:windows-aas:power"
$powerSm = $all | Where-Object { $_.id -eq $powerId } | Select-Object -First 1
$powerB64 = ConvertTo-Base64Url $powerId
$powerNames = @(if ($powerSm) { $powerSm.submodelElements | ForEach-Object { $_.idShort } })
$hasPower = ($powerNames -contains "Action") -and ($powerNames -contains "Actions")
# Button per action: Windows-AAS action word, entity suffix, label, icon, ask before sending.
$powerActions = @(
  @{ Action = "Shutdown";  Slug = "shutdown";  Label = "Herunterfahren"; Icon = "mdi:power";          Confirm = $true },
  @{ Action = "Restart";   Slug = "restart";   Label = "Neu starten";    Icon = "mdi:restart";        Confirm = $true },
  @{ Action = "Sleep";     Slug = "sleep";     Label = "Standby";        Icon = "mdi:power-sleep";    Confirm = $true },
  @{ Action = "Hibernate"; Slug = "hibernate"; Label = "Ruhezustand";    Icon = "mdi:sleep";          Confirm = $true },
  @{ Action = "Lock";      Slug = "lock";      Label = "Sperren";        Icon = "mdi:lock";           Confirm = $false },
  @{ Action = "SignOut";   Slug = "signout";   Label = "Abmelden";       Icon = "mdi:logout";         Confirm = $true },
  @{ Action = "Cancel";    Slug = "cancel";    Label = "Abbrechen";      Icon = "mdi:cancel";         Confirm = $false })

# Bluetooth (opt-in plugin of the service): list, connect, disconnect, remove, scan and pair.
$btId = "urn:windows-aas:bluetooth"
$btSm = $all | Where-Object { $_.id -eq $btId } | Select-Object -First 1
$btB64 = ConvertTo-Base64Url $btId
$btNames = @(if ($btSm) { $btSm.submodelElements | ForEach-Object { $_.idShort } })
$hasBt = ($btNames -contains "Devices") -and ($btNames -contains "Connect")
# Pairing questions of the device (compare a code, type a PIN): the plugin reports them in PairingPrompt
# and takes the answer in PairingResponse.
$hasPairing = $hasBt -and ($btNames -contains "PairingPrompt") -and ($btNames -contains "PairingResponse")

# Driver restart (AV plugin): restarts the video and/or audio drivers of the PC.
$drvId = "urn:windows-aas:av:drivers"
$drvSm = $all | Where-Object { $_.id -eq $drvId } | Select-Object -First 1
$drvB64 = ConvertTo-Base64Url $drvId
$drvNames = @(if ($drvSm) { $drvSm.submodelElements | ForEach-Object { $_.idShort } })
$hasDrivers = ($drvNames -contains "Restart")
$driverScopes = @(
  @{ Scope = "Video"; Slug = "video"; Label = "Grafiktreiber neu starten"; Icon = "mdi:monitor-shimmer";  Warn = "Die Bildschirme werden einige Sekunden dunkel, ein Vollbildspiel kann dabei beendet werden; die Anordnung wird danach wiederhergestellt." },
  @{ Scope = "Audio"; Slug = "audio"; Label = "Audiotreiber neu starten";  Icon = "mdi:speaker-wireless"; Warn = "Ton und Standardgeräte fehlen für einige Sekunden (alle Audiogeräte, auch virtuelle)." })

# Entity-id friendly form of a scene name; falls back to its position.
function Get-SceneSlug([string] $name, [int] $index) {
  # Same transliteration Home Assistant applies when it derives an entity id from a name.
  $plain = $name.ToLowerInvariant().Replace('ä', 'a').Replace('ö', 'o').Replace('ü', 'u').Replace('ß', 'ss')
  $slug = [regex]::Replace($plain, '[^a-z0-9]+', '_').Trim('_')
  if ($slug) { $slug } else { "scene_$index" }
}

function Get-SceneIcon($scene) {
  if ($scene.icon) { return [string]$scene.icon }
  switch -Regex ($scene.name) {
    'game|gaming|spiel|tv|konsole' { return 'mdi:gamepad-variant' }
    'work|arbeit|buero|büro|office' { return 'mdi:briefcase' }
    'film|movie|kino|cinema' { return 'mdi:movie-open' }
    default { return 'mdi:monitor-multiple' }
  }
}

# Jinja string literal.
function J([string] $text) { "'" + $text.Replace('\', '\\').Replace("'", "\'") + "'" }

# --- Scenes: defined in a file, sent to the PC as a whole ---
if (-not (Test-Path $ScenesFile)) { throw "Scenes file not found: $ScenesFile" }
$sceneDefs = @((Get-Content $ScenesFile -Raw -Encoding UTF8 | ConvertFrom-Json).scenes)
$scenes = @()
$seenNames = @{}
foreach ($def in $sceneDefs) {
  if (-not $def.name) { throw "A scene in $ScenesFile has no name." }
  if ($seenNames.ContainsKey($def.name.ToLowerInvariant())) { throw "Scene '$($def.name)' is defined twice." }
  $seenNames[$def.name.ToLowerInvariant()] = $true
  $disp = @($def.displays)
  if ($disp.Count -eq 0 -or ($disp | Where-Object { -not $_.match })) { throw "Scene '$($def.name)' needs displays, each with a 'match'." }
  if (@($disp | Where-Object { $_.primary }).Count -gt 1) { throw "Scene '$($def.name)' has more than one primary display." }
  $apply = [ordered]@{}
  if ($def.align) { $apply.align = $def.align }
  $apply.displays = $disp
  $json = ConvertTo-Json $apply -Depth 6 -Compress
  if ($json -match '\{\{|\{%|\{#') { throw "Scene '$($def.name)' contains a template marker." }
  foreach ($key in 'before', 'after', 'onMissingDisplay') {
    foreach ($act in @($def.$key | Where-Object { $null -ne $_ })) {
      if ($act -isnot [pscustomobject]) { throw "Scene '$($def.name)': every entry of '$key' must be a Home Assistant action object." }
    }
  }
  if ($def.audioOutput -and ([string]$def.audioOutput -match '\{\{|\{%|\{#|"')) { throw "Scene '$($def.name)': audioOutput must be plain text." }
  $scenes += [pscustomobject]@{
    Name = [string]$def.name; Def = $def; Json = $json; Icon = Get-SceneIcon $def
    Before = @($def.before | Where-Object { $null -ne $_ }); After = @($def.after | Where-Object { $null -ne $_ })
    OnMissing = @($def.onMissingDisplay | Where-Object { $null -ne $_ })
    Audio = [string]$def.audioOutput
  }
}

Write-Host "Found $($render.Count) output, $($capture.Count) input device(s), $($monitors.Count) monitor(s), $($scenes.Count) scene(s)$(if (-not $displaysSm) { ' (displays submodel not published yet)' })."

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
Add "# Source: $EnvironmentUrl   Devices: $($render.Count) out, $($capture.Count) in, $($monitors.Count) monitor(s), $($scenes.Count) scene(s)"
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
Add "# Sends a complete display arrangement (JSON text) to the PC, which applies it as a whole."
Add "  windows_aas_apply_layout:"
Add "    url: $(Q "$EnvironmentUrl/submodels/$($displaysCtl.B64)/submodel-elements/ApplyLayout/`$value")"
foreach ($l in (Get-AuthLines 4)) { Add $l }
Add "    method: patch"
Add "    content_type: application/json"
Add "    payload: $(Q '{{ layout | tojson }}')"
Add "    timeout: 10"
Add ""
Add "# Makes one playback device the Windows default output (urn:windows-aas:av:audiorouting)."
Add "# The PC picks the device whose name contains the text, once it is there."
Add "  windows_aas_set_default_output:"
Add "    url: $(Q "$EnvironmentUrl/submodels/$(ConvertTo-Base64Url 'urn:windows-aas:av:audiorouting')/submodel-elements/SetDefaultOutput/`$value")"
foreach ($l in (Get-AuthLines 4)) { Add $l }
Add "    method: patch"
Add "    content_type: application/json"
Add "    payload: $(Q '"{{ match }}"')"
Add "    timeout: 10"
Add ""
if ($hasPower) {
  Add "# Power control: the PC runs the action (shutdown, restart, sleep, ...) once it sees the text."
  Add "  windows_aas_power_action:"
  Add "    url: $(Q "$EnvironmentUrl/submodels/$powerB64/submodel-elements/Action/`$value")"
  foreach ($l in (Get-AuthLines 4)) { Add $l }
  Add "    method: patch"
  Add "    content_type: application/json"
  Add "    payload: $(Q '"{{ action }}"')"
  Add "    timeout: 10"
  Add ""
}
if ($hasDrivers) {
  Add "# Driver restart: Video, Audio or All."
  Add "  windows_aas_restart_drivers:"
  Add "    url: $(Q "$EnvironmentUrl/submodels/$drvB64/submodel-elements/Restart/`$value")"
  foreach ($l in (Get-AuthLines 4)) { Add $l }
  Add "    method: patch"
  Add "    content_type: application/json"
  Add "    payload: $(Q '"{{ scope }}"')"
  Add "    timeout: 10"
  Add ""
}
if ($hasBt) {
  Add "# Bluetooth: write a device (name or address) to Connect, Disconnect, Remove or Pair, or any text to Scan."
  Add "  windows_aas_bluetooth_write:"
  Add "    url: $(Q "$EnvironmentUrl/submodels/$btB64/submodel-elements/{{ element }}/`$value")"
  foreach ($l in (Get-AuthLines 4)) { Add $l }
  Add "    method: patch"
  Add "    content_type: application/json"
  Add "    payload: $(Q '"{{ value }}"')"
  Add "    timeout: 10"
  Add ""
}
if ($hasInputs) {
  Add "# Same for the recording devices: the default input (microphone)."
  Add "  windows_aas_set_default_input:"
  Add "    url: $(Q "$EnvironmentUrl/submodels/$routingB64/submodel-elements/SetDefaultInput/`$value")"
  foreach ($l in (Get-AuthLines 4)) { Add $l }
  Add "    method: patch"
  Add "    content_type: application/json"
  Add "    payload: $(Q '"{{ match }}"')"
  Add "    timeout: 10"
  Add ""
}

Add "rest:"
foreach ($d in $audio) { Add-RestSensors $d @("Volume", "Muted", "State", "LastUpdate") -WithFormat }
foreach ($m in $monitors) {
  Add-RestSensors $m @("Resolution", "RefreshRate", "BitDepth", "PositionX", "PositionY", "Primary", "DeviceName", "LastUpdate")
}

# Displays: one request; the elements are kept as an attribute so templates can read the
# layout (a JSON text) from it.
Add "  - resource: $(Q "$EnvironmentUrl/submodels/$($displaysCtl.B64)")"
foreach ($l in (Get-AuthLines 4)) { Add $l }
Add "    scan_interval: $ScanInterval"
Add "    timeout: 10"
Add "    sensor:"
Add "      - name: 'Windows AAS Display State'"
Add "        unique_id: 'windows_aas_display_state'"
Add "        icon: mdi:monitor-multiple"
Add "        value_template: $(Q "{% set raw = (value_json.submodelElements | selectattr('idShort','eq','Layout') | first).value %}{{ ((raw | from_json | selectattr('active') | list | length) if raw else 0) }}")"
Add "        json_attributes:"
Add "          - submodelElements"
Add "      - name: 'Windows AAS Display Status'"
Add "        unique_id: 'windows_aas_display_status'"
Add "        icon: mdi:information-outline"
Add "        value_template: $(Q "{{ ((value_json.submodelElements | selectattr('idShort','eq','Status') | first).value or 'Noch keine Szene gewählt') | truncate(250, true, '') }}")"

# Audio routing: one request; the device lists stay in an attribute for the selects.
if ($hasOutputs -or $hasInputs) {
  Add "  - resource: $(Q "$EnvironmentUrl/submodels/$routingB64")"
  foreach ($l in (Get-AuthLines 4)) { Add $l }
  Add "    scan_interval: $ScanInterval"
  Add "    timeout: 10"
  Add "    sensor:"
  Add "      - name: 'Windows AAS Audio Routing'"
  Add "        unique_id: 'windows_aas_audio_routing'"
  Add "        icon: mdi:speaker-wireless"
  Add "        value_template: $(Q "{{ ((value_json.submodelElements | selectattr('idShort','eq','Status') | first).value or 'Noch nichts umgeschaltet') | truncate(250, true, '') }}")"
  Add "        json_attributes:"
  Add "          - submodelElements"
}

# Driver restart: the PC's answer.
if ($hasDrivers) {
  Add "  - resource: $(Q "$EnvironmentUrl/submodels/$drvB64")"
  foreach ($l in (Get-AuthLines 4)) { Add $l }
  Add "    scan_interval: $ScanInterval"
  Add "    timeout: 10"
  Add "    sensor:"
  Add "      - name: 'Windows AAS Drivers'"
  Add "        unique_id: 'windows_aas_drivers'"
  Add "        icon: mdi:chip"
  Add "        value_template: $(Q "{{ ((value_json.submodelElements | selectattr('idShort','eq','Status') | first).value or 'Noch nichts neu gestartet') | truncate(250, true, '') }}")"
}

# Bluetooth: Status as the state, the device lists stay in an attribute.
if ($hasBt) {
  Add "  - resource: $(Q "$EnvironmentUrl/submodels/$btB64")"
  foreach ($l in (Get-AuthLines 4)) { Add $l }
  Add "    scan_interval: $ScanInterval"
  Add "    timeout: 10"
  Add "    sensor:"
  Add "      - name: 'Windows AAS Bluetooth'"
  Add "        unique_id: 'windows_aas_bluetooth'"
  Add "        icon: mdi:bluetooth"
  Add "        value_template: $(Q "{{ ((value_json.submodelElements | selectattr('idShort','eq','Status') | first).value or 'Noch nichts angefordert') | truncate(250, true, '') }}")"
  Add "        json_attributes:"
  Add "          - submodelElements"
}

# Power control: Status as the state (the elements stay in an attribute), Pending and LastBoot
# as sensors of their own.
if ($hasPower) {
  Add "  - resource: $(Q "$EnvironmentUrl/submodels/$powerB64")"
  foreach ($l in (Get-AuthLines 4)) { Add $l }
  Add "    scan_interval: $ScanInterval"
  Add "    timeout: 10"
  Add "    sensor:"
  Add "      - name: 'Windows AAS Power'"
  Add "        unique_id: 'windows_aas_power'"
  Add "        icon: mdi:power"
  Add "        value_template: $(Q "{{ ((value_json.submodelElements | selectattr('idShort','eq','Status') | first).value or 'Noch nichts angefordert') | truncate(250, true, '') }}")"
  Add "        json_attributes:"
  Add "          - submodelElements"
  Add "      - name: 'Windows AAS Power Pending'"
  Add "        unique_id: 'windows_aas_power_pending'"
  Add "        icon: mdi:timer-sand"
  Add "        value_template: $(Q "{{ (value_json.submodelElements | selectattr('idShort','eq','Pending') | first).value or 'nichts geplant' }}")"
  Add "      - name: 'Windows AAS Power Last Boot'"
  Add "        unique_id: 'windows_aas_power_lastboot'"
  Add "        icon: mdi:clock-start"
  Add "        device_class: timestamp"
  Add "        value_template: $(Q (Elem "LastBoot"))"
}
Add ""

$displayElements = "state_attr('sensor.windows_aas_display_state', 'submodelElements') or []"
$routingElements = "state_attr('sensor.windows_aas_audio_routing', 'submodelElements') or []"

# One scene as a Jinja literal, for recognising which scene the displays show.
function Get-SceneLiteral($scene) {
  $list = @($scene.Def.displays)
  $anyPrimary = [bool]($list | Where-Object { $_.primary })
  $items = for ($i = 0; $i -lt $list.Count; $i++) {
    $d = $list[$i]
    $internal = [string]$d.match -ieq "@internal"
    $primary = if ($anyPrimary) { [bool]$d.primary } else { $i -eq 0 }
    $o = [string]$d.orientation
    $orient = if ($o -like "portrait*") { "'portrait'" } elseif ($o -like "landscape*") { "'landscape'" } else { "none" }
    "{'m': $(J ([string]$d.match).ToLowerInvariant()), 'i': $($internal.ToString().ToLowerInvariant()), 'p': $($primary.ToString().ToLowerInvariant()), 'o': $orient, 'opt': $(([bool]$d.optional).ToString().ToLowerInvariant())}"
  }
  "{'name': $(J $scene.Name), 'd': [" + ($items -join ", ") + "]}"
}

# One Home Assistant action taken from scenes.json, as a flow-style (JSON) YAML item.
function Add-ActionItem($action, [int] $indent) {
  $json = ConvertTo-Json $action -Depth 10 -Compress
  # Windows PowerShell 5.1 escapes these characters, PowerShell 7 does not; keep both the same.
  foreach ($pair in @(@('0027', "'"), @('003c', '<'), @('003e', '>'), @('0026', '&'))) {
    $json = $json.Replace('\u' + $pair[0], $pair[1]).Replace('\u' + $pair[0].ToUpperInvariant(), $pair[1])
  }
  Add "$((' ' * $indent))- $json"
}

# Jinja: true when every required (non-optional) display of the scene is connected (with
# $result 'not ns.ok': true when one is missing).
function Get-PresentTemplate($scene, [string] $result = 'ns.ok') {
  $need = @($scene.Def.displays | Where-Object { -not $_.optional } | ForEach-Object {
    $internal = [string]$_.match -ieq "@internal"
    "{'m': $(J ([string]$_.match).ToLowerInvariant()), 'i': $($internal.ToString().ToLowerInvariant())}"
  })
  @"
{%- set raw = ($displayElements) | selectattr('idShort','eq','Layout') | map(attribute='value') | first | default('') -%}
{%- set all = (raw | from_json) if raw else [] -%}
{%- set need = [$($need -join ', ')] -%}
{%- set ns = namespace(ok=true) -%}
{%- for d in need -%}
  {%- set h = namespace(f=false) -%}
  {%- for x in all -%}
    {%- if ((d.i and x.internal) or (not d.i and (d.m in (x.name | lower) or d.m in (x.hardwareId | lower)))) and (x.resolutions | length) > 0 -%}{%- set h.f = true -%}{%- endif -%}
  {%- endfor -%}
  {%- if not h.f -%}{%- set ns.ok = false -%}{%- endif -%}
{%- endfor -%}
{{ $result }}
"@
}

# One scene as a script: what comes before, the arrangement itself, then audio and what
# comes after. The same script runs from the button and from the selector.
function Add-SceneScript($scene, [int] $index) {
  $slug = Get-SceneSlug $scene.Name $index
  Add "  windows_aas_szene_${slug}:"
  Add "    alias: $(Q "Windows AAS Szene $($scene.Name)")"
  Add "    icon: $($scene.Icon)"
  Add "    mode: restart"
  Add "    sequence:"
  foreach ($act in $scene.Before) { Add-ActionItem $act 6 }
  # A monitor is sometimes not detected after it was switched on: each entry of
  # onMissingDisplay is one more attempt, run only while a required display is missing.
  foreach ($fix in $scene.OnMissing) {
    Add "      - alias: 'Warten, ob alle Bildschirme erkannt werden'"
    Add "        wait_template: |-"
    foreach ($line in ((Get-PresentTemplate $scene) -split "`r?`n")) { if ($line) { Add "          $line" } }
    Add "        timeout: '00:00:30'"
    Add "        continue_on_timeout: true"
    Add "      - alias: 'Nachhelfen, wenn ein Bildschirm fehlt'"
    Add "        if:"
    Add "          - condition: template"
    Add "            value_template: |-"
    foreach ($line in ((Get-PresentTemplate $scene 'not ns.ok') -split "`r?`n")) { if ($line) { Add "              $line" } }
    Add "        then:"
    Add-ActionItem $fix 10
  }
  Add "      - alias: 'Bildschirme der Szene sind angeschlossen'"
  Add "        wait_template: |-"
  foreach ($line in ((Get-PresentTemplate $scene) -split "`r?`n")) { if ($line) { Add "          $line" } }
  Add "        timeout: '00:01:00'"
  Add "        continue_on_timeout: false"
  Add "      - alias: 'Anordnung senden'"
  Add "        action: rest_command.windows_aas_apply_layout"
  Add "        data:"
  Add "          layout: $(Q $scene.Json)"
  Add "      - action: homeassistant.update_entity"
  Add "        target:"
  Add "          entity_id: sensor.windows_aas_display_state"
  # Right after a monitor came back the PC may be busy and refuse the arrangement: send it
  # once more if it was not taken over.
  $taken = "is_state('sensor.windows_aas_display_scene', $(J $scene.Name))"
  Add "      - alias: 'Kurz auf die Anordnung warten'"
  Add "        wait_template: $(Q "{{ $taken }}")"
  Add "        timeout: '00:00:45'"
  Add "        continue_on_timeout: true"
  Add "      - alias: 'Anordnung erneut senden, wenn sie nicht übernommen wurde'"
  Add "        if:"
  Add "          - condition: template"
  Add "            value_template: $(Q "{{ not $taken }}")"
  Add "        then:"
  Add "          - action: rest_command.windows_aas_apply_layout"
  Add "            data:"
  Add "              layout: $(Q $scene.Json)"
  Add "      - alias: 'Warten, bis Windows die Anordnung übernommen hat'"
  Add "        wait_template: $(Q "{{ is_state('sensor.windows_aas_display_scene', $(J $scene.Name)) }}")"
  Add "        timeout: '00:02:00'"
  Add "        continue_on_timeout: false"
  if ($scene.Audio) {
    Add "      - alias: 'Audioausgabe umschalten'"
    Add "        action: rest_command.windows_aas_set_default_output"
    Add "        continue_on_error: true"
    Add "        data:"
    Add "          match: $(Q $scene.Audio)"
  }
  foreach ($act in $scene.After) { Add-ActionItem $act 6 }
}

# Applies one scene: the same call from the button and from the selector.
function Add-ApplyCall($scene, [int] $indent, [int] $index) {
  $pad = " " * $indent
  Add "$pad- action: script.turn_on"
  Add "$pad  target:"
  Add "$pad    entity_id: script.windows_aas_szene_$(Get-SceneSlug $scene.Name $index)"
}

if ($hasPairing) {
  Add "# The PIN of a Bluetooth pairing, typed in the dashboard when the device asks for one."
  Add "input_text:"
  Add "  windows_aas_bluetooth_pin:"
  Add "    name: 'Windows AAS Bluetooth PIN'"
  Add "    icon: mdi:form-textbox-password"
  Add "    max: 16"
  Add "    mode: text"
  Add ""
}

Add "script:"
for ($i = 0; $i -lt $scenes.Count; $i++) { Add-SceneScript $scenes[$i] ($i + 1); Add "" }

$sceneOptions = "[" + (($scenes | ForEach-Object { Q $_.Name }) -join ", ") + "]"

Add "template:"
Add "  - sensor:"
Add "      - name: 'Windows AAS Display Scene'"
Add "        unique_id: 'windows_aas_display_scene'"
Add "        icon: mdi:monitor-multiple"
Add "        availability: $(Q "{{ states('sensor.windows_aas_display_state') not in ['unknown', 'unavailable'] }}")"
$matcher = @"
{%- set els = $displayElements -%}
{%- set raw = els | selectattr('idShort','eq','Layout') | map(attribute='value') | first | default('') -%}
{%- set act = ((raw | from_json) if raw else []) | selectattr('active') | list -%}
{%- set scenes = [
  $(($scenes | ForEach-Object { Get-SceneLiteral $_ }) -join ",`n  ")
] -%}
{%- set ns = namespace(found='') -%}
{%- for sc in scenes -%}
  {%- if not ns.found -%}
    {%- set t = namespace(ok=true, ids=[]) -%}
    {%- for d in sc.d -%}
      {%- set hit = namespace(x=none) -%}
      {%- for x in act -%}
        {%- if (d.i and x.internal) or (not d.i and (d.m in (x.name | lower) or d.m in (x.hardwareId | lower))) -%}{%- set hit.x = x -%}{%- endif -%}
      {%- endfor -%}
      {%- if hit.x is none -%}
        {%- if not d.opt -%}{%- set t.ok = false -%}{%- endif -%}
      {%- else -%}
        {%- set t.ids = t.ids + [hit.x.hardwareId] -%}
        {%- if d.p and not hit.x.primary -%}{%- set t.ok = false -%}{%- endif -%}
        {%- if d.o == 'portrait' and hit.x.rotation not in [90, 270] -%}{%- set t.ok = false -%}{%- endif -%}
        {%- if d.o == 'landscape' and hit.x.rotation not in [0, 180] -%}{%- set t.ok = false -%}{%- endif -%}
      {%- endif -%}
    {%- endfor -%}
    {%- if t.ok and t.ids | length > 0 and (t.ids | unique | list | length) == (act | length) -%}{%- set ns.found = sc.name -%}{%- endif -%}
  {%- endif -%}
{%- endfor -%}
{{ ns.found if ns.found else 'Benutzerdefiniert' }}
"@
Add "        state: |-"
foreach ($line in ($matcher -split "`r?`n")) { Add "          $line" }
Add "  - select:"
Add "      - name: 'Windows AAS Display Scene Set'"
Add "        unique_id: 'windows_aas_display_scene_set'"
Add "        icon: mdi:monitor-multiple"
Add "        options: $(Q "{{ $sceneOptions }}")"
Add "        state: $(Q "{% set a = states('sensor.windows_aas_display_scene') %}{{ a if a in $sceneOptions else none }}")"
Add "        availability: $(Q "{{ states('sensor.windows_aas_display_state') not in ['unknown', 'unavailable'] }}")"
Add "        select_option:"
Add "          - choose:"
for ($i = 0; $i -lt $scenes.Count; $i++) {
  $sc = $scenes[$i]
  Add "              - conditions:"
  Add "                  - condition: template"
  Add "                    value_template: $(Q "{{ option == $(J $sc.Name) }}")"
  Add "                sequence:"
  Add-ApplyCall $sc 18 ($i + 1)
}
Add "  - button:"
for ($i = 0; $i -lt $scenes.Count; $i++) {
  Add "      - name: $(Q "Windows AAS Szene $($scenes[$i].Name)")"
  Add "        unique_id: $(Q "windows_aas_scene_$(Get-SceneSlug $scenes[$i].Name ($i + 1))")"
  Add "        icon: $($scenes[$i].Icon)"
  Add "        press:"
  Add-ApplyCall $scenes[$i] 10 ($i + 1)
}
# Default playback / recording device: a select whose options are the devices the PC
# reports right now (so it follows plugged-in headsets), and whose choice is sent to the
# PC; the PC answers by publishing the new default, which the loop waits for.
function Add-RoutingSelect([string] $list, [string] $command, [string] $label, [string] $slug, [string] $icon) {
  $read = "{%- set raw = ($routingElements) | selectattr('idShort','eq','$list') | map(attribute='value') | first | default('') -%}`n" +
    "{%- set devs = ((raw | from_json) if raw else []) -%}"
  Add "  - select:"
  Add "      - name: $(Q "Windows AAS $label Set")"
  Add "        unique_id: $(Q $slug)"
  Add "        icon: $icon"
  # Show the choice at once; the state follows the PC as soon as the PC reports a result
  # (also when it refused: Status changes, the select shows the real default again).
  Add "        optimistic: true"
  Add "        availability: $(Q "{{ states('sensor.windows_aas_audio_routing') not in ['unknown', 'unavailable'] }}")"
  Add "        options: |-"
  foreach ($line in ("$read`n{{ devs | map(attribute='name') | reject('search', '`"') | list }}" -split "`n")) { Add "          $line" }
  Add "        state: |-"
  foreach ($line in ("$read`n{%- set names = devs | map(attribute='name') | list -%}`n{%- set cur = devs | selectattr('default') | map(attribute='name') | first | default('') -%}`n{{ cur if cur in names else none }}" -split "`n")) { Add "          $line" }
  Add "        select_option:"
  Add "          - action: rest_command.$command"
  Add "            data:"
  Add "              match: '{{ option }}'"
  # No waiting here: a select runs its actions one at a time, so a loop waiting for the PC
  # made the next choice ("Already running") get lost. The sensor is read every
  # $ScanInterval s anyway and the optimistic state shows the choice meanwhile.
}
if ($hasOutputs) { Add-RoutingSelect "Outputs" "windows_aas_set_default_output" "Audio Output" "windows_aas_audio_output_set" "mdi:speaker" }
if ($hasInputs) { Add-RoutingSelect "Inputs" "windows_aas_set_default_input" "Audio Input" "windows_aas_audio_input_set" "mdi:microphone" }

# Volume and mute of the device that is selected right now. One device sensor follows the
# select above (its attributes name the audio submodel of that device), and a number and
# a switch act on it, so the dashboard shows one pair of controls per direction instead of
# a card per device. Devices with the same name (stale submodels of an earlier session) are
# told apart by the most recent LastUpdate. Re-run the generator when devices come or go.
function Get-DeviceMap($devs) {
  $groups = [ordered]@{}
  foreach ($dev in $devs) {
    $n = if ($dev.Values["FriendlyName"]) { [string]$dev.Values["FriendlyName"] } else { [string]$dev.IdShort }
    if (-not $groups.Contains($n)) { $groups[$n] = @() }
    $groups[$n] += , @($dev.Slug, $dev.B64)
  }
  $parts = foreach ($n in $groups.Keys) {
    "$(J $n): [" + (($groups[$n] | ForEach-Object { "[$(J $_[0]), $(J $_[1])]" }) -join ", ") + "]"
  }
  "{" + ($parts -join ", ") + "}"
}

function Add-RoutingDevice([string] $kind, $devs, [string] $select, [string] $iconOn, [string] $iconOff) {
  $lower = $kind.ToLowerInvariant()
  $dev = "sensor.windows_aas_audio_${lower}_device"
  $pick = @(
    "{%- set m = $(Get-DeviceMap $devs) -%}",
    "{%- set c = m.get(states('$select'), []) -%}",
    "{%- set ns = namespace(best=none, t='') -%}",
    "{%- for x in c -%}{%- set t = states('sensor.' ~ x[0] ~ '_lastupdate') -%}{%- if ns.best is none or t > ns.t -%}{%- set ns.best = x -%}{%- set ns.t = t -%}{%- endif -%}{%- endfor -%}")
  $slug = "{% set s = (state_attr('$dev', 'device') or '|').split('|')[0] %}"
  Add "  - sensor:"
  Add "      - name: $(Q "Windows AAS Audio $kind Device")"
  Add "        unique_id: $(Q "windows_aas_audio_${lower}_device")"
  Add "        icon: $iconOn"
  Add "        availability: $(Q "{{ states('$select') not in ['unknown', 'unavailable'] }}")"
  Add "        state: $(Q "{{ states('$select') }}")"
  Add "        attributes:"
  Add "          device: |-"
  foreach ($line in $pick) { Add "            $line" }
  Add "            {{ (ns.best[0] ~ '|' ~ ns.best[1]) if ns.best else none }}"
  Add "  - number:"
  Add "      - name: $(Q "Windows AAS Audio $kind Volume")"
  Add "        unique_id: $(Q "windows_aas_audio_${lower}_volume")"
  Add "        unit_of_measurement: '%'"
  Add "        min: 0"
  Add "        max: 100"
  Add "        step: 1"
  Add "        optimistic: true"
  Add "        icon: mdi:volume-high"
  Add "        availability: $(Q "$slug{{ s != '' and states('sensor.' ~ s ~ '_volume') not in ['unknown', 'unavailable'] }}")"
  Add "        state: $(Q "$slug{{ ((states('sensor.' ~ s ~ '_volume') | float(0)) * 100) | round(0) if s else none }}")"
  Add "        set_value:"
  Add "          - action: rest_command.windows_aas_set"
  Add "            data:"
  Add "              submodel: $(Q "{{ (state_attr('$dev', 'device') or '|').split('|')[1] }}")"
  Add "              path: 'Volume'"
  Add "              value: $(Q "{{ (value | float(0) / 100) | round(4) }}")"
  Add "          - action: homeassistant.update_entity"
  Add "            target:"
  Add "              entity_id: $(Q "{{ 'sensor.' ~ (state_attr('$dev', 'device') or '|').split('|')[0] ~ '_volume' }}")"
  Add "  - switch:"
  Add "      - name: $(Q "Windows AAS Audio $kind Mute")"
  Add "        unique_id: $(Q "windows_aas_audio_${lower}_mute")"
  Add "        optimistic: true"
  Add "        icon: $(Q "$slug{{ '$iconOff' if s != '' and states('sensor.' ~ s ~ '_muted') | lower == 'true' else '$iconOn' }}")"
  Add "        availability: $(Q "$slug{{ s != '' and states('sensor.' ~ s ~ '_muted') not in ['unknown', 'unavailable'] }}")"
  Add "        state: $(Q "$slug{{ s != '' and states('sensor.' ~ s ~ '_muted') | lower == 'true' }}")"
  foreach ($on in @($true, $false)) {
    Add "        turn_$(if ($on) { 'on' } else { 'off' }):"
    Add "          - action: rest_command.windows_aas_set"
    Add "            data:"
    Add "              submodel: $(Q "{{ (state_attr('$dev', 'device') or '|').split('|')[1] }}")"
    Add "              path: 'Muted'"
    Add "              value: '$(if ($on) { 'true' } else { 'false' })'"
    Add "          - action: homeassistant.update_entity"
    Add "            target:"
    Add "              entity_id: $(Q "{{ 'sensor.' ~ (state_attr('$dev', 'device') or '|').split('|')[0] ~ '_muted' }}")"
  }
}
if ($hasOutputs -and $render.Count -gt 0) { Add-RoutingDevice "Output" $render "select.windows_aas_audio_output_set" "mdi:volume-high" "mdi:volume-off" }
if ($hasInputs -and $capture.Count -gt 0) { Add-RoutingDevice "Input" $capture "select.windows_aas_audio_input_set" "mdi:microphone" "mdi:microphone-off" }

# Power control: one button per action (only offered while the PC lists it in Actions) and the
# delay of Shutdown and Restart. The dashboard asks before the harmful ones.
if ($hasPower) {
  $powerEls = "state_attr('sensor.windows_aas_power', 'submodelElements') or []"
  $powerOk = "states('sensor.windows_aas_power') not in ['unknown', 'unavailable']"
  Add "  - button:"
  foreach ($a in $powerActions) {
    Add "      - name: $(Q "Windows AAS Power $($a.Action)")"
    Add "        unique_id: $(Q "windows_aas_power_$($a.Slug)")"
    Add "        icon: $($a.Icon)"
    $quoted = '"' + $a.Action + '"'
    $offered = "{{ '$quoted' in (($powerEls) | selectattr('idShort','eq','Actions') | map(attribute='value') | first | default('')) }}"
    Add "        availability: $(Q $offered)"
    Add "        press:"
    Add "          - action: rest_command.windows_aas_power_action"
    Add "            data:"
    Add "              action: $(Q $a.Action)"
    Add "          - delay: '00:00:03'"
    Add "          - action: homeassistant.update_entity"
    Add "            target:"
    Add "              entity_id:"
    Add "                - sensor.windows_aas_power"
    Add "                - sensor.windows_aas_power_pending"
  }
  Add "  - number:"
  Add "      - name: 'Windows AAS Power Delay'"
  Add "        unique_id: 'windows_aas_power_delay'"
  Add "        unit_of_measurement: 's'"
  Add "        min: 5"
  Add "        max: 3600"
  Add "        step: 5"
  Add "        optimistic: true"
  Add "        icon: mdi:timer-outline"
  Add "        availability: $(Q "{{ $powerOk }}")"
  Add "        state: $(Q "{{ (($powerEls) | selectattr('idShort','eq','DelaySeconds') | map(attribute='value') | first | default(15)) | int(15) }}")"
  Add "        set_value:"
  Add "          - action: rest_command.windows_aas_set"
  Add "            data:"
  Add "              submodel: $(Q $powerB64)"
  Add "              path: 'DelaySeconds'"
  Add "              value: $(Q "{{ value | int(15) }}")"
  Add "          - action: homeassistant.update_entity"
  Add "            target:"
  Add "              entity_id: sensor.windows_aas_power"
}

if ($hasDrivers) {
  Add "  - button:"
  foreach ($s in $driverScopes) {
    Add "      - name: $(Q "Windows AAS Restart $($s.Scope) Drivers")"
    Add "        unique_id: $(Q "windows_aas_restart_$($s.Slug)_drivers")"
    Add "        icon: $($s.Icon)"
    Add "        availability: $(Q "{{ states('sensor.windows_aas_drivers') not in ['unknown', 'unavailable'] }}")"
    Add "        press:"
    Add "          - action: rest_command.windows_aas_restart_drivers"
    Add "            data:"
    Add "              scope: $(Q $s.Scope)"
    Add "          - delay: '00:00:03'"
    Add "          - action: homeassistant.update_entity"
    Add "            target:"
    Add "              entity_id: sensor.windows_aas_drivers"
  }
}

# Bluetooth: pick a paired device (and, after a scan, a found one) in a select; the buttons
# send its address, which is unambiguous. Names that occur twice get their address appended.
if ($hasBt) {
  $btEls = "state_attr('sensor.windows_aas_bluetooth', 'submodelElements') or []"
  $btOk = "states('sensor.windows_aas_bluetooth') not in ['unknown', 'unavailable']"
  function Get-BtRead([string] $list) {
    "{%- set raw = ($btEls) | selectattr('idShort','eq','$list') | map(attribute='value') | first | default('') -%}`n" +
    "{%- set devs = ((raw | from_json) if raw else []) -%}`n" +
    "{%- set ns = namespace(labels=[], addr='') -%}`n" +
    "{%- for d in devs -%}`n" +
    "  {%- set label = d.name ~ ((' [' ~ d.address ~ ']') if (devs | selectattr('name','eq',d.name) | list | length) > 1 else '') -%}`n" +
    "  {%- set ns.labels = ns.labels + [label] -%}`n"
  }
  function Add-BtLines([string] $text, [int] $indent) {
    foreach ($line in ($text -split "`n")) { if ($line -ne "") { Add ((" " * $indent) + $line) } }
  }
  Add "  - select:"
  foreach ($spec in @(@{ Name = "Device"; List = "Devices"; Icon = "mdi:bluetooth-connect" }, @{ Name = "Found"; List = "Found"; Icon = "mdi:bluetooth-audio" })) {
    Add "      - name: $(Q "Windows AAS Bluetooth $($spec.Name) Select")"
    Add "        unique_id: $(Q "windows_aas_bluetooth_$($spec.Name.ToLowerInvariant())_select")"
    Add "        icon: $($spec.Icon)"
    Add "        optimistic: true"
    Add "        availability: $(Q "{{ $btOk }}")"
    Add "        options: |-"
    Add-BtLines ((Get-BtRead $spec.List) + "{%- endfor -%}`n{{ ns.labels }}") 10
    # Choosing only remembers the device; the buttons act on it.
    Add "        select_option:"
    Add "          - delay: '00:00:00'"
  }
  Add "  - sensor:"
  foreach ($spec in @(@{ Name = "Device"; List = "Devices" }, @{ Name = "Found"; List = "Found" })) {
    $sel = "select.windows_aas_bluetooth_$($spec.Name.ToLowerInvariant())_select"
    Add "      - name: $(Q "Windows AAS Bluetooth $($spec.Name) Address")"
    Add "        unique_id: $(Q "windows_aas_bluetooth_$($spec.Name.ToLowerInvariant())_address")"
    Add "        icon: mdi:identifier"
    Add "        state: |-"
    Add-BtLines ((Get-BtRead $spec.List) + "  {%- if states('$sel') == label -%}{%- set ns.addr = d.address -%}{%- endif -%}`n{%- endfor -%}`n{{ ns.addr }}") 10
  }
  Add "      - name: 'Windows AAS Bluetooth Connected'"
  Add "        unique_id: 'windows_aas_bluetooth_connected'"
  Add "        icon: mdi:bluetooth-connect"
  Add "        availability: $(Q "{{ $btOk }}")"
  Add "        state: |-"
  Add-BtLines ("{%- set raw = ($btEls) | selectattr('idShort','eq','Devices') | map(attribute='value') | first | default('') -%}`n" +
    "{%- set names = ((raw | from_json) if raw else []) | selectattr('connected') | map(attribute='name') | list -%}`n" +
    "{{ (names | join(', ') | truncate(250, true, '')) if names else 'keins' }}") 10
  $kindAttr = "state_attr('sensor.windows_aas_bluetooth_pairing', 'kind')"
  if ($hasPairing) {
    # What the device asks while pairing: a code to compare, a PIN to type, or a code to type on the device.
    $promptRaw = "{%- set raw = ($btEls) | selectattr('idShort','eq','PairingPrompt') | map(attribute='value') | first | default('') -%}`n" +
      "{%- set p = (raw | from_json) if raw else none -%}`n"
    Add "      - name: 'Windows AAS Bluetooth Pairing'"
    Add "        unique_id: 'windows_aas_bluetooth_pairing'"
    Add "        icon: mdi:bluetooth-connect"
    Add "        availability: $(Q "{{ $btOk }}")"
    Add "        state: |-"
    Add-BtLines ($promptRaw +
      "{%- if not p -%}keine Anfrage`n" +
      "{%- elif p.kind == 'ConfirmPinMatch' -%}Code vergleichen: {{ p.pin }} ({{ p.device }})`n" +
      "{%- elif p.kind == 'ProvidePin' -%}PIN für {{ p.device }} eingeben`n" +
      "{%- elif p.kind == 'DisplayPin' -%}Am Gerät eintippen: {{ p.pin }} ({{ p.device }})`n" +
      "{%- else -%}{{ p.hint | default('Anfrage') | truncate(200, true, '') }}`n" +
      "{%- endif -%}") 10
    Add "        attributes:"
    Add "          kind: |-"
    Add-BtLines ($promptRaw + "{{ p.kind if p else '' }}") 12
    Add "          device: |-"
    Add-BtLines ($promptRaw + "{{ p.device if p else '' }}") 12
    Add "          pin: |-"
    Add-BtLines ($promptRaw + "{{ p.pin if p else '' }}") 12
  }
  Add "  - button:"
  $btButtons = @(
    @{ Slug = "scan";       Element = "Scan";       Value = "start"; Icon = "mdi:bluetooth-search"; Addr = $null },
    @{ Slug = "connect";    Element = "Connect";    Icon = "mdi:bluetooth-connect"; Addr = "sensor.windows_aas_bluetooth_device_address" },
    @{ Slug = "disconnect"; Element = "Disconnect"; Icon = "mdi:bluetooth-off";     Addr = "sensor.windows_aas_bluetooth_device_address" },
    @{ Slug = "remove";     Element = "Remove";     Icon = "mdi:delete";  Addr = "sensor.windows_aas_bluetooth_device_address" },
    @{ Slug = "pair";       Element = "Pair";       Icon = "mdi:bluetooth-audio";   Addr = "sensor.windows_aas_bluetooth_found_address" })
  if ($hasPairing) {
    $btButtons += @{ Slug = "pair_yes"; Name = "Pair Yes"; Element = "PairingResponse"; Value = "yes"; Icon = "mdi:check"; Addr = $null; Avail = "$kindAttr == 'ConfirmPinMatch'" }
    $btButtons += @{ Slug = "pair_no";  Name = "Pair No";  Element = "PairingResponse"; Value = "no";  Icon = "mdi:close"; Addr = $null; Avail = "$kindAttr in ['ConfirmPinMatch', 'ProvidePin']" }
    $btButtons += @{ Slug = "pair_pin"; Name = "Pair Pin"; Element = "PairingResponse"; ValueExpr ="states('input_text.windows_aas_bluetooth_pin')"; Icon = "mdi:send"; Addr = $null; Avail = "$kindAttr == 'ProvidePin' and states('input_text.windows_aas_bluetooth_pin') not in ['', 'unknown', 'unavailable']" }
  }
  foreach ($b in $btButtons) {
    $btName = if ($b.Name) { $b.Name } else { $b.Element }
    Add "      - name: $(Q "Windows AAS Bluetooth $btName")"
    Add "        unique_id: $(Q "windows_aas_bluetooth_$($b.Slug)")"
    Add "        icon: $($b.Icon)"
    $availParts = @($btOk)
    if ($b.Addr) { $availParts += "states('$($b.Addr)') not in ['', 'unknown', 'unavailable']" }
    if ($b.Avail) { $availParts += $b.Avail }
    $availExpr = $availParts -join " and "
    Add "        availability: $(Q "{{ $availExpr }}")"
    Add "        press:"
    Add "          - action: rest_command.windows_aas_bluetooth_write"
    Add "            data:"
    Add "              element: $(Q $b.Element)"
    if ($b.ValueExpr) { Add "              value: $(Q "{{ $($b.ValueExpr) }}")" }
    elseif ($b.Addr) { Add "              value: $(Q "{{ states('$($b.Addr)') }}")" }
    else { Add "              value: $(Q $b.Value)" }
    Add "          - delay: '00:00:03'"
    Add "          - action: homeassistant.update_entity"
    Add "            target:"
    Add "              entity_id: sensor.windows_aas_bluetooth"
  }
}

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

}

# Layout picture: an SVG of the active displays, drawn from the Layout of the displays
# submodel (position, size and rotation; switched-off displays are left out).
$source = "{%- set els = $displayElements -%}`n" +
  "{%- set raw = els | selectattr('idShort','eq','Layout') | map(attribute='value') | first | default('') -%}`n" +
  "{%- set mons = ((raw | from_json) if raw else []) | selectattr('active') | list -%}"
$count = "{{ (((state_attr('sensor.windows_aas_display_state', 'submodelElements') or []) | selectattr('idShort','eq','Layout') | map(attribute='value') | first | default('[]')) | from_json | selectattr('active') | list | length) }} Bildschirme"
Add "  - sensor:"
Add "      - name: 'Windows AAS Display Layout'"
Add "        unique_id: 'windows_aas_display_layout'"
Add "        state: $(Q $count)"
Add "        icon: mdi:monitor-multiple"
Add "        picture: |-"
$svg = @"
$source
{%- set ns = namespace(x0=0, y0=0, x1=1, y1=1) -%}
{%- for m in mons -%}
  {%- set ns.x0 = [ns.x0, m.x] | min -%}
  {%- set ns.y0 = [ns.y0, m.y] | min -%}
  {%- set ns.x1 = [ns.x1, m.x + m.width] | max -%}
  {%- set ns.y1 = [ns.y1, m.y + m.height] | max -%}
{%- endfor -%}
{%- set sc = [560 / (ns.x1 - ns.x0), 260 / (ns.y1 - ns.y0)] | min -%}
{%- set ox = 20 + (560 - (ns.x1 - ns.x0) * sc) / 2 -%}
{%- set oy = 20 + (260 - (ns.y1 - ns.y0) * sc) / 2 -%}
{%- set svg -%}
<svg xmlns='http://www.w3.org/2000/svg' width='600' height='300' viewBox='0 0 600 300'><rect width='600' height='300' fill='rgb(28,28,28)'/>
{%- for r in mons -%}
  {%- set rx = ox + (r.x - ns.x0) * sc -%}
  {%- set ry = oy + (r.y - ns.y0) * sc -%}
  {%- set rw = r.width * sc -%}
  {%- set rh = r.height * sc -%}
  {%- set label = (r.name | string)[:16] -%}
<rect x='{{ rx | round(1) }}' y='{{ ry | round(1) }}' width='{{ rw | round(1) }}' height='{{ rh | round(1) }}' rx='4' fill='{{ "rgb(54,120,196)" if r.primary else "rgb(40,84,130)" }}' stroke='white' stroke-width='2'/>
<text x='{{ (rx + rw / 2) | round(1) }}' y='{{ (ry + rh / 2) | round(1) }}' fill='white' font-size='{{ 26 if label | length < 4 else 15 }}' font-family='sans-serif' text-anchor='middle'>{{ label }}</text>
<text x='{{ (rx + rw / 2) | round(1) }}' y='{{ (ry + rh / 2 + 20) | round(1) }}' fill='rgb(210,210,210)' font-size='12' font-family='sans-serif' text-anchor='middle'>{{ r.width }}x{{ r.height }}</text>
{%- endfor -%}
</svg>
{%- endset -%}
data:image/svg+xml;charset=utf-8,{{ svg | urlencode }}
"@
foreach ($line in ($svg -split "`r?`n")) { Add "          $line" }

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

# The layout picture. A picture-entity card reports "No image source configured" for the
# sensor's data-URI picture in the frontend, so the image is embedded by a markdown card.
function Add-LayoutCard {
  AddD "      - type: markdown"
  AddD "        content: |"
  AddD "          <img src=""{{ state_attr('sensor.windows_aas_display_layout', 'entity_picture') }}"" style=""width:100%"">"
  AddD ""
  AddD "          {{ states('sensor.windows_aas_display_layout') }}"
}

AddD "# Generated by deploy/homeassistant/New-HomeAssistantConfig.ps1 - do not edit by hand."
AddD "# Put this file in <HA config>/dashboards/ and register it (docs/HOME-ASSISTANT.md)."
AddD "title: Windows"
AddD "views:"

# View 1: switch between display scenes.
AddD "  - title: Szenen"
AddD "    path: szenen"
AddD "    icon: mdi:monitor-multiple"
AddD "    cards:"
AddD "      - type: markdown"
AddD "        title: Bildschirm-Szenen"
AddD "        content: |"
AddD "          Aktive Szene: **{{ states('sensor.windows_aas_display_scene') }}**"
AddD ""
AddD "          {{ states('sensor.windows_aas_display_status') }}"
AddD ""
AddD "          Die Szenen sind in Home Assistant definiert (scenes.json des Generators); der PC"
AddD "          stellt nur die Anordnung auf Monitorebene bereit. Das Umschalten dauert etwa"
AddD "          10–25 Sekunden."
AddD ""
AddD "      - type: grid"
AddD "        columns: $([Math]::Max(1, [Math]::Min(3, $scenes.Count)))"
AddD "        square: false"
AddD "        cards:"
foreach ($i in 0..($scenes.Count - 1)) {
  $entity = "button.windows_aas_szene_$(Get-SceneSlug $scenes[$i].Name ($i + 1))"
  AddD "          - type: button"
  AddD "            entity: $entity"
  AddD "            name: $(Q $scenes[$i].Name)"
  AddD "            icon: $($scenes[$i].Icon)"
  AddD "            show_state: false"
  AddD "            tap_action:"
  AddD "              action: perform-action"
  AddD "              perform_action: button.press"
  AddD "              target:"
  AddD "                entity_id: $entity"
}
if ($WakeOnLanMac) {
  $wol = "button.wake_on_lan_" + ($WakeOnLanMac.ToLowerInvariant() -replace '[:-]', '_')
  AddD ""
  AddD "      - type: button"
  AddD "        entity: $wol"
  AddD "        name: PC starten (Wake-on-LAN)"
  AddD "        icon: mdi:power"
  AddD "        show_state: false"
  AddD "        tap_action:"
  AddD "          action: perform-action"
  AddD "          perform_action: button.press"
  AddD "          target:"
  AddD "            entity_id: $wol"
}
AddD ""
Add-LayoutCard
AddD ""
AddD "      - type: entities"
AddD "        title: Szene wählen"
AddD "        show_header_toggle: false"
AddD "        entities:"
AddD "          - entity: select.windows_aas_display_scene_set"
AddD "            name: Szene"
AddD "          - entity: sensor.windows_aas_display_status"
AddD "            name: Letztes Ergebnis"
AddD ""

# View 2: the displays (video).
AddD "  - title: Bildschirme"
AddD "    path: bildschirme"
AddD "    icon: mdi:monitor-multiple"
AddD "    cards:"
AddD "      - type: markdown"
AddD "        content: |"
AddD "          ## Bildschirme"
AddD "          Einstellungen werden über die AAS an den PC übergeben. Es dauert einige Sekunden,"
AddD "          bis Windows sie übernommen hat; danach zeigt die Karte den tatsächlich gesetzten Wert."
AddD ""
if ($monitors.Count -eq 0) {
  AddD "      - type: markdown"
  AddD "        title: Bildschirme"
  AddD "        content: |"
  AddD "          Der Windows-Dienst meldet derzeit **keine Bildschirme** (ein Dienst hat keinen Desktop)."
  AddD "          Sobald welche in der AAS stehen, Konfiguration neu erzeugen."
} else {
  Add-LayoutCard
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

# Card with the driver restart button of one scope.
function Add-DriverCard([string] $scope) {
  $s = $driverScopes | Where-Object { $_.Scope -eq $scope } | Select-Object -First 1
  $entity = "button.windows_aas_restart_$($s.Slug)_drivers"
  AddD ""
  AddD "      - type: button"
  AddD "        entity: $entity"
  AddD "        name: $(Q $s.Label)"
  AddD "        icon: $($s.Icon)"
  AddD "        show_state: false"
  AddD "        tap_action:"
  AddD "          action: perform-action"
  AddD "          perform_action: button.press"
  AddD "          target:"
  AddD "            entity_id: $entity"
  AddD "          confirmation:"
  AddD "            text: $(Q "$($s.Label)? $($s.Warn)")"
  AddD ""
  AddD "      - type: entities"
  AddD "        show_header_toggle: false"
  AddD "        entities:"
  AddD "          - entity: sensor.windows_aas_drivers"
  AddD "            name: Letzter Neustart"
}
if ($hasDrivers) { Add-DriverCard "Video" }
AddD ""

# View 3: audio. With the routing submodel one card per direction shows the default device
# and the volume and mute of just that device; without it (older service) every device
# keeps its own card.
AddD "  - title: Audio"
AddD "    path: audio"
AddD "    icon: mdi:volume-high"
AddD "    cards:"
function Add-RoutingCard([string] $title, [string] $kind, [string] $selectName, [string] $volumeName) {
  $lower = $kind.ToLowerInvariant()
  AddD "      - type: entities"
  AddD "        title: $title"
  AddD "        show_header_toggle: false"
  AddD "        entities:"
  AddD "          - entity: select.windows_aas_audio_${lower}_set"
  AddD "            name: $selectName"
  AddD "          - entity: number.windows_aas_audio_${lower}_volume"
  AddD "            name: $volumeName"
  AddD "          - entity: switch.windows_aas_audio_${lower}_mute"
  AddD "            name: Stumm"
}
$audioCards = 0
if ($hasOutputs -and $render.Count -gt 0) { Add-RoutingCard "Wiedergabe" "Output" "Ausgabe" "Lautstärke"; $audioCards++ }
elseif ($hasOutputs) { AddD "      - type: entities"; AddD "        title: Wiedergabe"; AddD "        show_header_toggle: false"; AddD "        entities:"; AddD "          - entity: select.windows_aas_audio_output_set"; AddD "            name: Ausgabe"; $audioCards++ }
else { foreach ($dev in $render) { if ($audioCards) { AddD "" }; Add-AudioCard $dev; $audioCards++ } }
if ($hasInputs -and $capture.Count -gt 0) { if ($audioCards) { AddD "" }; Add-RoutingCard "Aufnahme" "Input" "Eingabe" "Lautstärke"; $audioCards++ }
elseif ($hasInputs) { if ($audioCards) { AddD "" }; AddD "      - type: entities"; AddD "        title: Aufnahme"; AddD "        show_header_toggle: false"; AddD "        entities:"; AddD "          - entity: select.windows_aas_audio_input_set"; AddD "            name: Eingabe"; $audioCards++ }
else { foreach ($dev in $capture) { if ($audioCards) { AddD "" }; Add-AudioCard $dev; $audioCards++ } }
if ($hasOutputs -or $hasInputs) {
  AddD ""
  AddD "      - type: entities"
  AddD "        title: Letztes Ergebnis"
  AddD "        show_header_toggle: false"
  AddD "        entities:"
  AddD "          - entity: sensor.windows_aas_audio_routing"
  AddD "            name: PC"
  $audioCards++
}
if ($audioCards -eq 0) {
  AddD "      - type: markdown"
  AddD "        content: 'Keine Audiogeräte gemeldet.'"
}

if ($hasDrivers) { Add-DriverCard "Audio" }

# Bluetooth view (only when the PC publishes the bluetooth submodel).
if ($hasBt) {
  AddD ""
  AddD "  - title: Bluetooth"
  AddD "    path: bluetooth"
  AddD "    icon: mdi:bluetooth"
  AddD "    cards:"
  AddD "      - type: markdown"
  AddD "        title: Geräte"
  AddD "        content: |"
  foreach ($list in @(@{ Name = "Devices"; Empty = "Keine gekoppelten Geräte." }, @{ Name = "Found"; Empty = "" })) {
    if ($list.Name -eq "Found") {
      AddD "          {% set raw = (($btEls) | selectattr('idShort','eq','Found') | map(attribute='value') | first | default('')) %}"
      AddD "          {% set devs = ((raw | from_json) if raw else []) %}"
      AddD "          {% if devs %}"
      AddD "          **Gefunden (noch nicht gekoppelt):** {{ devs | map(attribute='name') | join(', ') }}"
      AddD "          {% endif %}"
    } else {
      AddD "          {% set raw = (($btEls) | selectattr('idShort','eq','Devices') | map(attribute='value') | first | default('')) %}"
      AddD "          {% set devs = ((raw | from_json) if raw else []) %}"
      AddD "          {% if devs %}"
      AddD "          | Gerät | Art | Funk | Status | Zuletzt benutzt |"
      AddD "          |---|---|---|---|---|"
      AddD "          {% for d in devs %}| {{ d.name }} | {{ d.type }} | {{ 'LE' if d.transport == 'le' else 'Classic' }} | {{ 'verbunden' if d.connected else 'getrennt' }} | {{ (d.lastUsed | as_datetime | as_local).strftime('%d.%m. %H:%M') if d.lastUsed else '' }} |"
      AddD "          {% endfor %}"
      AddD "          {% else %}$($list.Empty){% endif %}"
      AddD ""
    }
  }
  AddD ""
  AddD "      - type: entities"
  AddD "        title: Gekoppeltes Gerät"
  AddD "        show_header_toggle: false"
  AddD "        entities:"
  AddD "          - entity: select.windows_aas_bluetooth_device_select"
  AddD "            name: Gerät"
  AddD "      - type: grid"
  AddD "        columns: 3"
  AddD "        square: false"
  AddD "        cards:"
  foreach ($b in @(@("connect", "Verbinden", "mdi:bluetooth-connect", $false), @("disconnect", "Trennen", "mdi:bluetooth-off", $false), @("remove", "Entfernen", "mdi:delete", $true))) {
    $entity = "button.windows_aas_bluetooth_$($b[0])"
    AddD "          - type: button"
    AddD "            entity: $entity"
    AddD "            name: $($b[1])"
    AddD "            icon: $($b[2])"
    AddD "            show_state: false"
    AddD "            tap_action:"
    AddD "              action: perform-action"
    AddD "              perform_action: button.press"
    AddD "              target:"
    AddD "                entity_id: $entity"
    if ($b[3]) {
      AddD "              confirmation:"
      AddD "                text: 'Die Kopplung dieses Geräts wirklich entfernen? Es muss danach neu gekoppelt werden.'"
    }
  }
  AddD ""
  AddD "      - type: entities"
  AddD "        title: Neues Gerät koppeln"
  AddD "        show_header_toggle: false"
  AddD "        entities:"
  AddD "          - entity: button.windows_aas_bluetooth_scan"
  AddD "            name: Geräte suchen"
  AddD "            action_name: Suchen"
  AddD "          - entity: select.windows_aas_bluetooth_found_select"
  AddD "            name: Gefunden"
  AddD "          - entity: button.windows_aas_bluetooth_pair"
  AddD "            name: Ausgewähltes Gerät koppeln"
  AddD "            action_name: Koppeln"
  AddD ""
  if ($hasPairing) {
    # Only while the device asks something (compare a code, type a PIN).
    AddD ""
    AddD "      - type: conditional"
    AddD "        conditions:"
    AddD "          - condition: state"
    AddD "            entity: sensor.windows_aas_bluetooth_pairing"
    AddD "            state_not: keine Anfrage"
    AddD "          - condition: state"
    AddD "            entity: sensor.windows_aas_bluetooth_pairing"
    AddD "            state_not: unavailable"
    AddD "        card:"
    AddD "          type: entities"
    AddD "          title: Das Gerät fragt nach"
    AddD "          show_header_toggle: false"
    AddD "          entities:"
    AddD "            - entity: sensor.windows_aas_bluetooth_pairing"
    AddD "              name: Anfrage"
    AddD "            - entity: button.windows_aas_bluetooth_pair_yes"
    AddD "              name: Der Code stimmt überein"
    AddD "              action_name: Bestätigen"
    AddD "            - entity: input_text.windows_aas_bluetooth_pin"
    AddD "              name: PIN"
    AddD "            - entity: button.windows_aas_bluetooth_pair_pin"
    AddD "              name: PIN senden"
    AddD "              action_name: Senden"
    AddD "            - entity: button.windows_aas_bluetooth_pair_no"
    AddD "              name: Kopplung abbrechen"
    AddD "              action_name: Ablehnen"
  }
  AddD ""
  AddD "      - type: markdown"
  AddD "        content: |"
  AddD "          Das Gerät muss im Kopplungsmodus sein, die Suche dauert etwa 10 s."
  AddD ""
  AddD "          **Ergebnis:** {{ states('sensor.windows_aas_bluetooth') }}"
}

# View 4: power control of the PC (only when the PC publishes the power submodel).
if ($hasPower) {
  AddD ""
  AddD "  - title: PC"
  AddD "    path: pc"
  AddD "    icon: mdi:power"
  AddD "    cards:"
  AddD "      - type: markdown"
  AddD "        content: |"
  AddD "          ## PC"
  AddD "          Herunterfahren und Neustart laufen mit der eingestellten Verzögerung, in der"
  AddD "          *Abbrechen* noch möglich ist. Standby und Ruhezustand sind erst über Wake-on-LAN"
  AddD "          oder die Tastatur wieder zu wecken."
  AddD "          Geplant: **{{ states('sensor.windows_aas_power_pending') }}**"
  AddD ""
  AddD "      - type: grid"
  AddD "        columns: 2"
  AddD "        square: false"
  AddD "        cards:"
  foreach ($a in $powerActions) {
    $entity = "button.windows_aas_power_$($a.Slug)"
    AddD "          - type: button"
    AddD "            entity: $entity"
    AddD "            name: $(Q $a.Label)"
    AddD "            icon: $($a.Icon)"
    AddD "            show_state: false"
    AddD "            tap_action:"
    AddD "              action: perform-action"
    AddD "              perform_action: button.press"
    AddD "              target:"
    AddD "                entity_id: $entity"
    if ($a.Confirm) {
      AddD "              confirmation:"
      AddD "                text: $(Q "$($a.Label)? Der PC führt das nach der Verzögerung aus.")"
    }
  }
  if ($WakeOnLanMac) {
    $wol = "button.wake_on_lan_" + ($WakeOnLanMac.ToLowerInvariant() -replace '[:-]', '_')
    AddD "          - type: button"
    AddD "            entity: $wol"
    AddD "            name: PC starten (Wake-on-LAN)"
    AddD "            icon: mdi:power-plug"
    AddD "            show_state: false"
    AddD "            tap_action:"
    AddD "              action: perform-action"
    AddD "              perform_action: button.press"
    AddD "              target:"
    AddD "                entity_id: $wol"
  }
  AddD ""
  AddD "      - type: entities"
  AddD "        title: Verzögerung und Ergebnis"
  AddD "        show_header_toggle: false"
  AddD "        entities:"
  AddD "          - entity: number.windows_aas_power_delay"
  AddD "            name: Verzögerung (s)"
  AddD "          - entity: sensor.windows_aas_power"
  AddD "            name: Letztes Ergebnis"
  AddD "          - entity: sensor.windows_aas_power_pending"
  AddD "            name: Geplant"
  AddD "          - entity: sensor.windows_aas_power_last_boot"
  AddD "            name: Zuletzt gestartet"
}
$dashboardPath = Join-Path $OutDir "windows_aas_dashboard.yaml"
[IO.File]::WriteAllText($dashboardPath, $d.ToString(), (New-Object Text.UTF8Encoding($false)))

Write-Host "Wrote $packagePath"
Write-Host "Wrote $dashboardPath"
