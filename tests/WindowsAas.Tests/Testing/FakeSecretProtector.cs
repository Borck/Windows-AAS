using System.Text;
using WindowsAas.Security;

namespace WindowsAas.Tests.Testing;

/// <summary>
/// Reversible stand-in for DPAPI so tests can assert that a value was protected
/// (base64 differs from plaintext) and that round-trips work on any OS.
/// </summary>
public sealed class FakeSecretProtector : ISecretProtector
{
  public string Protect(string plaintext) =>
    Convert.ToBase64String(Encoding.UTF8.GetBytes(plaintext));

  public string Unprotect(string protectedValue) =>
    Encoding.UTF8.GetString(Convert.FromBase64String(protectedValue));
}
