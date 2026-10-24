# Windows-AAS — Building the package and installing it on a machine

Repeatable runbook for building a self-contained install **bundle** (service MSI +
all bundled plugins + Docker infrastructure) and installing it on a Windows host.
It was written from, and verified by, a real install; the values used on that
machine are recorded in [§9](#9-reference-install-record).

For the general (winget / MSI-only) route see [INSTALL.md](INSTALL.md). This document
is the route to use today: there is no GitHub release yet, so the winget manifest
and the in-app updater have nothing to download.

## 1. What you get

The MSI installs **only the service**. The plugins are *not* part of it — the plugin
host loads them from `%ProgramData%\WindowsAAS\plugins\<plugin-id>\`. The bundle
adds the plugins and the infrastructure so a single script does the whole install.

```
dist/WindowsAAS-<version>/            (also zipped as WindowsAAS-<version>.zip)
├─ WindowsAAS.msi                     service, self-contained win-x64 (no .NET install needed)
├─ plugins/
│  ├─ windows-aas.av/                 audio devices (+ monitors, see §8)
│  └─ windows-aas.automation/         run scripts/apps from the AAS
├─ infra/                             docker compose: BaSyx env + 2 registries + Mosquitto
├─ install.ps1  uninstall.ps1
└─ SHA256SUMS.txt                     verified by install.ps1 before anything is touched
```

Moving parts at runtime:

```
Docker (loopback only)                         Windows host
┌────────────────────────────┐   MQTT          ┌────────────────────────────────┐
│ aas-environment :8081      │◄───────────────►│ WindowsAAS service (LocalSystem)│
│ aas-registry    :8082      │   REST :8081    │  ├─ plugins (AV, Automation)    │
│ submodel-registry :8083    │◄────────────────│  └─ admin UI 127.0.0.1:<port>   │
│ mqtt (Mosquitto) :<port>   │                 └────────────────────────────────┘
└────────────────────────────┘
```

## 2. Prerequisites

| Need | For | Notes |
| --- | --- | --- |
| Windows 10/11 or Server 2019+, x64 | target machine | |
| Administrator rights | install | `install.ps1` refuses to run non-elevated |
| Docker Desktop / Engine, Compose **≥ 2.24** | infrastructure | `docker-compose.local.yml` uses `!override` |
| .NET 10 SDK | **building only** | `global.json` wants 10.0.300+ (`rollForward: latestFeature`); the installed service is self-contained |
| Internet | building, first `docker compose up` | NuGet restore (incl. the WiX SDK), image pulls |

No global `wix` tool is required — the WiX toolset is restored as a NuGet SDK
(`WixToolset.Sdk 5.0.2`).

## 3. Quick path (copy/paste)

PowerShell, from the repository root. Adjust the three port values to your machine
(see [§5](#5-ports-and-conflicts) — check what is free first).

```powershell
# 1. Build the bundle  ->  dist\WindowsAAS-0.1.0\  and  dist\WindowsAAS-0.1.0.zip
./deploy/package/build-package.ps1 -Version 0.1.0

# 2. Start the infrastructure (BEFORE the service; see §6)
cd dist\WindowsAAS-0.1.0\infra
$env:WAAS_MQTT_PORT = "11883"          # host port for MQTT; omit to use 1883
docker compose -p windows-aas -f docker-compose.yml -f docker-compose.local.yml `
  up -d aas-environment aas-registry submodel-registry mqtt
cd ..

# 3. Install (elevated PowerShell — right-click > Run as administrator)
.\install.ps1 -AdminPort 5180 -MqttPort 11883 -MqttPlain
```

`install.ps1` ends with a verification block. A good run prints:

```
Bundle checksums OK.
Plugin installed: windows-aas.automation
Plugin installed: windows-aas.av
Service WindowsAAS : Running (Auto)
Admin UI http://127.0.0.1:5180 : reachable
  ... Connected to MQTT broker localhost:11883 (TLS=false).
  ... Enabled plugin windows-aas.automation v0.1.0.
  ... Enabled plugin windows-aas.av v0.1.0.
  ... Bridge started; listening for AAS writes.
```

Allow **about a minute** after the restart: the AV plugin needs ~25 s to enumerate
devices and the bridge then registers each submodel. The script waits up to two
minutes for the "Bridge started" line and exits non-zero if it does not appear or
reports "Bridge failed".

To install on a *different* machine, copy `dist\WindowsAAS-<version>.zip`, extract
it, and run steps 2–3 there (Docker + admin rights needed; no .NET, no source).

## 4. What each script does

### `deploy/package/build-package.ps1 [-Version 0.1.0] [-Configuration Release]`

1. `deploy/installer/build-msi.ps1` — `dotnet publish` of the service
   (`win-x64`, self-contained) and the WiX build of the MSI.
2. Publishes every project under `src/Plugins/` and files the output under
   `plugins/<id>`, where `<id>` is the `id` in the plugin's `plugin.json`. New
   plugin projects are picked up automatically. `WindowsAas.Abstractions` is
   intentionally absent from the output (`<Private>false</Private>`, the host
   provides it); `.pdb` files are dropped.
3. Copies the compose stack, writes `SHA256SUMS.txt`, zips everything.

### `install.ps1`

| Parameter | Default | Meaning |
| --- | --- | --- |
| `-AdminPort` | 5080 | Admin UI port, bound to `127.0.0.1` only |
| `-MqttHost` | `localhost` | Broker host |
| `-MqttPort` | 8883 | Broker port |
| `-MqttPlain` | TLS on | Disable TLS — only for the local dev broker |
| `-Plugin <id,...>` | all in bundle | Install only these plugins |
| `-SkipPlugins` | off | Service only |
| `-BundleDir` | script folder | Where the MSI / `plugins\` are |

Order of operations (the order matters):

1. Verifies `SHA256SUMS.txt`.
2. Creates `%ProgramData%\WindowsAAS` and restricts it to **SYSTEM + Administrators**
   (the service loads code from `plugins\`; see [STRIDE.md](STRIDE.md)).
3. Mirrors each plugin folder into `plugins\<id>` (keeps an admin-set `.disabled`
   marker), so the very first service start already loads them.
4. Merges `-AdminPort` / `-Mqtt*` into `settings.overrides.json`.
5. Installs the MSI silently (`msiexec /i ... /qn`, log: `%TEMP%\WindowsAAS-msi.log`).
6. Sets the service environment variable `Urls=http://127.0.0.1:<AdminPort>`
   (registry, `HKLM\SYSTEM\CurrentControlSet\Services\WindowsAAS\Environment`) and
   restarts the service.
7. Verifies service state, UI reachability and the service log.

The script is **idempotent**: re-run it with the same arguments to upgrade or to
repair. A rebuilt MSI of the same version replaces the installed one in place
(`MajorUpgrade` with `AllowSameVersionUpgrades`).

Why the admin port is set twice (file *and* service env var): the Settings page
rewrites `settings.overrides.json` from scratch and drops any key it does not
edit, `Urls` included. The env var is what survives that. Verified by deleting
`Urls` from the file and restarting — the service still bound the configured port.

### `uninstall.ps1 [-RemoveData]`

Removes the service via its MSI uninstall entry. `%ProgramData%\WindowsAAS`
(plugins, plugin config, settings) is **kept** unless `-RemoveData` is given.
Docker is separate: `docker compose -p windows-aas down` (add `-v` to drop volumes).

## 5. Ports and conflicts

| Port | Used by | Change with |
| --- | --- | --- |
| 5080 | Admin UI default | `install.ps1 -AdminPort` |
| 1883 | MQTT (plain, dev) | `$env:WAAS_MQTT_PORT` for compose **and** `-MqttPort` for the service |
| 8883 | MQTT TLS (production default of the service) | needs certs, see INSTALL.md |
| 8081 / 8082 / 8083 | BaSyx environment / AAS registry / submodel registry | edit `docker-compose.local.yml` **and** the service's Settings page |
| 8084 | plugin repository server (not started here) | |

Check before installing:

```powershell
Get-NetTCPConnection -State Listen -LocalPort 5080,1883,8081,8082,8083 -ErrorAction SilentlyContinue |
  Select LocalPort, OwningProcess
```

`docker-compose.local.yml` publishes every port on **127.0.0.1 only**. That matters:
the Mosquitto dev listener accepts anonymous clients, and the stock
`docker-compose.yml` would expose it on all interfaces.

## 6. Start-up order and what breaks it

The bridge does, in this order: connect MQTT → load plugins → create the host shell
→ register submodels. There is **no retry**: if the broker or the AAS environment is
not reachable when the service starts, the log says `Bridge failed to start`, the
Plugins page stays empty (or the AAS stays without submodels), and nothing recovers
until the service is restarted.

Consequences:

- Always bring the Docker stack up **before** installing or restarting the service.
- After a reboot the service starts at boot, but Docker Desktop usually only starts
  at user sign-in. Either enable *Start Docker Desktop when you sign in* **and**
  restart the service afterwards (`Restart-Service WindowsAAS`), or run the stack
  on a host where Docker is a boot-time service.
- The BaSyx environment uses an **in-memory** backend (`basyx.backend=InMemory`).
  If its container is recreated, restart the service so it re-registers the
  submodels.

## 7. Operating it

| Task | How |
| --- | --- |
| Open the admin UI | `http://127.0.0.1:<AdminPort>` (Plugins, Logs, Settings, …) |
| Service log file | `C:\Windows\SystemTemp\windows-aas\service-<date>.log` (older Windows: `C:\Windows\Temp\windows-aas\`). Needs an elevated shell. The UI's **Logs** page shows the recent in-memory tail. |
| Restart | `Restart-Service WindowsAAS` (elevated) |
| Change broker / AAS URLs | Settings page; applied after a restart |
| Plugin settings | Plugins page → Configure (secrets are DPAPI-encrypted) |
| Disable a plugin | Plugins page → Disable (creates `.disabled` in its folder) |
| Update a plugin | rebuild the bundle, re-run `install.ps1` (or `-Plugin <id>`) |
| Add a plugin | add a project under `src/Plugins/` with a `plugin.json`, rebuild, re-run `install.ps1` |
| See what the AAS holds | `Invoke-RestMethod http://127.0.0.1:8081/submodels` (BaSyx REST) |
| Upgrade | bump `<Version>` in `Directory.Build.props`, `build-package.ps1 -Version x.y.z`, re-run `install.ps1` |

Data locations: plugins `%ProgramData%\WindowsAAS\plugins`, per-plugin data/config
`%ProgramData%\WindowsAAS\data`, settings `%ProgramData%\WindowsAAS\settings.overrides.json`,
binaries `C:\Program Files\Windows-AAS`.

### Verifying a finished install

```powershell
Get-Service WindowsAAS                                     # Running / Automatic
(Invoke-WebRequest http://127.0.0.1:5180/ -UseBasicParsing).StatusCode   # 200
(Invoke-RestMethod http://127.0.0.1:8081/submodels).result.id            # the plugin submodels
docker ps --filter name=waas-                              # 4 containers, healthy
```

Expected submodels from the two bundled plugins: `urn:windows-aas:automation:info`,
`urn:windows-aas:av:info`, and one `urn:windows-aas:av:audio:<n>` per audio endpoint.

## 8. Known limitations

- **No monitor submodels when run as a service.** The service runs as LocalSystem in
  session 0, which has no interactive desktop; `EnumDisplayDevices` returns nothing,
  so `urn:windows-aas:av:info` reports `MonitorCount = 0` while audio devices work.
  Observed on the reference machine (3 displays in the user session, 0 seen by the
  service). Monitor control would need a helper process in the user session.
- **AAS-side data is volatile** (in-memory BaSyx backend) — see §6.
- **Dev-grade MQTT.** The local stack uses a plain, anonymous broker on loopback.
  For anything beyond a single machine enable TLS and credentials (INSTALL.md).
- **Admin UI is plain HTTP on loopback.** [INSTALL.md](INSTALL.md) mentions an
  `https://127.0.0.1:5443` binding with an installer-provisioned certificate; the
  MSI does not do that today. The default is `http://127.0.0.1:5080`.
- **winget / in-app updates do not work yet:** the winget manifest carries a
  placeholder SHA-256 and no release exists, so the update feed returns 404 (this
  logs `Update check failed` every few hours — harmless). Also, `release.yml`
  uploads `WindowsAAS.msi` while the winget manifest expects `WindowsAAS-<ver>.msi`.
- The plugin repository server (`repository-server`) is not started by the quick
  path; its image is built from the repository sources, so it only runs from a
  checkout (`docker compose ... up -d repository-server`).

## 9. Reference install record

First install, 2026-10-22, Windows 11 Enterprise 10.0.26300, .NET SDK 10.0.401,
Docker Desktop 29.9.1.

- Version `0.1.0`, bundle 48.1 MB, MSI 43.6 MB.
- Ports 5080 (admin UI) and 1883 (MQTT) were already taken by an unrelated app, so:
  `-AdminPort 5180 -MqttPort 11883 -MqttPlain`, `WAAS_MQTT_PORT=11883`.
- Compose project name `windows-aas`; containers `waas-aas-environment`,
  `waas-aas-registry`, `waas-submodel-registry`, `waas-mqtt`.
- Result: service `WindowsAAS` Automatic/LocalSystem, both plugins *Enabled*, 7
  submodels in the AAS, bridge up ≈ 55 s after the restart.

## 10. Troubleshooting

| Symptom | Cause / fix |
| --- | --- |
| `install.ps1`: "Run this script from an elevated…" | Open PowerShell as Administrator |
| `Checksum mismatch` | Bundle was modified/corrupted; rebuild or re-extract |
| `msiexec failed with exit code 1603` | Read `%TEMP%\WindowsAAS-msi.log`; the MSI starts the service and can fail if it does not come up (e.g. the admin port is in use). Check §5 and pass another `-AdminPort` |
| Service stops right after start | Port clash on the admin port; see the service log (§7) |
| Admin UI up but Plugins page empty / log says `Bridge failed to start` | Broker or BaSyx not reachable at start. Start the Docker stack, check `-MqttPort`, `Restart-Service WindowsAAS` |
| Plugins enabled but AAS has no submodels | Bridge still starting (wait ~1 min) or failed — see log. (A 404 on `PUT /submodels/...` was a bug fixed in this change set; see §11) |
| Logs page empty | Was a bug fixed in this change set (§11); the log file is always the ground truth |
| `docker compose` error on `!override` | Update Docker Desktop (Compose ≥ 2.24) |
| MQTT container fails to bind | Host port taken; set `WAAS_MQTT_PORT` and use the same value for `-MqttPort` |
| Plugin shows Faulted | Error text is on the Plugins page and in the log; check `plugin.json` `entryAssembly`/`entryType` and that the folder is complete |

## 11. Repository fixes made while packaging

Building and installing for real exposed defects that blocked a working install.
All are small and covered by tests (46 passing):

| Fix | Why |
| --- | --- |
| `WindowsAas.Installer.wixproj`: opt out of central package management; `Platform=x64`; `SuppressIces=ICE61`; version passed to the package | The MSI could not be built at all (NU1008, duplicate component GUID/short name for the service exe, ICE80 32/64-bit) |
| `Package.wxs`: exclude the service exe from the file glob; `Version` from the build; `AllowSameVersionUpgrades` | Same; and a rebuilt same-version MSI would otherwise install side by side |
| `build-msi.ps1`: pass `Version`, fail on error, take the MSI from `bin\` | Version was hard-coded; errors were ignored |
| `BaSyxAasEnvironmentClient.PutSubmodelAsync`: `POST` when `PUT` returns 404 | BaSyx only replaces existing submodels with PUT; first registration threw and aborted the bridge |
| `AddWindowsAasWebUi`: `TryAddSingleton<LogStore>` | A second `LogStore` shadowed the one the log sink fills, so the Logs page was always empty |
| `.gitignore`: `dist/` | Bundle output |
| New: `deploy/package/*`, `deploy/docker-compose.local.yml` | The bundle, install/uninstall, loopback-only compose override |
