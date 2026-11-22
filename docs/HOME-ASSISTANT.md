# Windows-AAS in Home Assistant

A Home Assistant (HA) dashboard for the Windows PC, modelled on Windows' *Settings →
System → Display / Sound*:

- **Audioausgabe / Audioeingabe** — per device: volume slider, mute switch, state,
  format, last update.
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
| `windows_aas.yaml` | `<HA config>/packages/` | `rest_command` (one generic write), `rest` sensors (one request per device), template number/switch/select entities, the layout picture sensor |
| `windows_aas_dashboard.yaml` | `<HA config>/dashboards/` | the dashboard |

Re-run it (and copy the files again) whenever audio devices or displays are added or
removed. `-ScanInterval` (default 5 s) sets how often HA reads each device;
`-FromJson <file>` generates from a saved `/submodels` response instead of the network
(`deploy/homeassistant/sample-submodels.json` is such a file, with three displays).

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

## 3. Using it

- Moving a slider or flipping a switch sends the new value to the AAS immediately; the
  PC applies it after **10–25 s** and the card then shows the value Windows actually
  has (a rejected or snapped value is written back, so the control may jump).
- Changes made on the PC (volume keys, …) show up within the scan interval.
- The resolution / refresh rate / colour depth lists contain the current value plus
  common ones. Windows only accepts modes the display supports; anything else is
  rejected and the control returns to the real value.

## 4. What was verified, and what was not

Verified:

- The generated files pass Home Assistant's own `check_config` (container
  `ghcr.io/home-assistant/home-assistant:stable`, 2026-10-24) — and a deliberately
  broken file is rejected, so the check is meaningful.
- All templates render in HA's template engine against the real server data: sensor
  values, slider/switch/select state, the PATCH URL and body for a write
  (`…/submodels/<id>/submodel-elements/Volume/$value`, body `"0.3"`), and the layout
  picture (3 displays, geometry matches the Windows layout).
- The write format is the one the Windows-AAS round trip was tested with on the server
  (a value set in the AAS was applied on the PC, 22 s later).

**Not verified:** the dashboard in a running Home Assistant (it was not reachable
— the `home-assistant` MCP connection is rejected with HTTP 401, and credentials in the
chat are not used). Card types are the standard `markdown`, `entities` and
`picture-entity`.

## 5. Limitations

- **No displays appear yet.** The service runs as LocalSystem in session 0, which has
  no desktop, so the AV plugin reports `MonitorCount = 0` (audio works). The display
  section is generated and tested with real display data from an interactive session
  (`sample-submodels.json`), but it stays empty until displays are visible to the
  service — this needs a helper process in the user session
  ([PACKAGE-INSTALL.md](PACKAGE-INSTALL.md), §8). The plugin now also publishes
  `PositionX`, `PositionY` and `Primary` for the layout (they appear with the next
  plugin install, once displays are visible).
- **The layout is read-only.** Rearranging displays, enabling/disabling one or choosing
  the primary display is not supported by the plugin (`Enabled` is read-only).
- **No default-device switch.** Windows' "choose where to play sound" is not exposed;
  you can set volume and mute per device.
- **Entities are per generated device.** Plugging in a new audio device needs the
  generator to be re-run.
