using System.Text.Json;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Platform;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.SettingsPages;

/// <summary>Settings > Source control and issues (SourceControlSettingsPage). The simple interface has the GitHub account.</summary>
public sealed partial class SourceControlPage : UserControl
{
    private readonly AppServices services;
    private readonly Rows rows;
    private readonly HashSet<string> open = [];
    private readonly StackPanel hosts = new(), trackers = new(), version = new();
    private Dictionary<string, string>? found;
    private string git = "";
    private int round;

    public SourceControlPage(AppServices services)
    {
        this.services = services;
        rows = new Rows(services);
        IsTabStop = false;
        var app = new SettingsSection(rows.Advanced ? Texts.Host_App : Texts.Host_Account, Texts.Host_AppDetail, flush: true) { new GitHubAppCard(services) };
        if (!rows.Advanced) { Content = app; return; }
        Content = Kit.Column(0, rows.ScopeBar("source-control"), app,
            new SettingsSection(Texts.Host_Repositories)
            {
                rows.Pick("pref.sc.mergeMethod", Texts.Host_Merge, Texts.Host_MergeDetail, [new("last", Texts.Host_MergeLast), new("squash", Texts.Host_MergeSquash), new("merge", Texts.Host_MergeCommit), new("rebase", Texts.Host_MergeRebase)],
                    Texts.Host_MergeName, Texts.Host_MergeReset, 160),
            },
            version, hosts, trackers, Commits());
        rows.OnPref(this, k => k.StartsWith("pref.sc.", StringComparison.Ordinal), DrawHosts);
        Loaded += (_, _) => _ = ScanAsync();
        DrawVersion();
        DrawHosts();
    }

    private async Task ScanAsync()
    {
        var mine = ++round;
        (git, found) = ("", null);
        DrawVersion();
        DrawHosts();
        var all = SourceHosts.All.Where(h => h.Probe.Length > 0).ToList();
        var gitProbe = Task.Run(() => ConsoleProgram.Run("git", "--version"));
        var probes = await Task.WhenAll(all.Select(h => Task.Run(() => (h.Id, Said: SourceHosts.Probe(h)))));
        var version = await gitProbe;
        if (mine != round) return;
        git = version.Ok ? version.Output.Trim() : "-";
        found = probes.ToDictionary(p => p.Id, p => p.Said);
        DrawVersion();
        DrawHosts();
    }

    private void DrawVersion()
    {
        TextBlock State(string text) => Kit.Text(text, 14, "SettingsMuted");
        var there = git.StartsWith("git version", StringComparison.Ordinal);
        var section = new SettingsSection(Texts.Host_Version, accessory: SoftButton.OfIcon(AppIcon.Refresh, Texts.Host_Rescan, () => _ = ScanAsync(), 24, 14, "SettingsMuted").Id("fd.settings.sc.rescan"))
        {
            new SettingsRow("Git", git.Length == 0 ? Texts.Host_Checking : there ? git : "", git.Length == 0 ? null : State(there ? Texts.Host_Available : Texts.Host_Missing)),
            new SettingsRow("Jujutsu", Texts.Host_Jujutsu, State(Texts.Host_Soon)),
        };
        if (git.Length > 0 && !there && found is { Count: > 0 } && found.Values.All(v => v.Length == 0)) section.Add(new SettingsRow(Texts.Host_Nothing, Texts.Host_NothingDetail));
        version.Children.Clear();
        version.Children.Add(section);
    }

    private void DrawHosts()
    {
        var hidden = services.Prefs.Bool("pref.sc.hideAccounts");
        var eye = SoftButton.OfIcon(hidden ? AppIcon.EyeOff : AppIcon.Eye, hidden ? Texts.Host_Reveal : Texts.Host_Hide, () => services.Prefs.Set("pref.sc.hideAccounts", !hidden), 24, 14, "SettingsMuted").Named(Texts.Host_Toggle, "fd.settings.sc.hide");
        var list = new SettingsSection(Texts.Host_Providers, accessory: eye);
        var issues = new SettingsSection(Texts.Host_Trackers);
        foreach (var h in SourceHosts.All) (h.IsTracker ? issues : list).Add(Row(h, hidden));
        hosts.Children.Clear();
        hosts.Children.Add(list);
        trackers.Children.Clear();
        trackers.Children.Add(issues);
    }

