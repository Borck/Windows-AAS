# Windows-AAS in Home Assistant

A Home Assistant (HA) dashboard for the Windows PC, modelled on Windows' *Settings →
System → Display / Sound*:

- **Audio** — its own view: the default playback and recording device (drop-downs) and, for
  the device selected right now, volume and mute.
- **Bluetooth** — the paired devices (connected or not), connect, disconnect and remove a device,
  scan for new ones and pair them; only when the service's Bluetooth plugin is switched on.
- **PC** — power control (shut down, restart, standby, hibernate, lock, sign out, cancel) with a
  confirmation for the harmful ones; only when the service's power plugin is switched on.
- **Szenen** — a view with one button per display scene (for example *Gaming* = only
  the TV, *Work* = three monitors), the layout picture and a scene selector. The scenes
  are defined in Home Assistant, the PC only offers the monitor-level capabilities; see
  [§3](#3-display-scenes).
- **Bildschirme** — per display: resolution, refresh rate and colour depth (drop-downs),
  position, plus a **layout picture** of all displays drawn from their positions and
  resolutions (primary display highlighted).

HA never talks to Windows directly. It reads and writes the submodels in the BaSyx
**AAS environment**; the Windows-AAS service applies writes to the PC and writes the
real value back (see [PACKAGE-INSTALL.md](PACKAGE-INSTALL.md), §6 and §8).

```
HA ──REST──►  BaSyx environment  ◄──REST (read/write, every 5 s)──  Windows-AAS service ──► PC
   ◄──────── reads every 5 s                                   applies, writes real value back
```

## 1. Generate the configuration

The entities depend on the devices the PC reports, so the files are generated from the
AAS. From the repository (PowerShell 5.1 or 7):

```powershell
./deploy/homeassistant/New-HomeAssistantConfig.ps1 `
  -EnvironmentUrl https://basyx.borckla.de -Credential (Get-Credential homeassistant)
```

`-EnvironmentUrl` must be the address **Home Assistant** reaches the environment at.
The environment sits behind Traefik and needs HTTP Basic credentials
([BASYX-SERVER.md](BASYX-SERVER.md)); `-Credential` is only used by the script to read
the device list and is not written to the output. The generated files authenticate
through two entries in Home Assistant's `secrets.yaml`:

```yaml
basyx_user: homeassistant
basyx_password: <the homeassistant password from BASYX-SERVER.md>
```

(`-NoAuth` generates a configuration without authentication, for an unsecured
environment.) Output in `deploy/homeassistant/generated/`:

| File | Goes to | Contains |
| --- | --- | --- |
| `windows_aas.yaml` | `<HA config>/packages/` | `rest_command` (generic write, apply layout, set default audio output), `rest` sensors (one request per device), one `script` per scene, template number/switch/select entities, the scene select and scene buttons, the layout picture sensor |
| `windows_aas_dashboard.yaml` | `<HA config>/dashboards/` | the dashboard: views *Szenen*, *Bildschirme* (video), *Audio* and, with the optional plugins, *Bluetooth* and *PC* |

Re-run it (and copy the files again) whenever audio devices or displays are added or
removed. `-ScanInterval` (default 5 s) sets how often HA reads each device;
`-WakeOnLanMac aa:bb:cc:dd:ee:ff` adds a **PC starten (Wake-on-LAN)** button to the
*Szenen* view. The button entity comes from Home Assistant's own *Wake on LAN*
integration, which you add once (Settings → Devices & services → Add integration →
Wake on LAN, with the same MAC; broadcast address of the LAN, e.g. `192.168.2.255`);
the generator only references `button.wake_on_lan_<mac>`. Use the MAC of the adapter
that has *Wake on Magic Packet* enabled in its driver (and Wake-on-LAN in the BIOS) and
whose cable is plugged in. A USB/dock adapter usually cannot wake a switched-off PC.

`-FromJson <file>` generates from a saved `/submodels` response instead of the network
(`deploy/homeassistant/sample-submodels.json` is such a file, with displays and the
`Displays` submodel; the committed `generated/` files come from it). `-ScenesFile <file>`
selects the scene definitions (default: `scenes.json` next to the script, see §3).

## 2. Install into Home Assistant

1. In `configuration.yaml` (once):

   ```yaml
   homeassistant:
     packages: !include_dir_named packages

   lovelace:
     dashboards:
       windows-aas:
         mode: yaml
         title: Windows
         icon: mdi:microsoft-windows
         show_in_sidebar: true
         filename: dashboards/windows_aas_dashboard.yaml
   ```

   (If you already have `homeassistant:` / `lovelace:` blocks, merge these keys in.)
2. Copy the two generated files to `packages/` and `dashboards/` next to
   `configuration.yaml`.
3. **Check configuration**, then **restart** Home Assistant (Developer tools → YAML).
4. Open **Windows** in the sidebar.

Alternative without YAML mode: create a dashboard in the UI, open its *Raw
configuration editor* and paste the content of `windows_aas_dashboard.yaml`.

The HA host must reach the environment URL (the generated config contains it). The
reference environment is published by Traefik for the internal network only and
requires the Basic credentials above.

## 3. Display scenes

The split is deliberate: **Windows-AAS only offers what the displays can do; Home Assistant
decides what to do with them.** A scene (*Work*, *Gaming*, ...) is a complete arrangement of
the displays (which are on, which is the main display, order, rotation, size). It is defined
in Home Assistant's configuration, and the PC applies it as a whole when it is sent.

**What the PC publishes** — the submodel `urn:windows-aas:av:displays` (`Displays`):

| Element | Meaning |
| --- | --- |
| `Layout` | read: JSON list of all connected displays, also switched-off ones: `name` (EDID), `hardwareId`, `internal` (laptop panel), `active`, `primary`, `x`, `y`, `width`, `height`, `rotation`, and the possible `resolutions` (landscape, largest first) and `refreshRates`; for a display that is off, size and modes are the last seen ones (empty until it was on once) |
| `ApplyLayout` | write: a complete arrangement as JSON (below, at most 16 KiB and 16 displays, each `match` must hit exactly one display); applied atomically, the previous layout is restored if Windows rejects it; reads as an empty text |
| `Status` | result of the last `ApplyLayout` (applied, or why not) |

The single values per display stay in the monitor submodels (`urn:windows-aas:av:monitor:<n>`).
The submodel appears once displays are reachable (a user is signed in and the display helper
runs), about 30 s after that; `Layout` follows changes made on the PC within 30 s. Applying
takes 10–40 s. Details: [PACKAGE-INSTALL.md §13.1](PACKAGE-INSTALL.md).

**What Home Assistant defines** — `deploy/homeassistant/scenes.json`, read by the generator:

```json
{ "scenes": [
  { "name": "Gaming", "displays": [ { "match": "Samsung", "primary": true } ] },
  { "name": "Work", "align": "center", "displays": [
      { "match": "Dell", "primary": true },
      { "match": "Nec", "orientation": "portrait" },
      { "match": "@internal" } ] }
] }
```

*Work*: Dell (main display) left, NEC rotated upright in the middle, the laptop panel on the
right; *Gaming*: only the Samsung TV, every display that is not listed is switched off.

Besides the layout, a scene can run other Home Assistant actions and pick the audio output
(this is what *Gaming* and *Work* in `deploy/homeassistant/scenes.json` do):

| Key | Meaning |
| --- | --- |
| `before` | list of HA actions (the usual action objects, as in a script) run first, for example switching on the monitor power plug or the TV, or sending `KEY_HDMI1` to it |
| `onMissingDisplay` | list of HA actions, one per further attempt, run only while a required display is not detected 30 s after `before` (or after the previous attempt), for example restarting the video driver and then switching the monitor power plug off and on |
| `audioOutput` | text; part of the name of the audio output to make the Windows default after the layout was applied (sent to the `SetDefaultOutput` element, see below) |
| `after` | list of HA actions run last, for example switching the monitor power plug off |

For every scene the generator writes one script, `script.windows_aas_szene_<name>` (mode
`restart`; the buttons and the selector call it). It runs: `before`; waits (at most 1 min) until
all non-optional displays of the scene are detected (the PC reports them in `Layout` with their
resolutions), running the `onMissingDisplay` actions in between if one stays missing; sends
`ApplyLayout`, and once more if the scene is not shown after 45 s; waits (at most 2 min) until
`sensor.windows_aas_display_scene` shows the scene (Windows applies it 10–40 s later); sets the
audio output; runs `after`. If a
display does not show up or the layout is not taken over the script stops with a timeout and
`after` does not run, so the monitor power is never switched off on a failed switch. The audio step
may fail without stopping the script (`continue_on_error`).

In the reference setup: *Gaming* switches the Samsung TV on with a Wake-on-LAN packet to its MAC (only when it
is off; the Samsung integration offers no `turn_on` here, also not for a TV that is off), selects its HDMI 1 input with the
remote key `KEY_HDMI1` (`remote.send_command`; the key has not been tried on this TV yet),
applies the TV-only layout, makes *Samsung* the audio output and then switches the shared
monitor power plug (`switch.stromschalter_monitore`) off. *Work* switches the plug on first, waits 15 s so the monitors can finish starting up (after
the first test the Dell showed a distorted picture, probably because the layout was applied while it was
still bringing up its link; whether the pause cures it is not yet checked),
applies the three-monitor layout and makes *KT USB* the audio output. The existing automation
*Monitore steuern* only follows the laptop's LAN link and does not conflict with this.

**Audio output (`SetDefaultOutput`)** — the submodel `urn:windows-aas:av:audiorouting` has
`Outputs` (read: JSON list of the playback devices with `name`, `id`, `default`, `state`),
`SetDefaultOutput` (write: text), `Status` and `LastUpdate`. The generated
`rest_command.windows_aas_set_default_output` writes the match text (a JSON string) to
`SetDefaultOutput`; the PC makes the single active output whose name contains the text the Windows
default. If the text matches no output or several, the PC refuses; the script reports the audio step
as failed and carries on (`continue_on_error`). The Samsung TV's audio output only exists while
the TV is the active display. Note that a write can be rejected without `Status` showing it (see
§5).

**Choosing the default audio device by hand** — the *Audio* view has one card per direction.
*Wiedergabe* holds `select.windows_aas_audio_output_set` (the default playback device),
`number.windows_aas_audio_output_volume` and `switch.windows_aas_audio_output_mute`; *Aufnahme* the same
for recording (`…_input_…`). The select's options are the devices the PC reports right now
(read from `Outputs` / `Inputs`, so a headset that is plugged in appears by itself) and its state is the
current default. Choosing a device sends its full name to `SetDefaultOutput` / `SetDefaultInput`
(a `"` in a name is not supported and the device is left out). The select is optimistic: it shows the
choice at once and follows the PC as soon as the PC reports a result, so a refused switch shows the
real default again. The PC only sees the write on its next poll of the AAS (up to 5 s, and it applies
a changed value once it has seen it on two polls in a row), so the switch itself takes about 10 s or
longer. The PC's answer is `sensor.windows_aas_audio_routing` (state = `Status`, shared by both
directions; the device lists are in its attribute `submodelElements`).

