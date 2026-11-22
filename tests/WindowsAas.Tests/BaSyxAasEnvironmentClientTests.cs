using System.Net;
using System.Text.Json.Nodes;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using Shouldly;
using WindowsAas.Aas;
using WindowsAas.Abstractions.Submodels;
using WindowsAas.Tests.Testing;
using Xunit;

namespace WindowsAas.Tests;

public class BaSyxAasEnvironmentClientTests
{
  private const string Now = "2026-10-24T10:46:40Z";

  private static readonly SubmodelDefinition Submodel = new()
  {
    Id = "urn:sm",
    IdShort = "Demo",
    Elements = [],
  };

  private static readonly string EncodedShell = AasIdentifier.Encode("urn:windows-aas:host");
  private static readonly string EncodedSubmodel = AasIdentifier.Encode(Submodel.Id);

  [Fact]
  public async Task PutSubmodelAsync_replaces_an_existing_submodel_and_links_it_to_the_shell()
  {
    var calls = new List<string>();
    var client = CreateClient(request =>
    {
      calls.Add($"{request.Method} {request.RequestUri!.AbsolutePath}");
      return new HttpResponseMessage(HttpStatusCode.NoContent);
    });

    await client.PutSubmodelAsync(Submodel);

    calls.ShouldBe([$"PUT /submodels/{EncodedSubmodel}", $"POST /shells/{EncodedShell}/submodel-refs"]);
  }

  [Fact]
  public async Task PutSubmodelAsync_stamps_the_submodel_with_a_last_update_property()
  {
    JsonNode? body = null;
    var client = CreateClient(request =>
    {
      if (request.Method == HttpMethod.Put)
      {
        body = JsonNode.Parse(request.Content!.ReadAsStringAsync().Result);
      }

      return new HttpResponseMessage(HttpStatusCode.NoContent);
    });

    await client.PutSubmodelAsync(Submodel);

    var stamp = body!["submodelElements"]!.AsArray().Single()!;
    stamp["idShort"]!.GetValue<string>().ShouldBe("LastUpdate");
    stamp["valueType"]!.GetValue<string>().ShouldBe("xs:dateTime");
    stamp["value"]!.GetValue<string>().ShouldBe(Now);
  }

  [Fact]
  public async Task PutSubmodelAsync_creates_the_submodel_when_the_put_finds_nothing_to_replace()
  {
    var calls = new List<string>();
    var client = CreateClient(request =>
    {
      calls.Add($"{request.Method} {request.RequestUri!.AbsolutePath}");
      return new HttpResponseMessage(request.Method == HttpMethod.Put ? HttpStatusCode.NotFound : HttpStatusCode.Created);
    });

    await client.PutSubmodelAsync(Submodel);

    calls.ShouldBe(
      [$"PUT /submodels/{EncodedSubmodel}", "POST /submodels", $"POST /shells/{EncodedShell}/submodel-refs"]);
  }

  [Fact]
  public async Task PutSubmodelAsync_tolerates_a_submodel_the_shell_already_references()
  {
    var client = CreateClient(request => new HttpResponseMessage(
      request.RequestUri!.AbsolutePath.EndsWith("/submodel-refs", StringComparison.Ordinal)
        ? HttpStatusCode.Conflict
        : HttpStatusCode.NoContent));

    await Should.NotThrowAsync(() => client.PutSubmodelAsync(Submodel));
  }

  [Fact]
  public async Task PutSubmodelAsync_surfaces_a_failed_create()
  {
    var client = CreateClient(request => new HttpResponseMessage(
      request.Method == HttpMethod.Put ? HttpStatusCode.NotFound : HttpStatusCode.BadRequest));

    await Should.ThrowAsync<HttpRequestException>(() => client.PutSubmodelAsync(Submodel));
  }

  [Fact]
  public async Task SetElementValueAsync_writes_the_value_and_refreshes_the_last_update_timestamp()
  {
    var patches = new List<(string Path, string Body)>();
    var client = CreateClient(request =>
    {
      patches.Add((request.RequestUri!.AbsolutePath, request.Content!.ReadAsStringAsync().Result));
      return new HttpResponseMessage(HttpStatusCode.NoContent);
    });

    await client.SetElementValueAsync(Submodel.Id, "Volume", "42");

    patches.ShouldBe(
    [
      ($"/submodels/{EncodedSubmodel}/submodel-elements/Volume/$value", "\"42\""),
      ($"/submodels/{EncodedSubmodel}/submodel-elements/LastUpdate/$value", $"\"{Now}\""),
    ]);
  }

