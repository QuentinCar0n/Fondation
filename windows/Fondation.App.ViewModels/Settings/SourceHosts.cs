using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Fondation.App.Core;
using Fondation.App.Platform;
using Fondation.App.Shell;

namespace Fondation.App.Settings;

/// <summary>A host of source code, or a tracker of issues.</summary>
/// <param name="Probe">Program and arguments, one line for each try; empty for a tracker.</param>
/// <param name="Cli">Its program, and <paramref name="Login"/> the command that signs in.</param>
/// <param name="Variable">The variable the server reads without a saved token.</param>
/// <param name="TokenPage">Where a token is made, after the host; "" when it has no page.</param>
public sealed record SourceHost(string Id, string Name, string[] Probe, string Hint, string Host, string Cli, string Login, string Variable, string TokenPage)
{
    public bool IsTracker => Probe.Length == 0;
}

/// <summary>The hosts of Settings > Source control, in order (SettingsPagesSystem.swift, SourceHostDetails.swift). The probes run on this PC, as on the Mac.</summary>
public static partial class SourceHosts
{
    public static IReadOnlyList<SourceHost> All { get; } =
    [
        new("github", "GitHub", ["gh --version"], Texts.Host_HintGitHub, "github.com", "gh", "gh auth login", "GH_TOKEN", "/settings/personal-access-tokens/new"),
        new("origin", "Cursor Origin", ["origin --version"], Texts.Host_HintOrigin, "", "origin", "origin auth login", "ORIGIN_TOKEN", ""),
        new("gitlab", "GitLab", ["glab --version"], Texts.Host_HintGitLab, "gitlab.com", "glab", "glab auth login", "GITLAB_TOKEN", "/-/user_settings/personal_access_tokens"),
        new("gitcafe", "GitCafe", ["cafe --version"], Texts.Host_HintGitCafe, "git.cafe", "cafe", "cafe auth login", "GITCAFE_TOKEN", ""),
        new("forgejo", "Forgejo / Gitea", ["fj --version", "tea --version"], Texts.Host_HintForgejo, "", "fj", "fj auth add-token", "FORGEJO_TOKEN", "/user/settings/applications"),
        new("bitbucket", "Bitbucket", ["bb --version"], Texts.Host_HintBitbucket, "bitbucket.org", "bb", "bb auth login", "BITBUCKET_TOKEN", "/account/settings/app-passwords/new"),
        new("azure", "Azure DevOps", ["az --version"], Texts.Host_HintAzure, "dev.azure.com", "az", "az login", "AZURE_DEVOPS_EXT_PAT", "/_usersSettings/tokens"),
        new("linear", "Linear", [], Texts.Host_HintLinear, "linear.app", "linear", "linear auth login", "LINEAR_API_KEY", "/settings/account/security"),
        new("jira", "Jira", [], Texts.Host_HintJira, "atlassian.net", "jira", "jira init", "JIRA_API_TOKEN", ""),
    ];

    /// <summary>A setting of the rows of the hosts changed.</summary>
    public static bool Concerns(string key) => key == "pref.sc.hideAccounts"
        || new[] { "pref.sc.offer.", "pref.sc.hostEnabled.", "pref.sc.account.", "pref.sc.tokenHost.", "pref.sc.extraAccounts." }.Any(p => key.StartsWith(p, StringComparison.Ordinal));

    /// <summary>What the program says of itself, or "" when it is not there. Waits for it: off the UI thread.</summary>
    public static string Probe(SourceHost host)
    {
        foreach (var command in host.Probe)
        {
            var parts = command.Split(' ');
            var run = ConsoleProgram.Run(parts[0], parts[1..]);
            if (!run.Ok) continue;
            var said = run.Output.Trim().Split('\n')[0].Trim();
            if (host.Id != "github") return said;
            // It says the accounts on the error stream, with a code that is not 0 when one of them is out.
            var accounts = ConsoleProgram.Run("gh", "auth", "status").Output.Split('\n').Where(l => l.Contains("logged in", StringComparison.OrdinalIgnoreCase)).Select(l => l.Trim(' ', '\r', '\u2713', '-'));
            return string.Join('\n', accounts.Prepend(said));
        }
        return "";
    }

    [GeneratedRegex(@"Logged in to (\S+)")] private static partial Regex HostLine();
    [GeneratedRegex(@"account (\S+)")] private static partial Regex LoginLine();

    public static IReadOnlyList<string> SignedHosts(string said) => [.. HostLine().Matches(said).Select(m => m.Groups[1].Value).Distinct()];

    public static IReadOnlyList<string> Logins(string said) => [.. LoginLine().Matches(said).Select(m => m.Groups[1].Value).Distinct()];

    /// <summary>Linear says no to this key. Without a network nothing is known, and nothing is said.</summary>
    public static async Task<bool> LinearRefuses(string key)
    {
        try
        {
            using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(15) };
            using var ask = new HttpRequestMessage(HttpMethod.Post, "https://api.linear.app/graphql") { Content = new StringContent("""{"query":"{ viewer { id } }"}""", Encoding.UTF8, "application/json") };
            if (!ask.Headers.TryAddWithoutValidation("Authorization", key)) return true;
            using var answer = await http.SendAsync(ask);
            return (int)answer.StatusCode is 400 or 401;
        }
        catch (Exception e) when (e is HttpRequestException or TaskCanceledException) { return false; }
    }
}

/// <summary>What the daemon needs to write commits and review guides, sent 0.4 s after the last change.</summary>
public sealed class ReviewGuides(AppModel app)
{
    public const string On = "pref.sc.reviewGuides", ModelOn = "pref.sc.reviewModelOn", Model = "pref.sc.reviewModel", WriterOn = "pref.sc.writerModelOn", Writer = "pref.sc.writerModel", Instructions = "pref.sc.reviewInstructions";
    private int round;

    public TimeSpan Wait { get; init; } = TimeSpan.FromMilliseconds(400);

    public static bool Concerns(string key) => key is On or ModelOn or Model or WriterOn or Writer or Instructions;

    public async Task PushAsync()
    {
        var mine = ++round;
        await Task.Delay(Wait);
        if (mine != round) return;
        string? Of(string on, string model) => app.Prefs.Bool(on) && app.Prefs.Text(model) is { Length: > 0 } m ? m : null;
        var answer = await app.Core.RequestAsync("PUT", "/api/review-guides/settings",
            JsonSerializer.Serialize(new { enabled = app.Prefs.Bool(On), model = Of(ModelOn, Model), writerModel = Of(WriterOn, Writer), instructions = app.Prefs.Text(Instructions) }));
        if (!answer.Ok && app.Prefs.Bool(WriterOn) && app.Core.Connection == CoreConnection.Online) app.Toasts.Show(ToastKind.Error, Texts.Host_WriterFailed, answer.Failure);
    }
}
