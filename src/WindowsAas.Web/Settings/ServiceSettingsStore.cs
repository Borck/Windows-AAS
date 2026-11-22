using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Options;
using WindowsAas.Aas;
using WindowsAas.Mqtt;
using WindowsAas.Security;
using WindowsAas.Updater;

namespace WindowsAas.Web.Settings;

/// <summary>
/// Editable subset of the core service configuration shown on the Settings page.
/// The MQTT password is write-only: <see cref="MqttPassword"/> stays empty on load
/// and <see cref="MqttPasswordIsSet"/> tells the UI a password is stored.
/// </summary>
public sealed class ServiceSettingsModel
{
  public static readonly IReadOnlyList<string> LogLevels =
    ["Verbose", "Debug", "Information", "Warning", "Error"];

  // AAS environment + registries.
  public string EnvironmentUrl { get; set; } = string.Empty;

  public string AasUsername { get; set; } = string.Empty;

  public string AasPassword { get; set; } = string.Empty;

  public bool AasPasswordIsSet { get; set; }

  public string AasRegistryUrl { get; set; } = string.Empty;

  public string SubmodelRegistryUrl { get; set; } = string.Empty;

  public string HostShellId { get; set; } = string.Empty;

  public string HostShellIdShort { get; set; } = string.Empty;

  // MQTT broker.
  public bool MqttEnabled { get; set; } = true;

  public string MqttHost { get; set; } = string.Empty;

  public int MqttPort { get; set; } = 8883;

  public bool MqttUseTls { get; set; } = true;

  public string MqttUsername { get; set; } = string.Empty;

  public string MqttPassword { get; set; } = string.Empty;

  public bool MqttPasswordIsSet { get; set; }

  public string MqttTopicPrefix { get; set; } = string.Empty;

  // Updates.
  public UpdateChannel UpdateChannel { get; set; } = UpdateChannel.Manual;

  public int UpdateCheckIntervalHours { get; set; } = 6;

  public bool PreferWinget { get; set; } = true;

  // Logging.
  public string LogLevel { get; set; } = "Information";
}

