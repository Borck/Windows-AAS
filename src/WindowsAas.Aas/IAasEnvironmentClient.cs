using WindowsAas.Abstractions.Submodels;

namespace WindowsAas.Aas;

/// <summary>
/// Client for the BaSyx AAS environment. Used to register the host AAS shell and
/// plugin submodels, and (as the MQTT→environment ingestion bridge) to reflect
/// changed property values back into the environment so it stays queryable.
/// </summary>
public interface IAasEnvironmentClient
{
  /// <summary>Creates (or replaces) the AAS shell representing this Windows host.</summary>
  Task EnsureHostShellAsync(CancellationToken ct = default);

  /// <summary>
  /// Creates or replaces a submodel, links it to the host shell and stamps it with a
  /// <c>LastUpdate</c> property.
  /// </summary>
  Task PutSubmodelAsync(SubmodelDefinition submodel, CancellationToken ct = default);

  /// <summary>Whether the host shell currently exists in the environment.</summary>
  /// <remarks>
  /// The environment may use an in-memory backend, so a restarted container comes
  /// back empty; the bridge uses this to notice and re-register.
  /// </remarks>
  Task<bool> HostShellExistsAsync(CancellationToken ct = default);

  /// <summary>
  /// Reads the current value of every property in a submodel, keyed by dot-separated
  /// idShort path (the same paths plugins use); <c>null</c> when the submodel does
  /// not exist. This is how changes made in the AAS are picked up without MQTT.
  /// </summary>
  Task<IReadOnlyDictionary<string, string>?> GetPropertyValuesAsync(string submodelId, CancellationToken ct = default);

  /// <summary>Removes a submodel (e.g. when a plugin is disabled or uninstalled).</summary>
  Task DeleteSubmodelAsync(string submodelId, CancellationToken ct = default);

  /// <summary>
  /// Updates the value of a single property element (the ingestion bridge / telemetry
  /// write-back path) and refreshes the submodel's <c>LastUpdate</c> timestamp.
  /// </summary>
  Task SetElementValueAsync(string submodelId, string idShortPath, string value, CancellationToken ct = default);
}
