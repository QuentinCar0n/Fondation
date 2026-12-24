using System.ComponentModel;
using System.Diagnostics;

namespace Fondation.App.Platform;

/// <summary>The programs of a terminal, run for their answer or in a window the user sees.</summary>
public static class ConsoleProgram
{
    /// <summary>
    /// Where a terminal finds this program: <c>gh.exe</c>, or the <c>.cmd</c> that npm makes. Null: nowhere. Folders of
    /// the project are never looked in, so that a repository cannot give its own <c>git</c>.
    /// </summary>
    public static string? Find(string name)
    {
        foreach (var folder in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            if (!Path.IsPathFullyQualified(folder)) continue;
            foreach (var end in new[] { ".exe", ".cmd", ".bat" }) if (File.Exists(Path.Combine(folder, name + end))) return Path.Combine(folder, name + end);
        }
        return null;
    }

    /// <summary>Runs it without a window and waits, 20 s at most. Its two outputs together. Never throws.</summary>
    public static (bool Ok, string Output) Run(string name, params string[] arguments) => Run(name, TimeSpan.FromSeconds(20), arguments);

    public static (bool Ok, string Output) Run(string name, TimeSpan limit, params string[] arguments)
    {
        if (Find(name) is not { } file) return (false, "");
        var info = new ProcessStartInfo(file) { CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, RedirectStandardInput = true };
        foreach (var a in arguments) info.ArgumentList.Add(a);
        try
        {
            using var p = Process.Start(info);
            if (p is null) return (false, "");
            p.StandardInput.Close();
            var both = Task.WhenAll(p.StandardOutput.ReadToEndAsync(), p.StandardError.ReadToEndAsync());
            if (!p.WaitForExit(limit)) { p.Kill(true); return (false, ""); }
            return (p.ExitCode == 0, both.Wait(2000) ? string.Join('\n', both.Result.Where(t => t.Length > 0)) : "");
        }
        catch (Exception e) when (e is Win32Exception or InvalidOperationException or IOException) { return (false, ""); }
    }

    /// <summary>
    /// The command in a window that stays open: what it asks, it asks the user. Each part goes to PowerShell as one
    /// quoted word, so that a name or a port cannot become a command.
    /// </summary>
    public static bool Show(params string[] command)
    {
        // PowerShell ends a quoted word at the curly quotes too: each one is doubled.
        static string Quoted(string word) => "'" + string.Concat(word.Select(c => c is '\'' or '\u2018' or '\u2019' or '\u201A' or '\u201B' ? $"{c}{c}" : c.ToString())) + "'";
        var line = string.Join(' ', command.Select(Quoted));
        var script = $"Write-Host ('$ ' + {Quoted(string.Join(' ', command))}); & {line}; Write-Host ''; Write-Host '{Texts.Console_Done}'";
        var info = new ProcessStartInfo("powershell.exe") { UseShellExecute = true };
        foreach (var a in new[] { "-NoExit", "-NoProfile", "-EncodedCommand", Convert.ToBase64String(System.Text.Encoding.Unicode.GetBytes(script)) }) info.ArgumentList.Add(a);
        try { using var p = Process.Start(info); return p is not null; }
        catch (Win32Exception) { return false; }
    }
}
