using System.Runtime.InteropServices;

namespace Fondation.App.Platform;

/// <summary>The tokens the user types, in the Credential Manager of Windows, under "Fondation/". They are never written in a log.</summary>
internal static class CredentialVault
{
    private const string Prefix = "Fondation/";

    public static bool Has(string key) => Get(key).Length > 0;

    public static string Get(string key)
    {
        if (!CredRead(Prefix + key, 1, 0, out var found)) return "";
        try
        {
            var c = Marshal.PtrToStructure<Credential>(found);
            return c.Size == 0 ? "" : Marshal.PtrToStringUni(c.Blob, (int)c.Size / 2);
        }
        finally { CredFree(found); }
    }

    /// <summary>An empty value forgets it. False: Windows refused.</summary>
    public static bool Set(string key, string value)
    {
        if (value.Length == 0) return CredDelete(Prefix + key, 1, 0);
        var blob = Marshal.StringToCoTaskMemUni(value);
        try
        {
            // 2: for this account on this PC, it does not roam.
            var c = new Credential { Kind = 1, Target = Prefix + key, Blob = blob, Size = (uint)value.Length * 2, Persist = 2, User = Environment.UserName };
            return CredWrite(ref c, 0);
        }
        finally { Marshal.ZeroFreeCoTaskMemUnicode(blob); }
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct Credential
    {
        public uint Flags, Kind;
        public string Target;
        public string? Comment;
        public long Written;
        public uint Size;
        public nint Blob;
        public uint Persist, Attributes;
        public nint AttributeList;
        public string? Alias;
        public string User;
    }

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, EntryPoint = "CredReadW")] private static extern bool CredRead(string target, uint kind, uint flags, out nint found);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, EntryPoint = "CredWriteW")] private static extern bool CredWrite(ref Credential credential, uint flags);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, EntryPoint = "CredDeleteW")] private static extern bool CredDelete(string target, uint kind, uint flags);
    [DllImport("advapi32.dll")] private static extern void CredFree(nint found);
}
