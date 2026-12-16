using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;
using WindowsAas.Abstractions.Plugins;
using WindowsAas.Abstractions.Submodels;
using WindowsAas.Aas;
using WindowsAas.Mqtt;
using WindowsAas.PluginHost;

namespace WindowsAas.Service.Bridge;

/// <summary>
/// Coordinates the host ↔ AAS bridge: connects to MQTT (when enabled), initializes the
/// plugin host, registers the host shell and plugin submodels in the AAS environment
/// (which registers them in the BaSyx registries itself), and applies changes made
/// in the AAS (AAS → host) to the owning plugin, reporting the actual value back.
/// <para>
/// Changes made in the AAS arrive either over MQTT <c>/set</c> topics or, when MQTT
/// is disabled, by polling the writable elements in the environment.
/// </para>
/// <para>
/// The service starts at boot, usually before the BaSyx environment and broker are
/// reachable, and those can also restart while it runs. So start-up is retried with
/// back-off until it succeeds, and a supervision loop then restores the MQTT
/// connection and re-registers when the environment has lost the host shell.
/// </para>
/// </summary>
public sealed class BridgeOrchestrator(
  IMqttBus bus,
  MqttTopics topics,
  IPluginHost pluginHost,
  IAasEnvironmentClient aas,
  IPluginValueReporter reporter,
  ElementValueCache cache,
  IOptions<MqttOptions> mqttOptions,
  IOptions<AasOptions> aasOptions,
  ILogger<BridgeOrchestrator> logger) : BackgroundService
{
  private static readonly TimeSpan InitialRetryDelay = TimeSpan.FromSeconds(5);
  private static readonly TimeSpan MaxRetryDelay = TimeSpan.FromSeconds(60);
  private static readonly TimeSpan SuperviseInterval = TimeSpan.FromSeconds(30);

  // Writable property paths per submodel, captured when the submodels are written.
  private IReadOnlyDictionary<string, IReadOnlyList<string>> _writable =
    new Dictionary<string, IReadOnlyList<string>>();

  // A differing value is only applied once it is seen on two consecutive polls, so a
  // value the host reports between our read of the environment and of the cache is
  // not mistaken for a change made in the AAS.
  private readonly Dictionary<(string SubmodelId, string Path), string> _pending = [];

  protected override async Task ExecuteAsync(CancellationToken stoppingToken)
  {
    try
    {
      bus.MessageReceived += OnMessageAsync;

      var delay = InitialRetryDelay;
      while (true)
      {
        try
        {
          await StartBridgeAsync(stoppingToken);
          break;
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
          logger.LogWarning(ex, "Bridge failed to start; retrying in {Delay}s.", (int)delay.TotalSeconds);
          await Task.Delay(delay, stoppingToken);
          delay = TimeSpan.FromSeconds(Math.Min(delay.TotalSeconds * 2, MaxRetryDelay.TotalSeconds));
        }
      }

      var polling = !mqttOptions.Value.Enabled && aasOptions.Value.PollIntervalSeconds > 0;
      logger.LogInformation(
        "Bridge started; AAS writes arrive via {ControlPath}.",
        mqttOptions.Value.Enabled ? "MQTT" : polling ? $"polling every {aasOptions.Value.PollIntervalSeconds}s" : "nothing (MQTT and polling are off)");

      await Task.WhenAll(
        SuperviseLoopAsync(stoppingToken),
        polling ? PollLoopAsync(TimeSpan.FromSeconds(aasOptions.Value.PollIntervalSeconds), stoppingToken) : Task.CompletedTask);
    }
    catch (OperationCanceledException)
    {
      // Normal shutdown.
    }
  }

  private async Task StartBridgeAsync(CancellationToken ct)
  {
    await ConnectAndSubscribeAsync(ct);
    await pluginHost.InitializeAsync(ct); // Rescan skips plugins that are already loaded.
    await RegisterAsync(ct);
  }

  private async Task ConnectAndSubscribeAsync(CancellationToken ct)
  {
    await bus.ConnectAsync(ct);
    await bus.SubscribeAsync(topics.AllSets(), ct); // Sessions are clean: re-subscribe after each connect.
  }

  private async Task RegisterAsync(CancellationToken ct)
  {
    await aas.EnsureHostShellAsync(ct);

    var writable = new Dictionary<string, IReadOnlyList<string>>();
    foreach (var submodel in await pluginHost.GetSubmodelsAsync(ct))
    {
      await aas.PutSubmodelAsync(submodel, ct);

      var paths = new List<string>();
      CollectWritable(submodel.Id, submodel.Elements, prefix: string.Empty, paths);
      writable[submodel.Id] = paths;
    }

    _writable = writable;
  }

  /// <summary>Remembers each writable element and the value it was registered with.</summary>
  private void CollectWritable(string submodelId, IReadOnlyList<SubmodelElement> elements, string prefix, List<string> paths)
  {
    foreach (var element in elements)
    {
      var path = prefix.Length == 0 ? element.IdShort : $"{prefix}.{element.IdShort}";
      if (element.Kind == SubmodelElementKind.Collection)
      {
        CollectWritable(submodelId, element.Children, path, paths);
      }
      else if (element.Writable)
      {
        paths.Add(path);
        cache.Set(submodelId, path, element.Value ?? string.Empty);
      }
    }
  }

  private async Task SuperviseLoopAsync(CancellationToken ct)
  {
    using var timer = new PeriodicTimer(SuperviseInterval);
    while (await timer.WaitForNextTickAsync(ct))
    {
      await SuperviseAsync(ct);
    }
  }

  /// <summary>Repairs what a broker or environment restart took away. Never throws.</summary>
  private async Task SuperviseAsync(CancellationToken ct)
  {
    try
    {
      if (!bus.IsConnected)
      {
        logger.LogWarning("MQTT connection lost; reconnecting.");
        await ConnectAndSubscribeAsync(ct);
      }

      // The environment may keep its data in memory, so a restarted container is empty.
      if (!await aas.HostShellExistsAsync(ct))
      {
        logger.LogWarning("Host shell is missing in the AAS environment; registering again.");
        await RegisterAsync(ct);
      }
    }
    catch (Exception ex) when (ex is not OperationCanceledException)
    {
      logger.LogWarning(ex, "Bridge supervision could not restore the connection; will retry.");
    }
  }

  private async Task PollLoopAsync(TimeSpan interval, CancellationToken ct)
  {
    using var timer = new PeriodicTimer(interval);
    while (await timer.WaitForNextTickAsync(ct))
    {
      foreach (var (submodelId, paths) in _writable)
      {
        try
        {
          await PollSubmodelAsync(submodelId, paths, ct);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
          logger.LogWarning(ex, "Reading submodel {Submodel} from the AAS environment failed; will retry.", submodelId);
        }
      }
    }
  }

  /// <summary>Applies writable values that were changed in the AAS to the host.</summary>
  private async Task PollSubmodelAsync(string submodelId, IReadOnlyList<string> paths, CancellationToken ct)
  {
    var current = await aas.GetPropertyValuesAsync(submodelId, ct);
    if (current is null)
    {
      return; // Not there (yet); supervision re-registers.
    }

    foreach (var path in paths)
    {
      if (!current.TryGetValue(path, out var desired) || !cache.TryGet(submodelId, path, out var known))
      {
        continue;
      }

      var key = (submodelId, path);
      if (ElementValueCache.ValuesEqual(desired, known))
      {
        _pending.Remove(key);
        continue;
      }

      if (!_pending.TryGetValue(key, out var seen) || !ElementValueCache.ValuesEqual(seen, desired))
      {
        _pending[key] = desired;
        continue;
      }

      _pending.Remove(key);
      await ApplyAsync(submodelId, path, desired, known, ct);
    }
  }

  private async Task ApplyAsync(string submodelId, string path, string desired, string known, CancellationToken ct)
  {
    var result = await pluginHost.WriteAsync(new PropertyWriteRequest(submodelId, path, desired), ct);
    if (!result.Success)
    {
      logger.LogWarning("Write to {Submodel}/{Path} rejected: {Error}", submodelId, path, result.Error);
      await reporter.ReportAsync(submodelId, path, known, ct); // Show the AAS what the host really has.
      return;
    }

    logger.LogInformation("Applied {Submodel}/{Path} = {Value} from the AAS.", submodelId, path, result.ActualValue ?? desired);
    await reporter.ReportAsync(submodelId, path, result.ActualValue ?? desired, ct);
  }

  private async Task OnMessageAsync(MqttMessage message, CancellationToken ct)
  {
    if (!topics.TryParseSet(message.Topic, out var submodelId, out var idShortPath))
    {
      return;
    }

    var request = new PropertyWriteRequest(submodelId, idShortPath, message.Payload);
    var result = await pluginHost.WriteAsync(request, ct);

    if (!result.Success)
    {
      logger.LogWarning("Write to {Submodel}/{Path} rejected: {Error}",
        submodelId, idShortPath, result.Error);
      return;
    }

    if (result.ActualValue is { } actual)
    {
      await reporter.ReportAsync(submodelId, idShortPath, actual, ct);
    }
  }

  public override async Task StopAsync(CancellationToken cancellationToken)
  {
    bus.MessageReceived -= OnMessageAsync;
    await base.StopAsync(cancellationToken);
  }
}
