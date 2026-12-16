using System.Text.Json.Nodes;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Options;
using Shouldly;
using WindowsAas.Aas;
using WindowsAas.Mqtt;
using WindowsAas.Security;
using WindowsAas.Tests.Testing;
using WindowsAas.Updater;
using WindowsAas.Web.Settings;
using Xunit;

namespace WindowsAas.Tests;

public class ServiceSettingsStoreTests : IDisposable
{
  private readonly string _root = Directory.CreateTempSubdirectory("waas-settings").FullName;
  private readonly string _overridesPath;
  private readonly ServiceSettingsStore _store;

  public ServiceSettingsStoreTests()
  {
    _overridesPath = Path.Combine(_root, "settings.overrides.json");
    _store = new ServiceSettingsStore(
      _overridesPath,
      new FakeSecretProtector(),
      Options.Create(new AasOptions()),
      Options.Create(new MqttOptions { Password = "stored" }),
      Options.Create(new UpdaterOptions()),
      new ConfigurationBuilder()
        .AddInMemoryCollection(new Dictionary<string, string?> { ["Serilog:MinimumLevel:Default"] = "Warning" })
        .Build());
  }

  [Fact]
  public void Load_reflects_options_and_masks_the_password()
  {
    var model = _store.Load();

    model.EnvironmentUrl.ShouldBe("http://localhost:8081");
    model.MqttPort.ShouldBe(8883);
    model.MqttPassword.ShouldBeEmpty();
    model.MqttPasswordIsSet.ShouldBeTrue();
    model.LogLevel.ShouldBe("Warning");
  }

  [Fact]
  public async Task Save_writes_the_nested_configuration_shape()
  {
    var model = _store.Load();
    model.MqttHost = "broker.local";
    model.UpdateChannel = UpdateChannel.Automatic;
    model.UpdateCheckIntervalHours = 12;
    model.LogLevel = "Debug";

    await _store.SaveAsync(model);

    var json = JsonNode.Parse(File.ReadAllText(_overridesPath))!;
    json["Mqtt"]!["Host"]!.GetValue<string>().ShouldBe("broker.local");
    json["Aas"]!["EnvironmentUrl"]!.GetValue<string>().ShouldBe("http://localhost:8081");
    json["Updater"]!["Channel"]!.GetValue<string>().ShouldBe("Automatic");
    json["Updater"]!["CheckInterval"]!.GetValue<string>().ShouldBe("12:00:00");
    json["Serilog"]!["MinimumLevel"]!["Default"]!.GetValue<string>().ShouldBe("Debug");
  }

  [Fact]
  public async Task Mqtt_can_be_switched_off_and_the_choice_is_persisted()
  {
    _store.Load().MqttEnabled.ShouldBeTrue();

    var model = _store.Load();
    model.MqttEnabled = false;
    await _store.SaveAsync(model);

    JsonNode.Parse(File.ReadAllText(_overridesPath))!["Mqtt"]!["Enabled"]!.GetValue<bool>().ShouldBeFalse();
  }

  [Fact]
  public async Task Password_is_protected_on_disk_and_kept_when_left_empty()
  {
    var model = _store.Load();
    model.MqttPassword = "hunter2";
    await _store.SaveAsync(model);

    var stored = JsonNode.Parse(File.ReadAllText(_overridesPath))!["Mqtt"]!["Password"]!.GetValue<string>();
    stored.ShouldStartWith(ProtectedValue.Prefix);
    stored.ShouldNotContain("hunter2");

    // A later save without re-entering the password keeps the ciphertext.
    var second = _store.Load();
    second.MqttPassword = "";
    await _store.SaveAsync(second);

    JsonNode.Parse(File.ReadAllText(_overridesPath))!["Mqtt"]!["Password"]!
      .GetValue<string>().ShouldBe(stored);
  }

  [Fact]
  public async Task Aas_credentials_are_protected_on_disk_and_kept_when_left_empty()
  {
    var model = _store.Load();
    model.AasUsername = "windows-aas";
    model.AasPassword = "s3cret";
    await _store.SaveAsync(model);

    var aas = JsonNode.Parse(File.ReadAllText(_overridesPath))!["Aas"]!;
    aas["Username"]!.GetValue<string>().ShouldBe("windows-aas");
    var stored = aas["Password"]!.GetValue<string>();
    stored.ShouldStartWith(ProtectedValue.Prefix);
    stored.ShouldNotContain("s3cret");

    // Saving again without re-entering the password keeps the ciphertext.
    // (Options are bound once at startup, so the form carries the user name forward.)
    var second = _store.Load();
    second.AasUsername = "windows-aas";
    second.AasPassword = "";
    await _store.SaveAsync(second);

    JsonNode.Parse(File.ReadAllText(_overridesPath))!["Aas"]!["Password"]!
      .GetValue<string>().ShouldBe(stored);
  }

  [Fact]
  public async Task Clearing_the_aas_user_name_removes_the_credentials()
  {
    var model = _store.Load();
    model.AasUsername = "windows-aas";
    model.AasPassword = "s3cret";
    await _store.SaveAsync(model);

    var cleared = _store.Load();
    cleared.AasUsername = "";
    await _store.SaveAsync(cleared);

    var aas = JsonNode.Parse(File.ReadAllText(_overridesPath))!["Aas"]!;
    aas["Username"].ShouldBeNull();
    aas["Password"].ShouldBeNull();
  }

  [Theory]
  [InlineData("EnvironmentUrl", "not a url")]
  [InlineData("MqttPort", "0")]
  [InlineData("LogLevel", "Chatty")]
  public async Task Invalid_settings_are_rejected(string field, string value)
  {
    var model = _store.Load();
    switch (field)
    {
      case "EnvironmentUrl": model.EnvironmentUrl = value; break;
      case "MqttPort": model.MqttPort = int.Parse(value); break;
      case "LogLevel": model.LogLevel = value; break;
    }

    await Should.ThrowAsync<ArgumentException>(() => _store.SaveAsync(model));
    File.Exists(_overridesPath).ShouldBeFalse();
  }

  public void Dispose() => Directory.Delete(_root, recursive: true);
}