    private StackPanel Row(SourceHost h, bool hidden)
    {
        var said = found?.GetValueOrDefault(h.Id) ?? "";
        var line = h.IsTracker ? Texts.Host_TrackerLine : found is null ? Texts.Host_Checking
            : h.Id == "github" && said.Length > 0 && !said.Contains("logged in", StringComparison.OrdinalIgnoreCase) ? Texts.Host_NotSigned.Fill(("name", h.Name), ("tool", "gh"))
            : said.Length > 0 ? hidden ? said.Split('\n')[0] : said : Texts.Host_NotThere.Fill(("hint", h.Hint));
        var shown = open.Contains(h.Id);
        var chevron = SoftButton.OfIcon(shown ? AppIcon.Collapse : AppIcon.Expand, Texts.Host_Details.Fill(("name", h.Name)), () =>
        {
            if (!open.Remove(h.Id)) open.Add(h.Id);
            DrawHosts();
        }, rest: "SettingsMuted").Id("fd.settings.sc.details." + h.Id).State(shown ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
        var offer = h.IsTracker ? null : Fields.Switch(services.Prefs.Bool("pref.sc.offer." + h.Id), v => services.Prefs.Set("pref.sc.offer." + h.Id, v), Texts.Host_Offer.Fill(("name", h.Name)));
        return Kit.Column(0, new SettingsRow(h.Name, line, Kit.Row(8, chevron, offer)), shown ? new HostDetails(services, h, said, hidden).Pad(12, 0, 12, 14) : null);
    }

    private SettingsSection Commits()
    {
        var guides = rows.Bool("pref.sc.reviewGuides");
        FrameworkElement Model(string title, string detail, string label, string onKey, string key)
        {
            var on = rows.Bool(onKey);
            return new SettingsStackRow(title, detail, Rows.When(new Border { HorizontalAlignment = HorizontalAlignment.Left, Child = ModelMenu.Make(services, rows.Text(key), title, [("", Texts.Defaults_None)], width: 280) }, on, on.Get),
                Rows.Live(on, (v, set) => Fields.Switch(v, set, label)));
        }
        var instructions = rows.Text("pref.sc.reviewInstructions");
        var section = new SettingsSection(Texts.Host_Commits)
        {
            rows.Switch(guides, Texts.Host_Guides, Texts.Host_GuidesDetail, Texts.Host_GuidesName),
            Model(Texts.Host_Writer, Texts.Host_WriterDetail, Texts.Host_WriterName, ReviewGuides.WriterOn, ReviewGuides.Writer),
            Rows.When(Model(Texts.Host_Review, Texts.Host_ReviewDetail, Texts.Host_ReviewName, ReviewGuides.ModelOn, ReviewGuides.Model), guides, guides.Get),
            Rows.When(new SettingsStackRow(Texts.Host_Instructions, Texts.Host_InstructionsDetail,
                Rows.Live(instructions, (v, set) => Fields.Area(v, Texts.Host_InstructionsExample, 80, Texts.Host_Instructions).Commit(set, autosave: true))), guides, guides.Get),
        };
        var push = new ReviewGuides(services);
        rows.OnPref(section, ReviewGuides.Concerns, () => _ = push.PushAsync());
        return section;
    }
}

/// <summary>What a host needs beside its program: hosts, account, token of the user (SourceHostDetails).</summary>
public sealed partial class HostDetails : UserControl
{
    public HostDetails(AppServices services, SourceHost h, string said, bool hidden)
    {
        IsTabStop = false;
        var prefs = services.Prefs;
        TextBlock Muted(string text) => Kit.Text(text, 12.5, "SettingsMuted", wrap: true);
        var column = Kit.Column(10, Muted(h.Hint).With(t => t.IsTextSelectionEnabled = true));
        Content = column;
        string hostKey = "pref.sc.tokenHost." + h.Id, accountKey = "pref.sc.account." + h.Id;
        var host = prefs.Text(hostKey) is { Length: > 0 } own ? own : h.Host;

        if (!h.IsTracker && said.Length > 0)
        {
            foreach (var name in SourceHosts.SignedHosts(said))
            {
                var key = $"pref.sc.hostEnabled.{h.Id}.{name}";
                column.Children.Add(Kit.Line(8, ("*", Kit.Text(name, 12, "SettingsStrong", FontWeights.Medium)), ("Auto", Fields.Switch(prefs.Bool(key), v => prefs.Set(key, v), Texts.Host_Use.Fill(("name", h.Name), ("host", name))))));
            }
            var logins = SourceHosts.Logins(said);
            var chosen = prefs.Text(accountKey);
            var active = logins.Count == 0 ? Texts.Host_ActivePlain.Fill(("name", h.Name)) : Texts.Host_Active.Fill(("name", h.Name), ("account", hidden ? Texts.Host_Hidden : logins[0]));
            List<PickerOption> options = [new("", active), .. logins.Select((l, i) => new PickerOption(l, hidden ? Texts.Host_AccountN.Fill(("n", i + 1)) : Texts.Host_AccountNamed.Fill(("n", i + 1), ("login", l))))];
            var picker = Rows.Wide(Fields.Picker(chosen, options, v => prefs.Set(accountKey, v), Texts.Host_AccountFor.Fill(("name", h.Name), ("host", host)), false), 240);
            ((Control)picker).IsEnabled = prefs.Bool($"pref.sc.hostEnabled.{h.Id}.{host}");
            column.Children.Add(Kit.Line(8, ("*", Kit.Text(Texts.Host_AccountRow, 13, "SettingsStrong")), ("Auto", picker)));
            if (chosen.Length > 0 && !logins.Contains(chosen))
            {
                column.Children.Add(Kit.Line(8, ("*", Kit.Text(Texts.Host_Gone.Fill(("cli", h.Cli)), 12, "Amber", wrap: true)), ("Auto", SoftButton.Action(Texts.Host_UseActive, () => prefs.Set(accountKey, ""), height: 24))));
            }
            else if (logins.Count == 0 && h.Id != "origin") column.Children.Add(Muted(Texts.Host_SignInFirst.Fill(("command", h.Login))));
            column.Children.Add(Kit.Line(10, ("*", Kit.Rule("SettingsHairline").With(r => r.VerticalAlignment = VerticalAlignment.Center)), ("Auto", Kit.Text(Texts.Host_OwnCredentials, 12, "SettingsMuted")), ("*", Kit.Rule("SettingsHairline").With(r => r.VerticalAlignment = VerticalAlignment.Center))));
        }
        column.Children.Add(Credentials(services, h, host, hostKey, Muted));
    }