  [Fact]
  public async Task GetPropertyValuesAsync_returns_every_property_by_dotted_path()
  {
    var client = CreateClient(_ => new HttpResponseMessage(HttpStatusCode.OK)
    {
      Content = new StringContent("""
        {
          "id": "urn:sm",
          "submodelElements": [
            { "modelType": "Property", "idShort": "Volume", "valueType": "xs:integer", "value": "50" },
            { "modelType": "SubmodelElementCollection", "idShort": "Format", "value": [
              { "modelType": "Property", "idShort": "Rate", "valueType": "xs:integer", "value": "48000" }
            ] }
          ]
        }
        """),
    });

    var values = await client.GetPropertyValuesAsync(Submodel.Id);

    values.ShouldNotBeNull();
    values["Volume"].ShouldBe("50");
    values["Format.Rate"].ShouldBe("48000");
  }

  [Fact]
  public async Task GetPropertyValuesAsync_returns_null_for_an_unknown_submodel()
  {
    var client = CreateClient(_ => new HttpResponseMessage(HttpStatusCode.NotFound));

    (await client.GetPropertyValuesAsync(Submodel.Id)).ShouldBeNull();
  }

  [Theory]
  [InlineData(HttpStatusCode.OK, true)]
  [InlineData(HttpStatusCode.NotFound, false)]
  public async Task HostShellExistsAsync_reflects_whether_the_environment_knows_the_shell(
    HttpStatusCode status, bool expected)
  {
    var client = CreateClient(_ => new HttpResponseMessage(status));

    (await client.HostShellExistsAsync()).ShouldBe(expected);
  }

  [Fact]
  public async Task HostShellExistsAsync_throws_when_the_environment_is_unhealthy()
  {
    var client = CreateClient(_ => new HttpResponseMessage(HttpStatusCode.InternalServerError));

    await Should.ThrowAsync<HttpRequestException>(() => client.HostShellExistsAsync());
  }

  [Fact]
  public async Task EnsureHostShellAsync_leaves_an_existing_shell_alone()
  {
    var calls = new List<string>();
    var client = CreateClient(request =>
    {
      calls.Add($"{request.Method} {request.RequestUri!.AbsolutePath}");
      return new HttpResponseMessage(HttpStatusCode.OK);
    });

    await client.EnsureHostShellAsync();

    calls.ShouldBe([$"GET /shells/{EncodedShell}"]);
  }

  [Fact]
  public async Task EnsureHostShellAsync_creates_a_missing_shell()
  {
    var calls = new List<string>();
    var client = CreateClient(request =>
    {
      calls.Add($"{request.Method} {request.RequestUri!.AbsolutePath}");
      return new HttpResponseMessage(request.Method == HttpMethod.Get ? HttpStatusCode.NotFound : HttpStatusCode.Created);
    });

    await client.EnsureHostShellAsync();

    calls.ShouldBe([$"GET /shells/{EncodedShell}", "POST /shells"]);
  }

  [Fact]
  public async Task Requests_carry_basic_authentication_when_credentials_are_configured()
  {
    System.Net.Http.Headers.AuthenticationHeaderValue? header = null;
    var client = CreateClient(
      request =>
      {
        header = request.Headers.Authorization;
        return new HttpResponseMessage(HttpStatusCode.OK);
      },
      new AasOptions { EnvironmentUrl = "http://aas.test", Username = "windows-aas", Password = "s3cret" });

    (await client.HostShellExistsAsync()).ShouldBeTrue();

    header.ShouldNotBeNull();
    header.Scheme.ShouldBe("Basic");
    System.Text.Encoding.UTF8.GetString(Convert.FromBase64String(header.Parameter!)).ShouldBe("windows-aas:s3cret");
  }

  [Fact]
  public async Task Requests_are_anonymous_without_a_user_name()
  {
    System.Net.Http.Headers.AuthenticationHeaderValue? header = null;
    var client = CreateClient(request =>
    {
      header = request.Headers.Authorization;
      return new HttpResponseMessage(HttpStatusCode.OK);
    });

    await client.HostShellExistsAsync();

    header.ShouldBeNull();
  }

  private static BaSyxAasEnvironmentClient CreateClient(
    Func<HttpRequestMessage, HttpResponseMessage> respond,
    AasOptions? options = null) =>
    new(
      new HttpClient(new FakeHttpMessageHandler(respond)),
      Options.Create(options ?? new AasOptions { EnvironmentUrl = "http://aas.test" }),
      NullLogger<BaSyxAasEnvironmentClient>.Instance,
      new FixedTimeProvider(DateTimeOffset.Parse(Now, System.Globalization.CultureInfo.InvariantCulture)));

  private sealed class FixedTimeProvider(DateTimeOffset now) : TimeProvider
  {
    public override DateTimeOffset GetUtcNow() => now;
  }
}