Volume and mute act on the device that is selected: `sensor.windows_aas_audio_output_device` /
`…_input_device` follow the select and name that device's audio submodel, and the number and the
switch write to it (`rest_command.windows_aas_set`, as the per-device `…_volume_set` / `…_mute`
entities still do; those stay available for automations). Devices that appear later need a
regenerated package (the device list is fixed at generation); devices with the same name, such
as stale submodels of earlier sessions, are told apart by the most recent `LastUpdate`.

**Audio input** needs the PC to publish `Inputs` (JSON list like `Outputs`) and `SetDefaultInput`
(write: text, same rules as `SetDefaultOutput`) in `urn:windows-aas:av:audiorouting`; the service does so
from commit `7bc1102` of the display branch on (installed 11 Dec). With an older service the generator
leaves the input select out and keeps the per-device cards.
**Driver restart** — when the AV plugin publishes `urn:windows-aas:av:drivers` (element `Restart`,
text `Video`, `Audio` or `All`), the generator adds `button.windows_aas_restart_video_drivers` (card on
the *Bildschirme* view) and `button.windows_aas_restart_audio_drivers` (card on the *Audio* view), both
with a confirmation, and `sensor.windows_aas_drivers` (the PC's answer). A video restart blanks the
screens for a moment, an audio restart interrupts the sound. The feature is still being built into the
service; without the submodel the generator leaves the buttons out.
**Bluetooth** — the *Bluetooth* view is generated when the PC publishes `urn:windows-aas:bluetooth`
(plugin `windows-aas.bluetooth`, [PACKAGE-INSTALL.md](PACKAGE-INSTALL.md) §15). Like the power plugin it is
**off after the first installation**; switch it on in the service's admin UI and run the generator again.
The view shows a table of the paired devices (`Devices`: name, type, connected, last used) and the
devices the last scan found. `select.windows_aas_bluetooth_device_select` chooses a paired device (a name
that occurs twice gets its address appended), and the buttons *Verbinden*, *Trennen* and *Entfernen*
(`button.windows_aas_bluetooth_connect`, `…_disconnect`, `…_remove`; removing asks first and cancels the
pairing for good) send its **address** to the PC. To add a device put it in pairing mode, press *Suchen*
(`…_scan`, about 10 s, the service answers in `Found`), choose it in `select.…_found_select` and press
*Koppeln* (`…_pair`). Pairing happens in the service, without a Windows dialog. When the device asks
something, the view shows a card *Das Gerät fragt nach* (`sensor.windows_aas_bluetooth_pairing`, from the
plugin's `PairingPrompt`): *Code stimmt überein* (`…_pair_yes`) when the device shows the same number,
or the PIN typed into `input_text.windows_aas_bluetooth_pin` and sent with *PIN senden* (`…_pair_pin`);
*Ablehnen* (`…_pair_no`) cancels. All three write `PairingResponse`. Without an answer the pairing is
cancelled after about a minute and `sensor.windows_aas_bluetooth` (the PC's answer) says so. Paired
devices include Bluetooth LE ones (mouse, keyboard, controller; column *Funk*). *Trennen* on an LE
device switches its Windows device node off and on again: the connection ends, the pairing stays, and a
switched-on device usually reconnects by itself. A scan can make a connected headset stutter for a moment. A connected
headset or speaker shows up in the audio selects after a few seconds. The service takes a command about
a second after HA writes it and reports success once the list shows the change (up to 10 s), so the
buttons refresh the sensor after 3 s and the normal polling does the rest.
**Power control** — the *PC* view and the entities behind it are generated when the PC publishes
`urn:windows-aas:power` (plugin `windows-aas.power`, see [PACKAGE-INSTALL.md](PACKAGE-INSTALL.md) §14).
The plugin is **off after the first installation**: switch it on in the service's admin UI
(Plugins → windows-aas.power → Enable), then run the generator again. It creates
`button.windows_aas_power_<action>` for Shutdown, Restart, Sleep, Hibernate, Lock, SignOut and Cancel
(a button is only available while the PC lists the action in `Actions`, so Hibernate disappears when
Windows has it switched off, and the plugin's *Allowed actions* setting limits the list further),
`number.windows_aas_power_delay` (seconds before Shutdown and Restart, 5 to 3600),
`sensor.windows_aas_power` (the PC's answer, e.g. "Restart in 15 s"), `…_pending` (what is scheduled)
and `…_last_boot`. The dashboard asks for confirmation before every action except Lock and
Cancel. The PC takes the command about a second after HA writes it; Shutdown and Restart then wait for
the delay, during which *Abbrechen* stops them. Standby and Hibernate start after 3 s. Whoever may
write to the AAS may switch the PC off, so protect the AAS server's access as you would the PC itself; the
service logs every request at warning level. Wake-on-LAN (`-WakeOnLanMac`) is offered as a button on the
same view to start the PC again.
Per display: `match` (part of the monitor name or hardware id, case-insensitive, or
`@internal` for the laptop panel), `primary`, `orientation` (`landscape`, `portrait`,
`landscape-flipped`, `portrait-flipped`), `resolution` (`2560x1440`, as listed in `resolutions`, i.e. landscape; the PC turns it to fit the orientation), `refreshRate`, `x` / `y`
and `optional` (skip it when it is not connected instead of failing). Displays are placed left
to right in the order listed; per scene `align` (`top`, `center`, `bottom`) aligns displays of
different heights. Each scene object, minus its `name`, `icon`, `before`, `after`, `onMissingDisplay` and `audioOutput`, is what the
scene script sends as `ApplyLayout`.

In Home Assistant:

- **Szenen** view (first tab): one button per scene, the layout picture of the active
  displays, the last result and a selector (`select.windows_aas_display_scene_set`). The
  buttons are `button.windows_aas_szene_<name>`, so they can also be used in automations
  (for example *Gaming* when the console turns on).
- `sensor.windows_aas_display_scene` shows which scene the displays are in right now, worked
  out from the `Layout` (*Benutzerdefiniert* when it matches none), so it also follows changes
  made on the PC.
- **After editing `scenes.json` re-run the generator** and copy the files again.

Switching takes the same 10–25 s as the other settings, and the screens flicker while Windows
rearranges them.

## 4. Using it

- Moving a slider or flipping a switch sends the new value to the AAS immediately; the
  PC applies it after **10–25 s** and the card then shows the value Windows actually
  has (a rejected or snapped value is written back, so the control may jump).
- Changes made on the PC (volume keys, …) show up within the scan interval.
- The resolution / refresh rate / colour depth lists contain the current value plus
  common ones. Windows only accepts modes the display supports; anything else is
  rejected and the control returns to the real value.

## 5. What was verified, and what was not

Verified:

- The generated files pass Home Assistant's own `check_config` (container
  `ghcr.io/home-assistant/home-assistant:stable`, 2026-10-24) — and a deliberately
  broken file is rejected, so the check is meaningful.
- All templates render in HA's template engine against the real server data: sensor
  values, slider/switch/select state, the PATCH URL and body for a write
  (`…/submodels/<id>/submodel-elements/Volume/$value`, body `"0.3"`), and the layout
  picture (3 displays, geometry matches the Windows layout).
- The scene entities, in HA's template engine against `sample-submodels.json`: the active
  scene is recognised from the layout (*Work* for Dell + upright NEC + laptop panel, *Gaming*
  for the TV alone) and falls back to *Benutzerdefiniert* when the NEC is not rotated, another
  display is on, the main display differs, or nothing is on; the selector options and state;
  the layout picture (a rotated display is drawn at its rotated size, switched-off displays
  are left out); and the body a button sends to `ApplyLayout` (a JSON text that decodes back
  to the scene).
- The write format is the one the Windows-AAS round trip was tested with on the server
  (a value set in the AAS was applied on the PC, 22 s later).

**Deployed and checked on the real Home Assistant** (Container install, 2026.11): the
package was generated against the live environment (5 playback/capture devices each, 3
monitors, 2 scenes) and placed in `packages/`, the dashboard was created as a normal
(storage) dashboard. After a restart the audio and monitor entities show the live values,
the layout picture shows the three active displays and the active scene is recognised as
*Work*. Template entities came up as `unknown` after the restart and filled after a
*template reload* (`template.reload`).

The scene scripts (`before` / `after` / `audioOutput`, §3) were added the same way (the new
`rest_command` and the two scripts are loaded by `rest_command.reload`, `script.reload` and
`template.reload`, no restart needed), pass `check_config`, and the entities
`script.windows_aas_szene_gaming` / `_work` exist. The scenes were **not run** with the new
scripts: switching them changes the real monitors, the TV and the audio output.

**Scene switching tested (2026-11-26, Windows-AAS build with the plugin logging fix):** *Gaming*
from *Work*: the TV was woken by Wake-on-LAN, `KEY_HDMI1` sent, the layout applied by the PC about 25 s
after the button, the monitor power plug switched off. *Work* from *Gaming*: plug on, three displays
on after about 30 s, default audio output *Kopfhörer (KT USB Audio)* set. The audio step of *Gaming*
did not switch: the PC had no active output whose name contains *Samsung* (the TV's HDMI audio
endpoint did not show up), the script continued and finished.

**Known limitation:** `Status` of the `Displays` submodel stays empty on the installed bundle,
also when the PC rejects a layout, so it is not a reliable result. The write path itself works:
a deliberately invalid `ApplyLayout` (`{"displays":[]}`) was answered with HTTP 204 and the
service log showed the expected rejection. The scene scripts therefore do not use `Status`; they
wait for the layout to show up in `Layout` (`sensor.windows_aas_display_scene`) and time out
otherwise. An earlier *Gaming* press (before the scripts) changed nothing on the PC and the
cause is not known; whether *Gaming* works end to end with the scripts is not yet checked.

Card types are the standard `button`, `grid`, `markdown` and `entities`. The layout picture
is embedded by a `markdown` card (`<img src="...entity_picture...">`): a `picture-entity`
card showed *No image source configured* for the sensor's data-URI picture.

## 6. Limitations

- **No displays appear yet.** The service runs as LocalSystem in session 0, which has
  no desktop, so the AV plugin reports `MonitorCount = 0` (audio works). The display
  section is generated and tested with real display data from an interactive session
  (`sample-submodels.json`), but it stays empty until displays are visible to the
  service — this needs a helper process in the user session
  ([PACKAGE-INSTALL.md](PACKAGE-INSTALL.md), §8). The plugin now also publishes
  `PositionX`, `PositionY` and `Primary` for the layout (they appear with the next
  plugin install, once displays are visible).
- **Layouts are changed through scenes only.** Moving a single display, enabling/disabling
  one or choosing the primary display happens by defining a scene (`ApplyLayout`); the
  per-display cards stay read-only for position and `Enabled`.
- **The default output is set by scenes only.** Windows' "choose where to play sound" is sent to
  `urn:windows-aas:av:audiorouting` by the scene scripts (§3); there is no selector for it on
  the dashboard. Volume and mute are per device.
- **Entities are per generated device.** Plugging in a new audio device needs the
  generator to be re-run.
