namespace WindowsAas.Mqtt;

/// <summary>
/// <see cref="IMqttBus"/> used when MQTT is switched off (<c>Mqtt:Enabled=false</c>):
/// always "connected", publishes and subscriptions do nothing, nothing is received.
/// </summary>
public sealed class DisabledMqttBus : IMqttBus
{
  public event Func<MqttMessage, CancellationToken, Task>? MessageReceived
  {
    add { }
    remove { }
  }

  public bool IsConnected => true;

  public Task ConnectAsync(CancellationToken ct = default) => Task.CompletedTask;

  public Task SubscribeAsync(string topicFilter, CancellationToken ct = default) => Task.CompletedTask;

  public Task PublishAsync(string topic, string payload, bool retain = true, CancellationToken ct = default) =>
    Task.CompletedTask;
}
