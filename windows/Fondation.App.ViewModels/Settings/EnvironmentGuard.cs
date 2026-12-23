namespace Fondation.App.Settings;

/// <summary>
/// A release build forgets the <c>FONDATION_*</c> variables that are for tests and captures
/// (ReleaseEnvironmentGuard.swift). <c>FONDATION_ALLOW_TEST_HOOKS=1</c> keeps them all.
/// </summary>
public static class EnvironmentGuard
{
    private static readonly string[] Kept =
    [
        "FONDATION_DAEMON_URL", "FONDATION_ACCOUNT_URL", "FONDATION_DAEMON_TOKEN_FILE", "FONDATION_DAEMON_DATA_DIR", "FONDATION_NO_STOP_HOTKEY", "FONDATION_NO_HELPER_LAUNCH",
    ];

    public static IEnumerable<string> ToForget(IEnumerable<string> names, bool allowed) => allowed
        ? [] : names.Where(n => n.StartsWith("FONDATION_", StringComparison.OrdinalIgnoreCase) && !Kept.Contains(n, StringComparer.OrdinalIgnoreCase));

    public static void Clean()
    {
        var allowed = Environment.GetEnvironmentVariable("FONDATION_ALLOW_TEST_HOOKS") == "1";
        foreach (var n in ToForget(Environment.GetEnvironmentVariables().Keys.Cast<string>(), allowed).ToList()) Environment.SetEnvironmentVariable(n, null);
    }
}