    private static StackPanel Credentials(AppServices services, SourceHost h, string host, string hostKey, Func<string, TextBlock> muted)
    {
        var column = new StackPanel { Spacing = 10 };
        var rejected = false;
        var adding = false;
        string Key(string at) => $"sc.token.{h.Id}.{at}";
        void Draw()
        {
            column.Children.Clear();
            var saved = CredentialVault.Has(Key(host));
            if (h.IsTracker)
            {
                column.Children.Add(Kit.Row(8, muted(Texts.Host_StoredHere), h.TokenPage.Length == 0 ? null : SoftButton.Ghost(Texts.Host_CreateOne, () => services.OpenLink($"https://{host}{h.TokenPage}"), AppIcon.Open, text: "Accent"),
                    !rejected ? null : Kit.Box(Kit.Text(Texts.Host_Rejected, 11, "Fg", FontWeights.Medium).With(t => t.Foreground = Tokens.Fixed(0xFFFFFF)), radius: 9, padding: new Thickness(8, 1, 8, 1)).With(b => b.Background = Tokens.Fixed(0xDC2626))));
            }
            else
            {
                column.Children.Add(Kit.Row(8, muted(Texts.Host_CreateToken), h.TokenPage.Length == 0 || host.Length == 0 ? null : SoftButton.Ghost(Texts.Host_CreateTokenLink, () => services.OpenLink($"https://{host}{h.TokenPage}"), AppIcon.Open, text: "Accent")));
            }
            var where = Fields.Text(host, Texts.Host_HostField, 160, label: Texts.Host_HostField).Commit(v => { host = v.Trim(); services.Prefs.Set(hostKey, host); Draw(); });
            var token = Secret(200, saved ? Texts.Host_SavedToken : Texts.Host_Token, Texts.Host_Token);
            var save = SoftButton.Action(Texts.Host_Save, prominent: true).With(b => b.IsEnabled = false).Id("fd.settings.sc.saveToken." + h.Id);
            token.PasswordChanged += (_, _) => save.IsEnabled = token.Password.Trim().Length > 0;
            save.Does(async () =>
            {
                var typed = token.Password.Trim();
                CredentialVault.Set(Key(host), typed);
                Draw();
                if (h.Id == "linear" && await SourceHosts.LinearRefuses(typed)) { rejected = true; Draw(); } else rejected = false;
            });
            var remove = SoftButton.Action(Texts.Host_Remove, () => { CredentialVault.Set(Key(host), ""); rejected = false; Draw(); }).With(b => b.IsEnabled = saved);
            column.Children.Add(Kit.Row(8, where, token, save, remove));
            column.Children.Add(muted(saved ? Texts.Host_SavedFor.Fill(("host", host)) : Texts.Host_NoToken.Fill(("variable", h.Variable), ("cli", h.Cli))));
            if (h.IsTracker && saved) More();
        }

        void More()
        {
            var countKey = "pref.sc.extraAccounts." + h.Id;
            var count = (int)services.Prefs.Number(countKey);
            string Extra(int n) => $"{Key(host)}.{n}";
            for (var i = 2; i < count + 2; i++)
            {
                var n = i;
                column.Children.Add(Kit.Line(8, ("*", Kit.Text(Texts.Host_AccountN.Fill(("n", n)), 13, "SettingsStrong")), ("Auto", SoftButton.Action(Texts.Host_Remove, () =>
                {
                    // Those after it move up, so that the numbers have no hole.
                    for (var at = n; at < count + 1; at++) CredentialVault.Set(Extra(at), CredentialVault.Get(Extra(at + 1)));
                    CredentialVault.Set(Extra(count + 1), "");
                    services.Prefs.Set(countKey, count - 1);
                }, height: 24))));
            }
            if (!adding)
            {
                column.Children.Add(new SettingsRow(Texts.Host_Another, Texts.Host_AnotherDetail.Fill(("name", h.Name)), SoftButton.Action(Texts.Host_AddAccount, () => { adding = true; Draw(); }, icon: AppIcon.Add)).Pad(-12, 0, -12, 0));
                return;
            }
            var name = Texts.Host_NewToken.Fill(("name", h.Name));
            var token = Secret(240, name, name);
            var add = SoftButton.Action(Texts.Host_AddAccount, () =>
            {
                adding = false;
                CredentialVault.Set(Extra(count + 2), token.Password.Trim());
                services.Prefs.Set(countKey, count + 1);
            }, prominent: true).With(b => b.IsEnabled = false);
            token.PasswordChanged += (_, _) => add.IsEnabled = token.Password.Trim().Length > 0;
            column.Children.Add(Kit.Row(8, token, add, SoftButton.Action(Texts.Host_Cancel, () => { adding = false; Draw(); })));
            column.Children.Add(muted(Texts.Host_ForNew.Fill(("name", h.Name))));
        }
        Draw();
        return column;
    }

