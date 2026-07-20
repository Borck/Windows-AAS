using System.Text.Json;
using Microsoft.Extensions.Options;
using Shouldly;
using WindowsAas.Abstractions.Plugins;
using WindowsAas.PluginHost;
using WindowsAas.Security;
using WindowsAas.Tests.Testing;
using Xunit;

namespace WindowsAas.Tests;

public class PluginConfigStoreTests : IDisposable
{
  private const string PluginId = "vendor.test";

  private static readonly PluginSettingDescriptor Interval = new()
  {
    Key = "interval",
    Label = "Interval",
    Type = PluginSettingType.Number,
    DefaultValue = "10",
  };

  private static readonly PluginSettingDescriptor Token = new()
  {
    Key = "token",
    Label = "API token",
    Type = PluginSettingType.Secret,
  };

  private static readonly PluginSettingDescriptor Mode = new()
  {
    Key = "mode",
    Label = "Mode",
    Type = PluginSettingType.Enum,
    AllowedValues = ["Basic", "Extended"],
  };

  private static readonly IReadOnlyList<PluginSettingDescriptor> Settings = [Interval, Token, Mode];

  private readonly string _root = Directory.CreateTempSubdirectory("waas-config").FullName;
  private readonly PluginConfigStore _store;

  public PluginConfigStoreTests()
  {
    var options = Options.Create(new PluginHostOptions
    {
      PluginsDirectory = Path.Combine(_root, "plugins"),
      DataDirectory = Path.Combine(_root, "data"),
    });
    _store = new PluginConfigStore(options, new FakeSecretProtector());
  }

  [Fact]
  public async Task Save_then_load_round_trips_values_and_decrypts_secrets()
  {
    await _store.SaveAsync(PluginId, Settings, new Dictionary<string, string>
    {
      ["interval"] = "42",
      ["token"] = "s3cret",
      ["mode"] = "Extended",
    });

    var loaded = _store.LoadDecrypted(PluginId, Settings);

    loaded["interval"].ShouldBe("42");
    loaded["token"].ShouldBe("s3cret");
    loaded["mode"].ShouldBe("Extended");
  }

  [Fact]
  public async Task Secrets_are_stored_protected_on_disk()
  {
    await _store.SaveAsync(PluginId, Settings, new Dictionary<string, string> { ["token"] = "s3cret" });

    var raw = JsonSerializer.Deserialize<Dictionary<string, string>>(
      File.ReadAllText(Path.Combine(_root, "data", PluginId, PluginConfigStore.FileName)))!;

    raw["token"].ShouldStartWith(ProtectedValue.Prefix);
    raw["token"].ShouldNotContain("s3cret");
  }

  [Fact]
  public void Defaults_apply_when_no_value_is_stored()
  {
    var loaded = _store.LoadDecrypted(PluginId, Settings);

    loaded["interval"].ShouldBe("10");
    loaded.ContainsKey("token").ShouldBeFalse();
  }

  [Fact]
  public async Task LoadForEditing_masks_secrets_but_reports_them_as_set()
  {
    await _store.SaveAsync(PluginId, Settings, new Dictionary<string, string> { ["token"] = "s3cret" });

    var editable = _store.LoadForEditing(PluginId, Settings);

    editable["token"].Value.ShouldBeEmpty();
    editable["token"].IsSet.ShouldBeTrue();
    editable["interval"].Value.ShouldBe("10"); // Default shown when unset.
    editable["interval"].IsSet.ShouldBeFalse();
  }

  [Fact]
  public async Task Saving_an_empty_secret_keeps_the_stored_ciphertext()
  {
    await _store.SaveAsync(PluginId, Settings, new Dictionary<string, string> { ["token"] = "s3cret" });
    await _store.SaveAsync(PluginId, Settings, new Dictionary<string, string> { ["token"] = "" });

    _store.LoadDecrypted(PluginId, Settings)["token"].ShouldBe("s3cret");
  }

  [Theory]
  [InlineData("interval", "not-a-number")]
  [InlineData("mode", "Turbo")]
  [InlineData("unknown", "x")]
  public async Task Invalid_values_are_rejected(string key, string value)
  {
    await Should.ThrowAsync<ArgumentException>(() =>
      _store.SaveAsync(PluginId, Settings, new Dictionary<string, string> { [key] = value }));
  }

  [Fact]
  public async Task Missing_required_value_is_rejected()
  {
    PluginSettingDescriptor required = new() { Key = "name", Label = "Name", Required = true };

    await Should.ThrowAsync<ArgumentException>(() =>
      _store.SaveAsync(PluginId, [required], new Dictionary<string, string>()));
  }

  [Fact]
  public void Manifest_with_settings_deserializes_from_web_json()
  {
    var json = """
      {
        "id": "vendor.test", "name": "Test", "version": "1.0.0",
        "entryAssembly": "Test.dll", "entryType": "Vendor.Test",
        "settings": [
          { "key": "token", "label": "Token", "type": "secret", "required": true },
          { "key": "mode", "label": "Mode", "type": "enum", "allowedValues": ["A", "B"] }
        ]
      }
      """;

    var options = new JsonSerializerOptions(JsonSerializerDefaults.Web)
    {
      Converters = { new System.Text.Json.Serialization.JsonStringEnumConverter() },
    };
    var manifest = JsonSerializer.Deserialize<PluginManifest>(json, options)!;

    manifest.Settings.Count.ShouldBe(2);
    manifest.Settings[0].Type.ShouldBe(PluginSettingType.Secret);
    manifest.Settings[0].Required.ShouldBeTrue();
    manifest.Settings[1].AllowedValues.ShouldBe(["A", "B"]);
  }

  public void Dispose() => Directory.Delete(_root, recursive: true);
}