/// <summary>
/// Backing store for the admin UI's Settings page. Loads the effective values from
/// the bound options and persists admin edits to the writable overrides file that
/// <c>Program.cs</c> layers over <c>appsettings.json</c>. Everything except the log
/// level takes effect after a service restart (options are bound once at startup).
/// </summary>
public sealed class ServiceSettingsStore(
  string overridesPath,
  ISecretProtector secrets,
  IOptions<AasOptions> aasOptions,
  IOptions<MqttOptions> mqttOptions,
  IOptions<UpdaterOptions> updaterOptions,
  IConfiguration configuration)
{
  private static readonly JsonSerializerOptions Json = new() { WriteIndented = true };

  public ServiceSettingsModel Load()
  {
    var aas = aasOptions.Value;
    var mqtt = mqttOptions.Value;
    var updater = updaterOptions.Value;
    return new ServiceSettingsModel
    {
      EnvironmentUrl = aas.EnvironmentUrl,
      AasUsername = aas.Username ?? string.Empty,
      AasPasswordIsSet = !string.IsNullOrEmpty(aas.Password),
      AasRegistryUrl = aas.AasRegistryUrl,
      SubmodelRegistryUrl = aas.SubmodelRegistryUrl,
      HostShellId = aas.HostShellId,
      HostShellIdShort = aas.HostShellIdShort,
      MqttEnabled = mqtt.Enabled,
      MqttHost = mqtt.Host,
      MqttPort = mqtt.Port,
      MqttUseTls = mqtt.UseTls,
      MqttUsername = mqtt.Username ?? string.Empty,
      MqttPasswordIsSet = !string.IsNullOrEmpty(mqtt.Password),
      MqttTopicPrefix = mqtt.TopicPrefix,
      UpdateChannel = updater.Channel,
      UpdateCheckIntervalHours = Math.Max(1, (int)updater.CheckInterval.TotalHours),
      PreferWinget = updater.PreferWinget,
      LogLevel = configuration["Serilog:MinimumLevel:Default"] ?? "Information",
    };
  }

  public async Task SaveAsync(ServiceSettingsModel model, CancellationToken ct = default)
  {
    ArgumentNullException.ThrowIfNull(model);
    Validate(model);

    var root = new JsonObject
    {
      ["Aas"] = new JsonObject
      {
        ["EnvironmentUrl"] = model.EnvironmentUrl,
        ["AasRegistryUrl"] = model.AasRegistryUrl,
        ["SubmodelRegistryUrl"] = model.SubmodelRegistryUrl,
        ["HostShellId"] = model.HostShellId,
        ["HostShellIdShort"] = model.HostShellIdShort,
      },
      ["Mqtt"] = new JsonObject
      {
        ["Enabled"] = model.MqttEnabled,
        ["Host"] = model.MqttHost,
        ["Port"] = model.MqttPort,
        ["UseTls"] = model.MqttUseTls,
        ["TopicPrefix"] = model.MqttTopicPrefix,
      },
      ["Updater"] = new JsonObject
      {
        ["Channel"] = model.UpdateChannel.ToString(),
        ["CheckInterval"] = TimeSpan.FromHours(model.UpdateCheckIntervalHours).ToString("c", CultureInfo.InvariantCulture),
        ["PreferWinget"] = model.PreferWinget,
      },
      ["Serilog"] = new JsonObject
      {
        ["MinimumLevel"] = new JsonObject { ["Default"] = model.LogLevel },
      },
    };

    if (!string.IsNullOrEmpty(model.MqttUsername))
    {
      root["Mqtt"]!["Username"] = model.MqttUsername;
    }

    // Empty password field means "keep the stored one"; carry the existing
    // ciphertext forward so a save never silently drops credentials.
    var password = string.IsNullOrEmpty(model.MqttPassword)
      ? ReadStoredPassword("Mqtt")
      : ProtectedValue.Protect(secrets, model.MqttPassword);
    if (password is not null)
    {
      root["Mqtt"]!["Password"] = password;
    }

    // AAS environment credentials (HTTP Basic). An empty user name removes them.
    if (!string.IsNullOrEmpty(model.AasUsername))
    {
      root["Aas"]!["Username"] = model.AasUsername;
      var aasPassword = string.IsNullOrEmpty(model.AasPassword)
        ? ReadStoredPassword("Aas")
        : ProtectedValue.Protect(secrets, model.AasPassword);
      if (aasPassword is not null)
      {
        root["Aas"]!["Password"] = aasPassword;
      }
    }

    Directory.CreateDirectory(Path.GetDirectoryName(overridesPath)!);
    var tempPath = overridesPath + ".tmp";
    await File.WriteAllTextAsync(tempPath, root.ToJsonString(Json), ct);
    File.Move(tempPath, overridesPath, overwrite: true);
  }

  private static void Validate(ServiceSettingsModel model)
  {
    RequireHttpUrl(model.EnvironmentUrl, "AAS environment URL");
    RequireHttpUrl(model.AasRegistryUrl, "AAS registry URL");
    RequireHttpUrl(model.SubmodelRegistryUrl, "Submodel registry URL");
    Require(model.HostShellId, "Host shell id");
    Require(model.HostShellIdShort, "Host shell idShort");
    Require(model.MqttHost, "MQTT host");
    Require(model.MqttTopicPrefix, "MQTT topic prefix");

    if (model.MqttPort is < 1 or > 65535)
    {
      throw new ArgumentException("MQTT port must be between 1 and 65535.");
    }

    if (model.UpdateCheckIntervalHours < 1)
    {
      throw new ArgumentException("Update check interval must be at least 1 hour.");
    }

    if (!ServiceSettingsModel.LogLevels.Contains(model.LogLevel, StringComparer.Ordinal))
    {
      throw new ArgumentException(
        $"Log level must be one of: {string.Join(", ", ServiceSettingsModel.LogLevels)}.");
    }
  }

  private static void Require(string value, string label)
  {
    if (string.IsNullOrWhiteSpace(value))
    {
      throw new ArgumentException($"{label} is required.");
    }
  }

  private static void RequireHttpUrl(string value, string label)
  {
    if (!Uri.TryCreate(value, UriKind.Absolute, out var uri) ||
        (uri.Scheme != Uri.UriSchemeHttp && uri.Scheme != Uri.UriSchemeHttps))
    {
      throw new ArgumentException($"{label} must be an absolute http(s) URL.");
    }
  }

  private string? ReadStoredPassword(string section)
  {
    if (!File.Exists(overridesPath))
    {
      return null;
    }

    var existing = JsonNode.Parse(File.ReadAllText(overridesPath));
    return existing?[section]?["Password"]?.GetValue<string>();
  }
}
