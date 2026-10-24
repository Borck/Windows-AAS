using System.Collections.Concurrent;
using System.Globalization;

namespace WindowsAas.Service.Bridge;

/// <summary>
/// The value the host last wrote into (or registered in) the AAS for each element.
/// When changes are read back from the environment by polling, a value that differs
/// from this one was changed in the AAS rather than by the host.
/// </summary>
public sealed class ElementValueCache
{
  private readonly ConcurrentDictionary<(string SubmodelId, string Path), string> _values = new();

  public void Set(string submodelId, string idShortPath, string value) =>
    _values[(submodelId, idShortPath)] = value;

  public bool TryGet(string submodelId, string idShortPath, out string value) =>
    _values.TryGetValue((submodelId, idShortPath), out value!);

  /// <summary>
  /// AAS values are strings, but the same value can be spelled differently
  /// (<c>True</c>/<c>true</c>, <c>60</c>/<c>60.0</c>); treat those as equal.
  /// </summary>
  public static bool ValuesEqual(string a, string b) =>
    string.Equals(a, b, StringComparison.OrdinalIgnoreCase) ||
    (double.TryParse(a, NumberStyles.Float, CultureInfo.InvariantCulture, out var x) &&
     double.TryParse(b, NumberStyles.Float, CultureInfo.InvariantCulture, out var y) &&
     x.Equals(y));
}