    internal static PasswordBox Secret(double width, string example, string label) =>
        new PasswordBox { Width = width, PlaceholderText = example, Height = 28, MinHeight = 28, CornerRadius = new CornerRadius(8), Padding = new Thickness(11, 3, 8, 0), FontSize = 13 }.Named(label);
}

/// <summary>The sign-in of Fondation's own GitHub App (GitHubAppSignInCard). The state and the calls are the core's.</summary>
public sealed partial class GitHubAppCard : UserControl
{
    private readonly AppServices services;
    private readonly GitHubAppModel? model;
    private bool configuring, waiting;

    public GitHubAppCard(AppServices services)
    {
        this.services = services;
        IsTabStop = false;
        if (services.Core.Native is { } client)
        {
            model = new GitHubAppModel(client);
            Loaded += (_, _) => _ = LoadAsync();
        }
        Draw();
    }

    private async Task LoadAsync()
    {
        var pending = await model!.Load();
        Draw();
        // A sign-in begun on another device goes on here.
        if (pending) await WaitAsync();
    }

    private async Task WaitAsync()
    {
        if (waiting) return;
        waiting = true;
        try { await model!.Wait(); }
        finally { waiting = false; }
        Draw();
    }

    private async Task SignInAsync()
    {
        var start = model!.SignIn();
        Draw();
        var pending = await start;
        if (model.View().prompt is { } p) services.Copy(p.userCode, "");
        Draw();
        if (pending) await WaitAsync();
    }

