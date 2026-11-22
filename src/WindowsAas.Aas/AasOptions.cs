namespace WindowsAas.Aas;

/// <summary>
/// Connection settings for the BaSyx AAS environment and registries the core
/// service registers against. Bound from the (encrypted) configuration store.
/// </summary>
public sealed class AasOptions
{
  public const string SectionName = "Aas";

  /// <summary>Base URL of the BaSyx <c>aas-environment</c> REST API.</summary>
  public string EnvironmentUrl { get; set; } = "http://localhost:8081";

  /// <summary>
  /// User name for HTTP Basic authentication against the environment (for example
  /// when it sits behind a reverse proxy). Empty means no authentication.
  /// </summary>
  public string? Username { get; set; }

  /// <summary>
  /// Password for <see cref="Username"/>. Stored DPAPI-protected (<c>dpapi:</c> prefix)
  /// in the overrides file and decrypted at startup.
  /// </summary>
  public string? Password { get; set; }

  /// <summary>
  /// Base URL of the AAS registry. Informational: the service only talks to the
  /// environment, which registers shells itself.
  /// </summary>
  public string AasRegistryUrl { get; set; } = "http://localhost:8082";

  /// <summary>
  /// Base URL of the submodel registry. Informational: the service only talks to
  /// the environment, which registers submodels itself.
  /// </summary>
  public string SubmodelRegistryUrl { get; set; } = "http://localhost:8083";

  /// <summary>
  /// How often (seconds) the service reads writable elements back from the environment
  /// to apply changes made in the AAS. Only used when MQTT is disabled; 0 turns it off.
  /// </summary>
  public int PollIntervalSeconds { get; set; } = 5;

  /// <summary>Id of the AAS shell that represents this Windows host.</summary>
  public string HostShellId { get; set; } = "urn:windows-aas:host";

  /// <summary>idShort of the host AAS shell.</summary>
  public string HostShellIdShort { get; set; } = "WindowsHost";
}
