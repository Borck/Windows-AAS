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

**Using a BaSyx environment on another server** (the intended production setup):
skip step 2 (no local Docker needed) and point the service at that environment:

```powershell
$pw = Read-Host "BaSyX API password" -AsSecureString
.\install.ps1 -AdminPort 5180 -AasEnvironmentUrl https://basyx.borckla.de `
  -AasUsername windows-aas -AasPassword $pw -NoMqtt
```

The service talks **only to the environment**: it writes the host AAS, the
submodels and their values there and reads changes made in the AAS back from there
(polling, no MQTT broker needed). The environment registers everything in the
registries itself. This is how the reference machine is installed (§9). The
environment is published and secured through Traefik, see
[BASYX-SERVER.md](BASYX-SERVER.md); how to set up BaSyx itself:
[§12](#12-setting-up-the-basyx-environment-basyx-starter-kit).

`-AasUsername`/`-AasPassword` are only needed when the environment requires HTTP
Basic authentication (it does behind Traefik). The password is stored encrypted
(DPAPI, machine scope) in `settings.overrides.json`; it can also be changed on the
admin UI's Settings page. Without these parameters the stored credentials stay as
they are.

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
| `-AasEnvironmentUrl` | `http://localhost:8081` | BaSyx `aas-environment` the service reads/writes (the only BaSyx endpoint it uses) |
| `-AasUsername`, `-AasPassword` | none | HTTP Basic credentials for the environment (password as `SecureString`, stored DPAPI-encrypted) |
| `-NoMqtt` | MQTT on | Use no broker at all; changes made in the AAS are read back from the environment every 5 s |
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
6. Sets crash recovery on the service (`sc failure`: restart after 5 s, 5 s, 30 s;
   counter reset after 24 h). The MSI installs it Automatic / LocalSystem but with
   no recovery actions, and a reinstall resets them, so this runs every time.
7. Sets the service environment variable `Urls=http://127.0.0.1:<AdminPort>`
   (registry, `HKLM\SYSTEM\CurrentControlSet\Services\WindowsAAS\Environment`) and
   restarts the service.
8. Verifies service state, UI reachability and that the bridge reports
   "Bridge started" in the service log.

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

## 6. Behaviour at boot and when the backend is away

The service is installed **Automatic / LocalSystem**, so it starts with Windows,
before anyone signs in, and is restarted by the Service Control Manager if the
process dies (§4, step 6).

The bridge then does, in this order: connect MQTT → load plugins → create the host
shell → write the submodels. At boot the broker and the AAS environment are often
not reachable yet (Docker Desktop, or the server, comes up later). So:

- **Start-up is retried** with back-off (5 s, 10 s, … max 60 s) until it succeeds;
  each failed attempt logs `Bridge failed to start; retrying in …`. Plugins are
  loaded as soon as MQTT is reachable.
- **A supervision loop** (every 30 s) reconnects MQTT after a dropped connection
  and, if the environment no longer knows the host shell (e.g. an in-memory
  environment was restarted), writes the shell and submodels again.

Proven on this machine: 2026-10-24 reboot (before this change: `Bridge failed to
start`, never recovered) and a reproduction with the real service — broker stopped,
service restarted, broker started 20 s later → connected, plugins loaded, "Bridge
started" 55 s after the restart, submodels and timestamps rewritten.

What still needs care:

- The **environment must keep its data** (persistent backend) if you do not want
  submodel values to start from the plugin's initial values after a server restart.
  The local dev stack uses `basyx.backend=InMemory`. The supervision loop only
  checks that the host shell exists; it does not compare submodel contents.