    private void Draw()
    {
        var view = model?.View();
        var app = view?.status;
        SoftButton Pill(string text, AppIcon icon, Action run, string id, bool prominent = false) => SoftButton.Action(text, run, prominent, icon: icon).Id("fd.settings.github." + id);
        var configure = app is null ? null : Pill(configuring ? Texts.Host_Close : Texts.Host_Configure, AppIcon.Settings, () => { configuring = !configuring; Draw(); }, "configure");
        var column = Kit.Column(14, Kit.Line(10, ("Auto", Kit.Icon(AppIcon.Account, 17, "SettingsStrong")),
            ("*", Kit.Column(2, Kit.Text(app?.appName is { Length: > 0 } name ? name : Texts.Host_App, 15, "SettingsStrong", FontWeights.SemiBold), Kit.Text(Texts.Host_AppLine, 12, "SettingsMuted", wrap: true))),
            ("Auto", app is null ? new ProgressRing { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0 } : Kit.Text(view!.cardValue, 12, "SettingsMuted", FontWeights.Medium).Id("fd.settings.github.state"))));
        if (app is not null && view is not null)
        {
            if (!app.configured)
            {
                column.Children.Add(Kit.Row(6, Kit.Icon(AppIcon.Warning, 14, "Amber"), Kit.Text(Texts.Host_NotConfigured, 13, "SettingsStrong", FontWeights.SemiBold)));
                column.Children.Add(Kit.Text(Texts.Host_NotConfiguredDetail.Fill(("fallback", view.fallbackText)), 12.5, "SettingsMuted", wrap: true));
                column.Children.Add(Kit.Row(8, Pill(Texts.Host_Guide, AppIcon.Info, () => _ = GuideAsync(), "guide"), configure));
            }
            else if (app.signedIn)
            {
                column.Children.Add(Kit.Row(6, Kit.Icon(AppIcon.CheckCircle, 14, "Done"), Kit.Text(app.login is { Length: > 0 } login ? Texts.Host_SignedAs.Fill(("login", login)) : Texts.Host_Signed, 13, "SettingsStrong", FontWeights.SemiBold)));
                column.Children.Add(Kit.Text(Texts.Host_SignedDetail, 12.5, "SettingsMuted", wrap: true));
                column.Children.Add(Kit.Line(8, ("*", Kit.Row(8, app.installUrl is { Length: > 0 } url ? Pill(Texts.Host_Install, AppIcon.People, () => services.OpenLink(url), "install") : null,
                    Pill(Texts.Host_Manage, AppIcon.Open, () => services.OpenLink("https://github.com/settings/apps/authorizations"), "manage"))),
                    ("Auto", SoftButton.Action(Texts.Host_SignOut, async () => { await model!.SignOut(); Draw(); }, destructive: true).Id("fd.settings.github.signOut"))));
            }
            else if (view.prompt is { } prompt)
            {
                column.Children.Add(Kit.Text(prompt.userCode, 30, "SettingsStrong", FontWeights.SemiBold, mono: true).With(t => t.IsTextSelectionEnabled = true));
                column.Children.Add(Kit.Text(Texts.Host_EnterCode.Fill(("app", app.appName)), 12.5, "SettingsMuted", wrap: true));
                column.Children.Add(Kit.Row(8, Pill(Texts.Host_CopyOpen, AppIcon.Open, () => { services.Copy(prompt.userCode, ""); services.OpenLink(prompt.verificationUri); }, "open", true).Named(Texts.Host_CopyOpenName),
                    Pill(Texts.Host_Copy, AppIcon.Copy, () => services.Copy(prompt.userCode, ""), "copy"), new ProgressRing { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0 }.Named(Texts.Host_Waiting),
                    Pill(Texts.Host_Cancel, AppIcon.Close, () => _ = CancelAsync(), "cancel")));
            }
            else
            {
                column.Children.Add(Kit.Line(8, ("*", Pill(view.starting ? Texts.Host_Starting : Texts.Host_SignIn, AppIcon.Key, () => _ = SignInAsync(), "signIn", true).With(b => { b.IsEnabled = !view.starting; b.HorizontalAlignment = HorizontalAlignment.Left; })), ("Auto", configure)));
            }
            if (configuring && !app.signedIn) column.Children.Add(Form(app));
            if (view.alert is { } alert) column.Children.Add(new InlineError(alert.title, alert.message).With(e => e.Tapped += (_, _) => { model!.DismissAlert(); Draw(); }));
        }
        Content = Kit.Box(column, "GroupFill", "GroupBorder", 14, new Thickness(16));
    }

