namespace WindowsAas.Security;

/// <summary>
/// Convention for storing protected secrets inside JSON configuration files: a
/// protected value carries a <c>dpapi:</c> prefix so readers can tell ciphertext
/// from plaintext and know it must be run through <see cref="ISecretProtector"/>.
/// </summary>
public static class ProtectedValue
{
  public const string Prefix = "dpapi:";

  /// <summary>Protects <paramref name="plaintext"/> and adds the marker prefix.</summary>
  public static string Protect(ISecretProtector protector, string plaintext)
  {
    ArgumentNullException.ThrowIfNull(protector);
    return Prefix + protector.Protect(plaintext);
  }

  /// <summary>Whether <paramref name="value"/> carries the protected-value marker.</summary>
  public static bool IsProtected(string value) =>
    value.StartsWith(Prefix, StringComparison.Ordinal);

  /// <summary>
  /// Returns the plaintext of <paramref name="value"/>: unprotects marked values,
  /// passes unmarked values through unchanged.
  /// </summary>
  public static string Unprotect(ISecretProtector protector, string value)
  {
    ArgumentNullException.ThrowIfNull(protector);
    ArgumentNullException.ThrowIfNull(value);
    return IsProtected(value) ? protector.Unprotect(value[Prefix.Length..]) : value;
  }
}
