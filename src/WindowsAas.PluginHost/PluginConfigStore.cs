using System.Globalization;
using System.Text.Json;
using Microsoft.Extensions.Options;
using WindowsAas.Abstractions.Plugins;
using WindowsAas.Security;

namespace WindowsAas.PluginHost;

/// <summary>
/// A configuration value as presented to the admin UI. Secrets are never sent to
/// the browser: <see cref="Value"/> is empty for a stored secret and
/// <see cref="IsSet"/> tells the UI that one exists.
/// </summary>
public readonly record struct PluginConfigValue(string Value, bool IsSet);

/// <summary>
/// Reads and writes the per-plugin <c>config.json</c> in the plugin's data
/// directory. Values are validated against the plugin's declared
/// <see cref="PluginSettingDescriptor"/>s; secrets are stored protected (see
/// <see cref="ProtectedValue"/>) and only decrypted when handed to the plugin.
/// </summary>
public sealed class PluginConfigStore(IOptions<PluginHostOptions> options, ISecretProtector secrets)
{
  public const string FileName = "config.json";

  private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web) { WriteIndented = true };

  private readonly PluginHostOptions _options = options.Value;

  /// <summary>
  /// Loads the values handed to the plugin on initialization: secrets decrypted,
  /// declared defaults filled in for keys the admin has not set.
  /// </summary>
  public IReadOnlyDictionary<string, string> LoadDecrypted(
    string pluginId, IReadOnlyList<PluginSettingDescriptor> settings)
  {
    var values = ReadFile(pluginId);
    foreach (var key in values.Keys.ToList())
    {
      values[key] = ProtectedValue.Unprotect(secrets, values[key]);
    }

    foreach (var setting in settings)
    {
      if (setting.DefaultValue is { } defaultValue && !values.ContainsKey(setting.Key))
      {
        values[setting.Key] = defaultValue;
      }
    }

    return values;
  }

  /// <summary>
  /// Loads the values for display in the admin UI. Secret values are masked
  /// (empty, with <see cref="PluginConfigValue.IsSet"/> = true when one is stored).
  /// </summary>
  public IReadOnlyDictionary<string, PluginConfigValue> LoadForEditing(
    string pluginId, IReadOnlyList<PluginSettingDescriptor> settings)
  {
    var stored = ReadFile(pluginId);
    var result = new Dictionary<string, PluginConfigValue>(StringComparer.Ordinal);
    foreach (var setting in settings)
    {
      var isSet = stored.TryGetValue(setting.Key, out var value);
      result[setting.Key] = setting.Type == PluginSettingType.Secret
        ? new PluginConfigValue(string.Empty, isSet)
        : new PluginConfigValue(isSet ? value! : setting.DefaultValue ?? string.Empty, isSet);
    }

    return result;
  }

  /// <summary>
  /// Validates <paramref name="values"/> against the descriptors and writes
  /// <c>config.json</c>. Empty values are dropped (the default applies again); an
  /// empty secret keeps the currently stored ciphertext.
  /// </summary>
  public async Task SaveAsync(
    string pluginId,
    IReadOnlyList<PluginSettingDescriptor> settings,
    IReadOnlyDictionary<string, string> values,
    CancellationToken ct = default)
  {
    var descriptors = settings.ToDictionary(s => s.Key, StringComparer.Ordinal);
    foreach (var key in values.Keys)
    {
      if (!descriptors.ContainsKey(key))
      {
        throw new ArgumentException($"'{key}' is not a declared setting of plugin '{pluginId}'.");
      }
    }

    var stored = ReadFile(pluginId);
    var result = new Dictionary<string, string>(StringComparer.Ordinal);
    foreach (var setting in settings)
    {
      values.TryGetValue(setting.Key, out var value);
      if (string.IsNullOrEmpty(value))
      {
        // An empty secret means "keep the current one"; other empty values fall
        // back to the declared default on load.
        if (setting.Type == PluginSettingType.Secret && stored.TryGetValue(setting.Key, out var existing))
        {
          result[setting.Key] = existing;
        }
        else if (setting.Required && setting.DefaultValue is null)
        {
          throw new ArgumentException($"'{setting.Label}' is required.");
        }

        continue;
      }

      Validate(setting, value);
      result[setting.Key] = setting.Type == PluginSettingType.Secret
        ? ProtectedValue.Protect(secrets, value)
        : value;
    }

    var path = ConfigPath(pluginId);
    Directory.CreateDirectory(Path.GetDirectoryName(path)!);
    var tempPath = path + ".tmp";
    await File.WriteAllTextAsync(tempPath, JsonSerializer.Serialize(result, Json), ct);
    File.Move(tempPath, path, overwrite: true);
  }

  private static void Validate(PluginSettingDescriptor setting, string value)
  {
    switch (setting.Type)
    {
      case PluginSettingType.Number when !double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out _):
        throw new ArgumentException($"'{setting.Label}' must be a number.");
      case PluginSettingType.Boolean when !bool.TryParse(value, out _):
        throw new ArgumentException($"'{setting.Label}' must be true or false.");
      case PluginSettingType.Enum when !setting.AllowedValues.Contains(value, StringComparer.Ordinal):
        throw new ArgumentException(
          $"'{setting.Label}' must be one of: {string.Join(", ", setting.AllowedValues)}.");
    }
  }

  private string ConfigPath(string pluginId) =>
    Path.Combine(_options.DataDirectory, pluginId, FileName);

  private Dictionary<string, string> ReadFile(string pluginId)
  {
    var path = ConfigPath(pluginId);
    if (!File.Exists(path))
    {
      return new Dictionary<string, string>(StringComparer.Ordinal);
    }

    var json = File.ReadAllText(path);
    return JsonSerializer.Deserialize<Dictionary<string, string>>(json, Json)
      ?? new Dictionary<string, string>(StringComparer.Ordinal);
  }
}
