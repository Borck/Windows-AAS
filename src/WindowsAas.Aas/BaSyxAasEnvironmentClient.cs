using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;
using WindowsAas.Abstractions.Submodels;

namespace WindowsAas.Aas;

/// <summary>
/// <see cref="IAasEnvironmentClient"/> implementation that speaks the AAS v3 REST API
/// exposed by the BaSyx <c>aas-environment</c> container. The environment is the only
/// BaSyx component the service talks to: it registers what it stores in the AAS and
/// submodel registries itself (BaSyx registry integration), so the service does not
/// call the registries.
/// </summary>
public sealed class BaSyxAasEnvironmentClient(
  HttpClient httpClient,
  IOptions<AasOptions> options,
  ILogger<BaSyxAasEnvironmentClient> logger,
  TimeProvider? timeProvider = null) : IAasEnvironmentClient
{
  private readonly AasOptions _options = ConfigureAuthentication(httpClient, options.Value);
  private readonly TimeProvider _time = timeProvider ?? TimeProvider.System;

  private static AasOptions ConfigureAuthentication(HttpClient client, AasOptions options)
  {
    if (!string.IsNullOrEmpty(options.Username))
    {
      var token = Convert.ToBase64String(
        Encoding.UTF8.GetBytes($"{options.Username}:{options.Password}"));
      client.DefaultRequestHeaders.Authorization =
        new System.Net.Http.Headers.AuthenticationHeaderValue("Basic", token);
    }

    return options;
  }

  public async Task EnsureHostShellAsync(CancellationToken ct = default)
  {
    if (await HostShellExistsAsync(ct))
    {
      logger.LogDebug("Host AAS shell {ShellId} already exists.", _options.HostShellId);
      return;
    }

    var shell = new JsonObject
    {
      ["modelType"] = "AssetAdministrationShell",
      ["id"] = _options.HostShellId,
      ["idShort"] = _options.HostShellIdShort,
      ["assetInformation"] = new JsonObject { ["assetKind"] = "Instance" },
      ["submodels"] = new JsonArray(),
    };

    using var response = await PostJsonAsync($"{_options.EnvironmentUrl}/shells", shell, ct);
    if (response.StatusCode is HttpStatusCode.Conflict)
    {
      return; // Created concurrently.
    }

    response.EnsureSuccessStatusCode();
    logger.LogInformation("Registered host AAS shell {ShellId}.", _options.HostShellId);
  }

  public async Task<bool> HostShellExistsAsync(CancellationToken ct = default)
  {
    using var response = await httpClient.GetAsync(
      $"{_options.EnvironmentUrl}/shells/{AasIdentifier.Encode(_options.HostShellId)}", ct);
    if (response.StatusCode is HttpStatusCode.NotFound)
    {
      return false;
    }

    response.EnsureSuccessStatusCode();
    return true;
  }

  public async Task PutSubmodelAsync(SubmodelDefinition submodel, CancellationToken ct = default)
  {
    ArgumentNullException.ThrowIfNull(submodel);
    var json = SubmodelJsonMapper.ToJson(submodel, _time.GetUtcNow());

    await UpsertSubmodelAsync(AasIdentifier.Encode(submodel.Id), json, ct);

    // Reference the submodel from the host shell so the AAS actually contains it.
    var reference = new JsonObject
    {
      ["type"] = "ModelReference",
      ["keys"] = new JsonArray(new JsonObject { ["type"] = "Submodel", ["value"] = submodel.Id }),
    };
    using var link = await PostJsonAsync(
      $"{_options.EnvironmentUrl}/shells/{AasIdentifier.Encode(_options.HostShellId)}/submodel-refs", reference, ct);
    if (link.StatusCode is not HttpStatusCode.Conflict)
    {
      link.EnsureSuccessStatusCode();
    }

    logger.LogInformation("Registered submodel {SubmodelId}.", submodel.Id);
  }

  public async Task<IReadOnlyDictionary<string, string>?> GetPropertyValuesAsync(
    string submodelId,
    CancellationToken ct = default)
  {
    using var response = await httpClient.GetAsync(
      $"{_options.EnvironmentUrl}/submodels/{AasIdentifier.Encode(submodelId)}", ct);
    if (response.StatusCode is HttpStatusCode.NotFound)
    {
      return null;
    }

    response.EnsureSuccessStatusCode();
    var submodel = JsonNode.Parse(await response.Content.ReadAsStringAsync(ct));
    var values = new Dictionary<string, string>(StringComparer.Ordinal);
    CollectProperties(submodel?["submodelElements"]?.AsArray(), prefix: string.Empty, values);
    return values;
  }

  private static void CollectProperties(JsonArray? elements, string prefix, Dictionary<string, string> values)
  {
    if (elements is null)
    {
      return;
    }

    foreach (var element in elements)
    {
      var idShort = element?["idShort"]?.GetValue<string>();
      if (idShort is null)
      {
        continue;
      }

      var path = prefix.Length == 0 ? idShort : $"{prefix}.{idShort}";
      switch (element!["modelType"]?.GetValue<string>())
      {
        case "Property":
          if (element["value"] is JsonValue value)
          {
            values[path] = value.ToString();
          }

          break;
        case "SubmodelElementCollection":
          CollectProperties(element["value"] as JsonArray, path, values);
          break;
      }
    }
  }

  public async Task DeleteSubmodelAsync(string submodelId, CancellationToken ct = default)
  {
    var encodedId = AasIdentifier.Encode(submodelId);
    using var response = await httpClient.DeleteAsync($"{_options.EnvironmentUrl}/submodels/{encodedId}", ct);
    if (response.StatusCode is not HttpStatusCode.NotFound)
    {
      response.EnsureSuccessStatusCode();
    }

    logger.LogInformation("Removed submodel {SubmodelId}.", submodelId);
  }

  public async Task SetElementValueAsync(
    string submodelId,
    string idShortPath,
    string value,
    CancellationToken ct = default)
  {
    var encodedId = AasIdentifier.Encode(submodelId);
    await PatchValueAsync(encodedId, idShortPath, value, ct);
    await PatchValueAsync(
      encodedId, SubmodelJsonMapper.LastUpdateIdShort, SubmodelJsonMapper.FormatTimestamp(_time.GetUtcNow()), ct);
  }

  /// <summary>
  /// PUT replaces an existing submodel and answers 404 for a missing one, so create
  /// it with a POST to the collection in that case.
  /// </summary>
  private async Task UpsertSubmodelAsync(string encodedId, JsonNode body, CancellationToken ct)
  {
    using var request = new HttpRequestMessage(HttpMethod.Put, $"{_options.EnvironmentUrl}/submodels/{encodedId}")
    {
      Content = JsonContent(body),
    };
    using var response = await httpClient.SendAsync(request, ct);
    if (response.StatusCode is HttpStatusCode.NotFound)
    {
      using var created = await PostJsonAsync($"{_options.EnvironmentUrl}/submodels", body, ct);
      created.EnsureSuccessStatusCode();
    }
    else
    {
      response.EnsureSuccessStatusCode();
    }
  }

  private async Task PatchValueAsync(string encodedSubmodelId, string idShortPath, string value, CancellationToken ct)
  {
    var url = $"{_options.EnvironmentUrl}/submodels/{encodedSubmodelId}/submodel-elements/{idShortPath}/$value";

    using var request = new HttpRequestMessage(HttpMethod.Patch, url)
    {
      Content = new StringContent(JsonSerializer.Serialize(value), Encoding.UTF8, "application/json"),
    };
    using var response = await httpClient.SendAsync(request, ct);
    response.EnsureSuccessStatusCode();
  }

  private Task<HttpResponseMessage> PostJsonAsync(string url, JsonNode body, CancellationToken ct) =>
    httpClient.PostAsync(url, JsonContent(body), ct);

  private static StringContent JsonContent(JsonNode node) =>
    new(node.ToJsonString(), Encoding.UTF8, "application/json");
}
