using System.Text.Json.Nodes;
using WindowsAas.Abstractions.Submodels;

namespace WindowsAas.Aas;

/// <summary>
/// Maps the host-neutral <see cref="SubmodelDefinition"/> onto the AAS v3 JSON
/// serialization understood by the BaSyx <c>aas-environment</c>.
/// </summary>
public static class SubmodelJsonMapper
{
  /// <summary>
  /// idShort of the property the host adds to every submodel: when it was last
  /// written (registered, or a value changed). Reserved: plugins must not define an
  /// element with this idShort.
  /// </summary>
  public const string LastUpdateIdShort = "LastUpdate";

  /// <summary>Formats a timestamp as an <c>xs:dateTime</c> value (UTC, ISO 8601).</summary>
  public static string FormatTimestamp(DateTimeOffset timestamp) =>
    timestamp.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", System.Globalization.CultureInfo.InvariantCulture);

  /// <summary>
  /// Builds the AAS v3 JSON object for a whole submodel. When <paramref name="lastUpdate"/>
  /// is given, a <see cref="LastUpdateIdShort"/> property is appended.
  /// </summary>
  public static JsonObject ToJson(SubmodelDefinition submodel, DateTimeOffset? lastUpdate = null)
  {
    ArgumentNullException.ThrowIfNull(submodel);

    var json = new JsonObject
    {
      ["modelType"] = "Submodel",
      ["id"] = submodel.Id,
      ["idShort"] = submodel.IdShort,
      ["kind"] = "Instance",
    };

    if (submodel.SemanticId is { } semanticId)
    {
      json["semanticId"] = SemanticIdReference(semanticId);
    }

    var elements = new JsonArray();
    foreach (var element in submodel.Elements)
    {
      elements.Add(ToJson(element));
    }

    if (lastUpdate is { } timestamp &&
        !submodel.Elements.Any(e => e.IdShort == LastUpdateIdShort))
    {
      elements.Add(new JsonObject
      {
        ["modelType"] = "Property",
        ["idShort"] = LastUpdateIdShort,
        ["valueType"] = "xs:dateTime",
        ["value"] = FormatTimestamp(timestamp),
      });
    }

    json["submodelElements"] = elements;
    return json;
  }

  private static JsonObject ToJson(SubmodelElement element)
  {
    if (element.Kind == SubmodelElementKind.Collection)
    {
      var children = new JsonArray();
      foreach (var child in element.Children)
      {
        children.Add(ToJson(child));
      }

      return new JsonObject
      {
        ["modelType"] = "SubmodelElementCollection",
        ["idShort"] = element.IdShort,
        ["value"] = children,
      };
    }

    return new JsonObject
    {
      ["modelType"] = "Property",
      ["idShort"] = element.IdShort,
      ["valueType"] = ToXsd(element.ValueType),
      ["value"] = element.Value,
    };
  }

  /// <summary>Maps our value type enum to the AAS XSD type identifier.</summary>
  public static string ToXsd(AasValueType valueType) => valueType switch
  {
    AasValueType.Boolean => "xs:boolean",
    AasValueType.Integer => "xs:integer",
    AasValueType.Double => "xs:double",
    _ => "xs:string",
  };

  private static JsonObject SemanticIdReference(string semanticId) => new()
  {
    ["type"] = "ExternalReference",
    ["keys"] = new JsonArray
    {
      new JsonObject
      {
        ["type"] = "GlobalReference",
        ["value"] = semanticId,
      },
    },
  };
}
