# Verify Windows-AAS locally (Linux dev)

Build/launch/drive recipe for exercising the service + admin UI end-to-end
without Windows or Docker.

## Build & test

```bash
dotnet build Windows-AAS.slnx -p:EnableWindowsTargeting=true
dotnet test tests/WindowsAas.Tests/WindowsAas.Tests.csproj
```

## Launch the service with an isolated sandbox

The plugin host and settings store default to `%ProgramData%`; point them at a
temp dir. The bridge needs a reachable MQTT broker **before** it initializes the
plugin host — without one the Plugins page stays empty. mosquitto works
(`apt-get install mosquitto`; run with `listener 1883 127.0.0.1` +
`allow_anonymous true`); the aedes npm broker did NOT complete MQTT connects here.

```bash
export ASPNETCORE_ENVIRONMENT=Development
export PluginHost__PluginsDirectory=$SANDBOX/plugins \
       PluginHost__DataDirectory=$SANDBOX/data \
       SettingsOverridesPath=$SANDBOX/settings.overrides.json \
       Mqtt__Port=1883 Mqtt__UseTls=false
dotnet run --project src/WindowsAas.Service   # admin UI on http://127.0.0.1:5080
```

Install a plugin for dev by copying its build output + `plugin.json` into
`$SANDBOX/plugins/<plugin-id>/`. The AV plugin only loads on Windows; give it a
`.disabled` marker file to show it in the UI without loading the assembly.
Serilog logs land in `$TMPDIR/windows-aas/service-<date>.log`.

## Drive the UI

Blazor Server: a click only registers once the SignalR circuit (`/_blazor`
websocket) is up — retry clicks until the expected element appears, don't rely
on `networkidle`. Playwright + `/opt/pw-browsers/chromium` works headless.

## Gotchas

- `_framework/blazor.web.js` is only in the static-assets manifest because
  `WindowsAas.Service.csproj` sets `RequiresAspNetWebAssets=true` (no `.razor`
  files live in the app project) and `Program.cs` uses `MapStaticAssets()`.
  If the UI renders but nothing is clickable, check that script loads (200).
- `pkill -f <pattern>` matches your own compound shell command — kill via
  pidfiles instead.
- The bridge logs "Bridge failed to start" when the BaSyx AAS REST API (8081)
  is missing; that happens *after* plugin init and the UI still works.
