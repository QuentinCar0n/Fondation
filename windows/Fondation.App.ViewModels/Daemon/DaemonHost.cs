using System.ComponentModel;
using System.Diagnostics;

namespace Fondation.App.Daemon;

/// <summary>What the supervisor needs of the PC; the tests give their own.</summary>
public interface IDaemonHost
{
    LogonTask? FindTask();
    bool RunTask();
    /// <summary>Starts the daemon and returns its process; null when Windows refuses.</summary>
    IDaemonProcess? Start(string program, string dataDirectory, int port);
    string? Variable(string name);

    /// <summary>Runs <c>fondationd service</c> to its end: its exit code and what it said.</summary>
    (int Code, string Output) Service(string program, params string[] arguments);
}

public interface IDaemonProcess
{
    bool HasExited { get; }
    int ExitCode { get; }
    event Action? Exited;
    void Kill();
}

/// <summary><see cref="IDaemonHost"/> on Windows.</summary>
public sealed class DaemonHost : IDaemonHost
{
    public LogonTask? FindTask() => LogonTask.Find();

    public bool RunTask() => LogonTask.Run();

    public string? Variable(string name) => Environment.GetEnvironmentVariable(name);

    public (int Code, string Output) Service(string program, params string[] arguments)
    {
        var info = new ProcessStartInfo(program) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var a in arguments.Prepend("service")) info.ArgumentList.Add(a);
        try
        {
            using var p = Process.Start(info)!;
            var error = p.StandardError.ReadToEndAsync();
            var output = p.StandardOutput.ReadToEnd();
            p.WaitForExit();
            return (p.ExitCode, (output + error.Result).Trim());
        }
        catch (Win32Exception e) { return (-1, e.Message); }
    }

    public IDaemonProcess? Start(string program, string dataDirectory, int port)
    {
        var info = new ProcessStartInfo(program)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            WorkingDirectory = Path.GetDirectoryName(program)!,
        };
        foreach (var a in new[] { "up", "--data-dir", dataDirectory, "--port", port.ToString() }) info.ArgumentList.Add(a);
        // The app updates it, as on the Mac: the daemon does not replace its own files.
        info.Environment["FONDATION_EMBEDDED"] = "1";
        try
        {
            var p = new Process { StartInfo = info, EnableRaisingEvents = true };
            return p.Start() ? new Child(p) : null;
        }
        catch (Win32Exception) { return null; }
    }

    private sealed class Child : IDaemonProcess
    {
        private readonly Process process;

        public Child(Process process)
        {
            this.process = process;
            process.Exited += (_, _) => Exited?.Invoke();
        }

        public bool HasExited => process.HasExited;

        public int ExitCode => process.ExitCode;

        public event Action? Exited;

        public void Kill()
        {
            // The launcher holds the daemon and all it started in a job that ends with it; without
            // the launcher the tree is ended here.
            try
            {
                process.Kill(entireProcessTree: true);
                process.WaitForExit(5000);
            }
            catch (Exception e) when (e is InvalidOperationException or Win32Exception or AggregateException) { }
        }
    }
}