    private async Task CancelAsync()
    {
        await model!.Cancel();
        Draw();
    }

    private StackPanel Form(GitHubAppStatus app)
    {
        TextBox Box(string value, string example, bool mono, string label, string id) => Fields.Text(value, example, 320, mono, label: label).Id("fd.settings.github." + id);
        TextBox client = Box(app.clientId, "Iv23li…", true, Texts.Host_ClientId, "clientId"), slug = Box(app.slug, "fondation-for-github", true, Texts.Host_Slug, "slug"),
            name = Box(app.configured ? app.appName : "", "Fondation for GitHub", false, Texts.Host_AppName, "name");
        var problem = Sheets.Problem();
        var save = SoftButton.Action(Texts.Host_Save, async () =>
        {
            var error = await model!.SaveConfig(client.Text.Trim(), slug.Text.Trim(), name.Text.Trim());
            if (error is not null) { problem.Say(error); return; }
            configuring = false;
            Draw();
        }, prominent: true, icon: AppIcon.Check).Id("fd.settings.github.save");
        save.HorizontalAlignment = HorizontalAlignment.Right;
        return Kit.Column(10, Sheets.Field(Texts.Host_ClientId, client), Sheets.Field(Texts.Host_Slug, slug), Sheets.Field(Texts.Host_AppName, name), problem, save);
    }

    private async Task GuideAsync()
    {
        var guide = await model!.Guide();
        Sheets.Show(services, close => Sheets.Frame(560, Texts.Host_GuideTitle, "", new Markdown.MarkdownView(new Markdown.MarkdownContext(services, "", ""), 13).With(m => m.Set(guide ?? Texts.Host_GuideFailed, false)),
            SoftButton.Action(Texts.Host_Done, close, prominent: true).Id("fd.settings.sheet.done")).With(f => { f.MinHeight = 420; f.MaxHeight = 620; }));
    }
}
