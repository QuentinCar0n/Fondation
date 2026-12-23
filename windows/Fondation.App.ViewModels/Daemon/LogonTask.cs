using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using Microsoft.CSharp.RuntimeBinder;

namespace Fondation.App.Daemon;

/// <summary>
/// The logon task <c>\Fondation\fondationd</c> that <c>fondationd service install</c> makes. When it
/// is this account's, it owns the daemon: the app starts the task, never a daemon beside it.
/// </summary>
public sealed record LogonTask(string? DataDirectory, int? Port)
{
    /// <summary>The task of this account, null when there is none (or it is another account's).</summary>
    public static LogonTask? Find()
    {
        try
        {
            dynamic? task = Open();
            if (task is null || !(bool)task.Enabled || !IsMine((string?)task.Definition.Principal.UserId)) return null;
            return Parse((string?)task.Definition.Actions[1].Arguments ?? "");
        }
        catch (Exception e) when (IsRefusal(e)) { return null; }
    }

    /// <summary>Starts the task; false when Windows refuses.</summary>
    public static bool Run()
    {
        try
        {
            dynamic? task = Open();
            if (task is null) return false;
            task.Run(null);
            return true;
        }
        catch (Exception e) when (IsRefusal(e)) { return false; }
    }

    public static LogonTask Parse(string arguments)
    {
        var args = Split(arguments);
        return new LogonTask(Option(args, "--data-dir"), int.TryParse(Option(args, "--port"), out var p) ? p : null);
    }

    private static bool IsRefusal(Exception e) =>
        e is COMException or IOException or UnauthorizedAccessException or InvalidCastException or RuntimeBinderException;

    private static dynamic? Open()
    {
        if (Type.GetTypeFromProgID("Schedule.Service") is not { } type) return null;
        dynamic service = Activator.CreateInstance(type)!;
        service.Connect();
        return service.GetFolder(@"\Fondation").GetTask("fondationd");
    }

    private static bool IsMine(string? user)
    {
        if (string.IsNullOrEmpty(user)) return false;
        using var me = WindowsIdentity.GetCurrent();
        if (string.Equals(user, me.User?.Value, StringComparison.OrdinalIgnoreCase)) return true;
        try { return new NTAccount(user).Translate(typeof(SecurityIdentifier)).Equals(me.User); }
        catch (IdentityNotMappedException) { return false; }
    }

    private static string? Option(List<string> args, string name)
    {
        for (var i = 0; i < args.Count; i++)
        {
            if (args[i] == name) return i + 1 < args.Count ? args[i + 1] : null;
            if (args[i].StartsWith(name + "=", StringComparison.Ordinal)) return args[i][(name.Length + 1)..];
        }
        return null;
    }

    /// <summary>A command line cut in arguments by the rules of Windows (quotes, backslashes before a quote).</summary>
    internal static List<string> Split(string line)
    {
        var args = new List<string>();
        StringBuilder? arg = null;
        var quoted = false;
        for (var i = 0; i < line.Length; i++)
        {
            var c = line[i];
            if (c is ' ' or '\t' && !quoted)
            {
                if (arg is not null) args.Add(arg.ToString());
                arg = null;
                continue;
            }
            arg ??= new StringBuilder();
            if (c == '\\')
            {
                var from = i;
                while (i < line.Length && line[i] == '\\') i++;
                var count = i - from;
                var beforeQuote = i < line.Length && line[i] == '"';
                arg.Append('\\', beforeQuote ? count / 2 : count);
                if (beforeQuote && count % 2 == 1) arg.Append('"');
                else i--;
            }
            else if (c == '"') quoted = !quoted;
            else arg.Append(c);
        }
        if (arg is not null) args.Add(arg.ToString());
        return args;
    }
}
