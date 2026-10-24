using System.Net;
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
  private static readonly SubmodelDefinition Submodel = new()
  {
    Id = "urn:sm",
    IdShort = "Demo",
    Elements = [],
  };

  [Fact]
  public async Task PutSubmodelAsync_replaces_an_existing_submodel_with_a_single_put()
  {
    var calls = new List<string>();
    var client = CreateClient(request =>
    {
      calls.Add($"{request.Method} {request.RequestUri!.AbsolutePath}");
      return new HttpResponseMessage(HttpStatusCode.NoContent);
    });

    await client.PutSubmodelAsync(Submodel);

    calls.ShouldBe([$"PUT /submodels/{AasIdentifier.Encode(Submodel.Id)}"]);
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

    calls.ShouldBe([$"PUT /submodels/{AasIdentifier.Encode(Submodel.Id)}", "POST /submodels"]);
  }

  [Fact]
  public async Task PutSubmodelAsync_surfaces_a_failed_create()
  {
    var client = CreateClient(request => new HttpResponseMessage(
      request.Method == HttpMethod.Put ? HttpStatusCode.NotFound : HttpStatusCode.BadRequest));

    await Should.ThrowAsync<HttpRequestException>(() => client.PutSubmodelAsync(Submodel));
  }

  private static BaSyxAasEnvironmentClient CreateClient(Func<HttpRequestMessage, HttpResponseMessage> respond) =>
    new(
      new HttpClient(new FakeHttpMessageHandler(respond)),
      Options.Create(new AasOptions { EnvironmentUrl = "http://aas.test" }),
      NullLogger<BaSyxAasEnvironmentClient>.Instance);
}
