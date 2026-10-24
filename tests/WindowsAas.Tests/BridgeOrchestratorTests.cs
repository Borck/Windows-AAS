using System.Collections.Concurrent;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using Shouldly;
using WindowsAas.Aas;
using WindowsAas.Abstractions.Plugins;
using WindowsAas.Abstractions.Submodels;
using WindowsAas.Mqtt;
using WindowsAas.PluginHost;
using WindowsAas.Service.Bridge;
using Xunit;

namespace WindowsAas.Tests;

public class BridgeOrchestratorTests
{
  private const string SubmodelId = "urn:test:sm";

  [Fact]
  public async Task Start_is_retried_until_the_backend_is_reachable()
  {
    var bus = new FakeBus { FailConnects = 1 };
    await using var rig = Rig.Create(bus: bus, mqttEnabled: true);

    await rig.StartAsync();

    await Eventually(() => rig.Aas.Registered.Count > 0, TimeSpan.FromSeconds(15));
    bus.ConnectAttempts.ShouldBe(2);
  }

  [Fact]
  public async Task A_value_changed_in_the_aas_is_applied_to_the_host_and_reported_back()
  {
    await using var rig = Rig.Create();
    await rig.StartAsync();
    await Eventually(() => rig.Aas.Registered.Count > 0);

    rig.Aas.Values["Volume"] = "80"; // someone edits the element in the AAS

    await Eventually(() => rig.Host.Writes.Contains(("Volume", "80")));
    await Eventually(() => rig.Aas.Reported.Contains(("Volume", "80")));
  }

  [Fact]
  public async Task A_value_the_host_reported_itself_is_not_written_back_to_the_host()
  {
    await using var rig = Rig.Create();
    await rig.StartAsync();
    await Eventually(() => rig.Aas.Registered.Count > 0);

    await rig.Reporter.ReportAsync(SubmodelId, "Volume", "60"); // host-side change, e.g. a hotkey
    await Task.Delay(TimeSpan.FromSeconds(4));

    rig.Host.Writes.ShouldBeEmpty();
  }

  [Fact]
  public async Task A_rejected_write_shows_the_aas_the_value_the_host_really_has()
  {
    await using var rig = Rig.Create();
    rig.Host.Reject = true;
    await rig.StartAsync();
    await Eventually(() => rig.Aas.Registered.Count > 0);

    rig.Aas.Values["Volume"] = "999";

    await Eventually(() => rig.Aas.Values["Volume"] == "50"); // registered value restored
  }

  [Fact]
  public async Task Nothing_is_polled_while_mqtt_carries_the_writes()
  {
    await using var rig = Rig.Create(mqttEnabled: true);
    await rig.StartAsync();
    await Eventually(() => rig.Aas.Registered.Count > 0);

    rig.Aas.Values["Volume"] = "80";
    await Task.Delay(TimeSpan.FromSeconds(4));

    rig.Host.Writes.ShouldBeEmpty();
    rig.Aas.ReadCount.ShouldBe(0);
  }

  [Theory]
  [InlineData("True", "true", true)]
  [InlineData("60", "60.0", true)]
  [InlineData("60", "61", false)]
  [InlineData("a", "b", false)]
  public void Values_are_compared_by_meaning_not_spelling(string a, string b, bool equal) =>
    ElementValueCache.ValuesEqual(a, b).ShouldBe(equal);

  private static async Task Eventually(Func<bool> condition, TimeSpan? timeout = null)
  {
    var deadline = DateTime.UtcNow + (timeout ?? TimeSpan.FromSeconds(8));
    while (!condition())
    {
      if (DateTime.UtcNow > deadline)
      {
        throw new TimeoutException("Condition not met in time.");
      }

      await Task.Delay(50);
    }
  }

  private sealed class Rig : IAsyncDisposable
  {
    public required FakeAas Aas { get; init; }

    public required FakeHost Host { get; init; }

    public required ValueReporter Reporter { get; init; }

    public required BridgeOrchestrator Orchestrator { get; init; }

    public static Rig Create(FakeBus? bus = null, bool mqttEnabled = false)
    {
      var aas = new FakeAas();
      var host = new FakeHost();
      var cache = new ElementValueCache();
      IMqttBus mqtt = bus is null ? new DisabledMqttBus() : bus;
      var topics = new MqttTopics("t");
      var reporter = new ValueReporter(mqtt, topics, aas, cache);
      var orchestrator = new BridgeOrchestrator(
        mqtt, topics, host, aas, reporter, cache,
        Options.Create(new MqttOptions { Enabled = mqttEnabled }),
        Options.Create(new AasOptions { PollIntervalSeconds = 1 }),
        NullLogger<BridgeOrchestrator>.Instance);
      return new Rig { Aas = aas, Host = host, Reporter = reporter, Orchestrator = orchestrator };
    }