- If the environment is wiped but its registries are not, creating the shell
  fails with HTTP 500 (the registry answers 409 "already exists" to the
  environment's own registration). Remove the stale descriptors on the server
  (or reset registries and environment together).
- Docker Desktop on this machine starts at user sign-in, not at boot. With the
  local stack the AAS side therefore only comes up after the first sign-in; the
  service waits and connects then. A server-side stack avoids this.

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
| See what the AAS holds | `Invoke-RestMethod http://<environment>/submodels` (BaSyx REST) |
| Check freshness | every submodel has a `LastUpdate` property (`xs:dateTime`, UTC, e.g. `2026-10-24T10:56:21Z`). The service writes it when it registers the submodel and again whenever it writes a value into it; a plugin must not define an element with that name. |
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
- **The local dev stack is volatile** (in-memory BaSyx backend) — see §6. Use a
  persistent backend on the server (§12).
- **The registry URLs in Settings are informational.** The service does not call the
  registries; the environment registers shells and submodels itself (registry
  integration must be enabled there, §12).
- **Two ways for AAS → Windows changes.** With MQTT on, they arrive on
  `{prefix}/{submodel}/{path}/set` and the broker must be reachable from the Windows
  host and the environment. With MQTT off (`-NoMqtt`, Settings → *Use MQTT*), the
  service polls the writable elements of every submodel in the environment
  (`Aas:PollIntervalSeconds`, default 5; not editable in the UI). A changed value is
  applied once it has been seen on two consecutive polls, so expect **10–25 s** from
  editing in the AAS until Windows has it (measured: 22 s for an audio level). If
  the plugin rejects the value, the AAS is set back to what Windows really has;
  if the plugin snaps to a nearby value, that actual value is written back.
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
- Switched on 2026-10-24 to the BaSyx environment on the server **192.168.2.3**:
  `-AdminPort 5180 -AasEnvironmentUrl http://192.168.2.3:8281 -NoMqtt`. Verified there:
  shell `urn:windows-aas:host` with 7 submodel references, 7 submodels (each with
  `LastUpdate`), registered in the AAS and submodel registry by the environment;
  the existing demo AAS `Werkzeugmaschine` untouched. Round trip checked by changing a
  microphone level (`urn:windows-aas:av:audio:4`/`Volume`) in the server AAS —
  Windows applied it ("Applied … from the AAS" in the log) — and restoring it.
- Since 2026-11-22 the environment is no longer reached on a raw port but through
  Traefik: `-AasEnvironmentUrl https://basyx.borckla.de -AasUsername windows-aas
  -AasPassword <secure string> -NoMqtt` (everything else unchanged). Setup and
  security model: [BASYX-SERVER.md](BASYX-SERVER.md).
- The local dev stack (`infra/`, §3 step 2) is only a development fallback; the
  containers started during the first install were removed again
  (`docker compose -p windows-aas down -v`).

**Reference server stack** (Portainer stack `automation-basyx-aas` on 192.168.2.3,
Java images `2.0.0-SNAPSHOT`). No service publishes a host port any more; all of it
is reached through Traefik on `https://basyx.borckla.de` (internal network only):

| Service | Image | Path on `basyx.borckla.de` |
| --- | --- | --- |
| AAS environment | `eclipsebasyx/aas-environment` | `/shells`, `/submodels`, `/concept-descriptions`, `/serialization`, `/upload` |
| AAS registry | `eclipsebasyx/aas-registry-log-mongodb` | `/shell-descriptors` |
| Submodel registry | `eclipsebasyx/submodel-registry-log-mongodb` | `/submodel-descriptors` |
| AAS discovery | `eclipsebasyx/aas-discovery` | `/lookup` |
| Web UI | `eclipsebasyx/aas-gui` | `/` |
| Dashboard API | `aaronzi/basyx-dashboard-api` | `/api` |
| MongoDB, Mosquitto, InfluxDB, Telegraf | `mongodb-without-avx`, `eclipse-mosquitto:2.0.15`, `influxdb:2`, `telegraf` | none (internal) |

Windows-AAS needs only the environment (`https://basyx.borckla.de`, with Basic
credentials). Its Mosquitto is internal and not needed (`-NoMqtt`, §12.3).

## 10. Troubleshooting

| Symptom | Cause / fix |
| --- | --- |
| `install.ps1`: "Run this script from an elevated…" | Open PowerShell as Administrator |
| `Checksum mismatch` | Bundle was modified/corrupted; rebuild or re-extract |
| `msiexec failed with exit code 1603` | Read `%TEMP%\WindowsAAS-msi.log`; the MSI starts the service and can fail if it does not come up (e.g. the admin port is in use). Check §5 and pass another `-AdminPort` |
| Service stops right after start | Port clash on the admin port; see the service log (§7) |
| Log shows `401` / `Unauthorized` from the environment | Wrong or missing `-AasUsername`/`-AasPassword`; set them again with `install.ps1` or on the Settings page, then restart the service |
| Log shows `Bridge failed to start; retrying in …` | Broker or environment not reachable (yet). It retries by itself; if it never stops, check `-MqttHost/-MqttPort`, `-AasEnvironmentUrl`, firewall |
| Plugins enabled but AAS has no submodels | Bridge still starting (wait ~1 min) or retrying — see log |
| Creating the shell fails with HTTP 500 | Stale registry descriptor, see §6 |
| Logs page empty | Was a bug fixed in this change set (§11); the log file is always the ground truth |
| `docker compose` error on `!override` | Update Docker Desktop (Compose ≥ 2.24) |
| MQTT container fails to bind | Host port taken; set `WAAS_MQTT_PORT` and use the same value for `-MqttPort` |
| Plugin shows Faulted | Error text is on the Plugins page and in the log; check `plugin.json` `entryAssembly`/`entryType` and that the folder is complete |

## 11. Repository fixes made while packaging

Building and installing for real exposed defects that blocked a working install.
All are small and covered by tests (66 passing):

| Fix | Why |
| --- | --- |
| `WindowsAas.Installer.wixproj`: opt out of central package management; `Platform=x64`; `SuppressIces=ICE61`; version passed to the package | The MSI could not be built at all (NU1008, duplicate component GUID/short name for the service exe, ICE80 32/64-bit) |
| `Package.wxs`: exclude the service exe from the file glob; `Version` from the build; `AllowSameVersionUpgrades` | Same; and a rebuilt same-version MSI would otherwise install side by side |
| `build-msi.ps1`: pass `Version`, fail on error, take the MSI from `bin\` | Version was hard-coded; errors were ignored |
| `BaSyxAasEnvironmentClient.PutSubmodelAsync`: `POST` when `PUT` returns 404 | BaSyx only replaces existing submodels with PUT; first registration threw and aborted the bridge |
| `AddWindowsAasWebUi`: `TryAddSingleton<LogStore>` | A second `LogStore` shadowed the one the log sink fills, so the Logs page was always empty |
| `BridgeOrchestrator`: retry start-up with back-off, then supervise (MQTT reconnect + re-write when the shell is gone) | After a reboot the broker/environment are not up yet; the bridge failed once and never recovered |
| `BaSyxAasEnvironmentClient`: check the shell before creating it, reference each submodel from the shell, `LastUpdate` timestamp on registration and on every value write | Shell had no submodel references; no freshness information in the AAS |
| `Mqtt:Enabled` + `DisabledMqttBus` + Settings switch; `BridgeOrchestrator` polls writable elements (`GetPropertyValuesAsync`, `ElementValueCache`) when MQTT is off | The server's broker is not reachable; with the old code the bridge could not even start without MQTT |
| `.gitignore`: `dist/` | Bundle output |
| New: `deploy/package/*`, `deploy/docker-compose.local.yml` | The bundle, install/uninstall, loopback-only compose override |

## 12. Setting up the BaSyx environment (BaSyx Starter Kit)

Windows-AAS needs one thing from BaSyx: a reachable **AAS environment** (AAS v3 REST
API) that has **registry and discovery integration switched on**, so that it
registers the host AAS and the submodels in the registries on its own. The
[BaSyx Starter Kit](https://basyx.org/get-started/introduction) generates such a
setup from a web wizard.

### 12.1 Generate and start it (on the server)

Prerequisite: Docker with Compose on the server ([install guide](https://docs.docker.com/get-docker/)).

1. Open <https://basyx.org/get-started/introduction> and press **Let's start**. The
   wizard walks through these pages; the values that matter for Windows-AAS:

   | Wizard page | Set this |
   | --- | --- |
   | **Application** | *Host or IP* = the address under which the **Windows host and your browser** reach the server (not `localhost`). *Registry Integration* and *Discovery Integration*: **on** — this is what makes the environment register the AAS for you. |
   | **BaSyx Runtime** | Verification `permissive` is enough to start. **CORS:** the preset only fits the local example; restrict it to your UI's origin before exposing the server. |
   | **Persistence** | Use the database container and **set a real password**; keep its volume, otherwise AAS data is lost with the container. |
   | **AAS User Interface** | Optional web viewer/editor; enable editing only if you need it. |
   | **Container Config** | Pick ports and container names that are **unique on that server**. Note the **AAS Environment** port — it is the one Windows-AAS needs. |
   | **Additional Services** | Only if you want extras (e.g. a dashboard). A broker is needed for the control path, see 12.3. |

2. **Download BaSyx Setup**, unzip it on the server, and start it:

   ```bash
   docker compose up -d
   docker compose ps          # wait until all services are running/healthy
   ```

### 12.2 Check it, then connect Windows-AAS

From the Windows host (replace host and port with the wizard's values):

```powershell
Invoke-RestMethod http://<server>:<env-port>/shells            # empty list, HTTP 200
Invoke-RestMethod http://<server>:<registry-port>/shell-descriptors   # also answers
```

Connect the service either at install time or later on the **Settings** page
(*AAS environment URL*, applied after a service restart):

```powershell
.\install.ps1 -AasEnvironmentUrl http://<server>:<env-port> -MqttHost <broker-host> -MqttPort 1883 -MqttPlain
```

Then verify, all from the Windows host:

```powershell
(Invoke-RestMethod http://<server>:<env-port>/submodels).result.id                 # the plugin submodels
(Invoke-RestMethod http://<server>:<env-port>/shells).result.id                    # urn:windows-aas:host
(Invoke-RestMethod http://<server>:<registry-port>/shell-descriptors).result.id    # registered by the environment
```

### 12.3 Things to know

- **Which BaSyx variant.** The Starter Kit's current wizard describes a *BaSyx Go*
  setup with PostgreSQL. This repository's `docker-compose.yml` and the reference
  server in §9 use the *BaSyx Java* images (`eclipsebasyx/aas-environment`,
  `…-registry-log-mongodb`, MongoDB). Windows-AAS only uses standard AAS v3 REST
  calls (`/shells`, `/shells/{id}/submodel-refs`, `/submodels`,
  `/submodels/{id}/submodel-elements/{path}/$value`), but it has **only been tested
  against the Java environment** (`2.0.0-milestone-05`). With a Go setup, run the
  checks in 12.2 and watch the first start in the service log.
- **MQTT is optional.** Values flow Windows → AAS over REST either way. Changes made
  in the AAS reach Windows by polling the environment (`-NoMqtt`, no broker needed —
  what the reference server uses, since its Mosquitto is internal only) or, with MQTT
  on, instantly over a broker that both the Windows host and the environment can
  reach. For the latter publish the broker port, and enable credentials/TLS before
  leaving the plain dev listener on (INSTALL.md).
- **Security.** The generated environment has no authentication by default. Keep it
  on a trusted network, or put it behind a reverse proxy with authentication.
- **Details the wizard does not state** (image tags, default ports, file names) are
  in the downloaded zip — read its `docker-compose.yml` before you change anything.
