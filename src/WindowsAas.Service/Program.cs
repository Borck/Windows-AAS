using System.Globalization;
using System.Runtime.Versioning;
using Serilog;
using WindowsAas.Aas;
using WindowsAas.Mqtt;
using WindowsAas.PluginHost;
using WindowsAas.Repository.Client;
using WindowsAas.Security;
using WindowsAas.Service;
using WindowsAas.Service.Bridge;
using WindowsAas.Service.Logging;
using WindowsAas.Updater;
using WindowsAas.Web;
using WindowsAas.Web.Components;
using WindowsAas.Web.Logging;
using WindowsAas.Web.Settings;

var builder = WebApplication.CreateBuilder(args);

// Run as a Windows Service when hosted by the SCM (no-op when run interactively).
builder.Host.UseWindowsService(o => o.ServiceName = "WindowsAAS");

// Admin-editable settings live in a writable overrides file layered over the
// read-only appsettings.json in Program Files. Saved from the UI's Settings page;
// reloadOnChange lets the Serilog level apply without a restart.
var settingsOverridesPath = builder.Configuration["SettingsOverridesPath"] ?? Path.Combine(
  Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
  "WindowsAAS", "settings.overrides.json");
builder.Configuration.AddJsonFile(settingsOverridesPath, optional: true, reloadOnChange: true);

// Admin UI must only be reachable from the local machine (REQUIREMENTS.md). The
// bind addresses come from the "Urls" setting and default to localhost-only. The
// installer provisions a certificate and adds the https://127.0.0.1 binding.
builder.WebHost.UseUrls(
  (builder.Configuration["Urls"] ?? "http://127.0.0.1:5080")
  .Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries));

// LogStore feeds the in-app log viewer; also write a rolling file for support.
var logStore = new LogStore();
builder.Services.AddSingleton(logStore);
builder.Host.UseSerilog((context, services, configuration) => configuration
  .ReadFrom.Configuration(context.Configuration)
  .Enrich.FromLogContext()
  .WriteTo.File(
    Path.Combine(Path.GetTempPath(), "windows-aas", "service-.log"),
    rollingInterval: RollingInterval.Day,
    formatProvider: CultureInfo.InvariantCulture)
  .WriteTo.Sink(new LogStoreSink(logStore)));

// Options bound from configuration. The MQTT password is stored DPAPI-protected
// in the overrides file and decrypted here before anything consumes it.
builder.Services.AddOptions<AasOptions>()
  .Bind(builder.Configuration.GetSection(AasOptions.SectionName))
  .PostConfigure<ISecretProtector>((o, protector) =>
  {
    if (o.Password is { } password)
    {
      o.Password = ProtectedValue.Unprotect(protector, password);
    }
  });
builder.Services.AddOptions<MqttOptions>()
  .Bind(builder.Configuration.GetSection(MqttOptions.SectionName))
  .PostConfigure<ISecretProtector>((o, protector) =>
  {
    if (o.Password is { } password)
    {
      o.Password = ProtectedValue.Unprotect(protector, password);
    }
  });
builder.Services.Configure<PluginHostOptions>(builder.Configuration.GetSection(PluginHostOptions.SectionName));
builder.Services.Configure<RepositoryOptions>(builder.Configuration.GetSection(RepositoryOptions.SectionName));
builder.Services.Configure<UpdaterOptions>(builder.Configuration.GetSection(UpdaterOptions.SectionName));
builder.Services.PostConfigure<UpdaterOptions>(o =>
  o.CurrentVersion = typeof(Program).Assembly.GetName().Version?.ToString(3) ?? o.CurrentVersion);

// Secret protection: DPAPI on Windows, throwing stub elsewhere (dev builds).
RegisterSecretProtector(builder.Services);

// AAS environment client.
builder.Services.AddHttpClient<IAasEnvironmentClient, BaSyxAasEnvironmentClient>();

// MQTT + topic conventions.
if (builder.Configuration.GetValue("Mqtt:Enabled", true))
{
  builder.Services.AddSingleton<IMqttBus, MqttBus>();
}
else
{
  builder.Services.AddSingleton<IMqttBus, DisabledMqttBus>();
}
builder.Services.AddSingleton(sp =>
{
  var prefix = sp.GetRequiredService<Microsoft.Extensions.Options.IOptions<MqttOptions>>().Value.TopicPrefix;
  return new MqttTopics(prefix);
});

// Plugin host + the value reporter that bridges plugin output to MQTT/AAS.
builder.Services.AddSingleton<PluginConfigStore>();
builder.Services.AddSingleton<IPluginHost, PluginHost>();
builder.Services.AddSingleton<ElementValueCache>();
builder.Services.AddSingleton<IPluginValueReporter, ValueReporter>();

// Backing store for the admin UI's Settings page (writes the overrides file).
builder.Services.AddSingleton(sp => new ServiceSettingsStore(
  settingsOverridesPath,
  sp.GetRequiredService<ISecretProtector>(),
  sp.GetRequiredService<Microsoft.Extensions.Options.IOptions<AasOptions>>(),
  sp.GetRequiredService<Microsoft.Extensions.Options.IOptions<MqttOptions>>(),
  sp.GetRequiredService<Microsoft.Extensions.Options.IOptions<UpdaterOptions>>(),
  sp.GetRequiredService<IConfiguration>()));

// Online plugin repository: signature verifier built from trusted publisher keys.
builder.Services.AddSingleton<IPackageVerifier>(sp =>
{
  var keys = sp.GetRequiredService<Microsoft.Extensions.Options.IOptions<RepositoryOptions>>()
    .Value.TrustedPublisherKeys;
  return new RsaPackageVerifier(keys);
});
builder.Services.AddHttpClient<IPluginRepositoryClient, HttpPluginRepositoryClient>();

// Self-update: feed checker, verification, installer and background poller.
builder.Services.AddSingleton<UpdateState>();
builder.Services.AddHttpClient<IUpdateChecker, GitHubUpdateChecker>();
builder.Services.AddHttpClient<UpdateOrchestrator>();
builder.Services.AddSingleton<IAuthenticodeValidator, WindowsAuthenticodeValidator>();
builder.Services.AddSingleton<IUpdateInstaller, MsiUpdateInstaller>();
builder.Services.AddHostedService<UpdateBackgroundService>();

// Bridge orchestration runs as a background service.
builder.Services.AddHostedService<BridgeOrchestrator>();

// Admin web UI (MudBlazor + interactive server components).
builder.Services.AddWindowsAasWebUi();

var app = builder.Build();

// MapStaticAssets (not UseStaticFiles) is required on .NET 10 to serve the
// Blazor framework script (_framework/blazor.web.js); without it the admin UI
// renders but is never interactive (dotnet/aspnetcore#64381).
app.MapStaticAssets();
app.UseAntiforgery();
app.MapRazorComponents<App>().AddInteractiveServerRenderMode();

app.Run();

[SupportedOSPlatform("windows")]
static void RegisterWindowsProtector(IServiceCollection services) =>
  services.AddSingleton<ISecretProtector, DpapiSecretProtector>();

static void RegisterSecretProtector(IServiceCollection services)
{
  if (OperatingSystem.IsWindows())
  {
    RegisterWindowsProtector(services);
  }
  else
  {
    // Non-Windows dev builds: secret protection is a Windows-only feature.
    services.AddSingleton<ISecretProtector, PassthroughSecretProtector>();
  }
}