    public Task StartAsync() => Orchestrator.StartAsync(CancellationToken.None);

    public async ValueTask DisposeAsync()
    {
      await Orchestrator.StopAsync(CancellationToken.None);
      Orchestrator.Dispose();
    }
  }

  private sealed class FakeBus : IMqttBus
  {
    public int FailConnects { get; set; }

    public int ConnectAttempts { get; private set; }

    public event Func<MqttMessage, CancellationToken, Task>? MessageReceived
    {
      add { }
      remove { }
    }

    public bool IsConnected { get; private set; }

    public Task ConnectAsync(CancellationToken ct = default)
    {
      ConnectAttempts++;
      if (ConnectAttempts <= FailConnects)
      {
        throw new InvalidOperationException("broker not reachable");
      }

      IsConnected = true;
      return Task.CompletedTask;
    }

    public Task SubscribeAsync(string topicFilter, CancellationToken ct = default) => Task.CompletedTask;

    public Task PublishAsync(string topic, string payload, bool retain = true, CancellationToken ct = default) =>
      Task.CompletedTask;
  }

  /// <summary>Behaves like the environment: remembers the registered and the written values.</summary>
  private sealed class FakeAas : IAasEnvironmentClient
  {
    public ConcurrentBag<string> Registered { get; } = [];

    public ConcurrentDictionary<string, string> Values { get; } = new();

    public ConcurrentBag<(string Path, string Value)> Reported { get; } = [];

    public int ReadCount;

    public Task EnsureHostShellAsync(CancellationToken ct = default) => Task.CompletedTask;

    public Task<bool> HostShellExistsAsync(CancellationToken ct = default) => Task.FromResult(true);

    public Task PutSubmodelAsync(SubmodelDefinition submodel, CancellationToken ct = default)
    {
      foreach (var element in submodel.Elements)
      {
        Values[element.IdShort] = element.Value ?? string.Empty;
      }

      Registered.Add(submodel.Id);
      return Task.CompletedTask;
    }

    public Task<IReadOnlyDictionary<string, string>?> GetPropertyValuesAsync(string submodelId, CancellationToken ct = default)
    {
      Interlocked.Increment(ref ReadCount);
      return Task.FromResult<IReadOnlyDictionary<string, string>?>(new Dictionary<string, string>(Values));
    }

    public Task DeleteSubmodelAsync(string submodelId, CancellationToken ct = default) => Task.CompletedTask;

    public Task SetElementValueAsync(string submodelId, string idShortPath, string value, CancellationToken ct = default)
    {
      Values[idShortPath] = value;
      Reported.Add((idShortPath, value));
      return Task.CompletedTask;
    }
  }

  private sealed class FakeHost : IPluginHost
  {
    public ConcurrentBag<(string Path, string Value)> Writes { get; } = [];

    public bool Reject { get; set; }

    public Task<IReadOnlyList<SubmodelDefinition>> GetSubmodelsAsync(CancellationToken ct = default) =>
      Task.FromResult<IReadOnlyList<SubmodelDefinition>>(
      [
        new SubmodelDefinition
        {
          Id = SubmodelId,
          IdShort = "Audio",
          Elements =
          [
            new SubmodelElement { IdShort = "Volume", Kind = SubmodelElementKind.Property, Writable = true, Value = "50" },
            new SubmodelElement { IdShort = "Name", Kind = SubmodelElementKind.Property, Value = "Speakers" },
          ],
        },
      ]);

    public Task<PropertyWriteResult> WriteAsync(PropertyWriteRequest request, CancellationToken ct = default)
    {
      if (Reject)
      {
        return Task.FromResult(PropertyWriteResult.Fail("not allowed"));
      }

      Writes.Add((request.IdShortPath, request.Value));
      return Task.FromResult(PropertyWriteResult.Ok(request.Value));
    }

    public Task InitializeAsync(CancellationToken ct = default) => Task.CompletedTask;

    public Task RescanAsync(CancellationToken ct = default) => Task.CompletedTask;

    public IReadOnlyList<PluginInfo> List() => [];

    public Task EnableAsync(string pluginId, CancellationToken ct = default) => Task.CompletedTask;

    public Task DisableAsync(string pluginId, CancellationToken ct = default) => Task.CompletedTask;

    public Task ReloadAsync(string pluginId, CancellationToken ct = default) => Task.CompletedTask;
  }
}
