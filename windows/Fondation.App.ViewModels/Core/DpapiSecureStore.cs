using System.Security.Cryptography;
using System.Text;
using uniffi.fondation_client_core;

namespace Fondation.App.Core;

/// <summary>
/// The core's secrets (tokens of paired machines, account keys), one file each, encrypted by
/// Windows for this account (DPAPI). The local machine puts nothing here: its token is read from
/// the daemon's own file at each start.
/// </summary>
internal sealed class DpapiSecureStore(string directory) : SecureStore
{
    // Keys hold ids and addresses: file names are their hash.
    private string PathOf(string key) =>
        Path.Combine(directory, Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(key))) + ".bin");

    public string? Get(string key)
    {
        try
        {
            var data = ProtectedData.Unprotect(File.ReadAllBytes(PathOf(key)), null, DataProtectionScope.CurrentUser);
            return Encoding.UTF8.GetString(data);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or CryptographicException)
        {
            // Missing, or written by another account: as if never set.
            return null;
        }
    }

    public void Set(string key, string value)
    {
        Directory.CreateDirectory(directory);
        var data = ProtectedData.Protect(Encoding.UTF8.GetBytes(value), null, DataProtectionScope.CurrentUser);
        var path = PathOf(key);
        File.WriteAllBytes(path + ".tmp", data);
        File.Move(path + ".tmp", path, true);
    }

    public void Remove(string key)
    {
        try { File.Delete(PathOf(key)); }
        catch (DirectoryNotFoundException) { }
    }
}
