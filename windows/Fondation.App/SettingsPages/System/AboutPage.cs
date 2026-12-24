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
using Microsoft.UI.Xaml.Media.Imaging;
using uniffi.fondation_client_core;

namespace Fondation.App.SettingsPages;

/// <summary>Settings > About (AboutSettingsPage): the version, the phones, the advanced interface, the legal texts.</summary>
public sealed partial class AboutPage : UserControl
{
    /// <summary>Rows of other areas in the section "App": what is new, the updates of the app.</summary>
    public static List<Func<AppServices, UIElement>> More { get; } = [];

    public static string AppVersion => typeof(AboutPage).Assembly.GetName().Version?.ToString(3) ?? "?";

    public AboutPage(AppServices services)
    {
        IsTabStop = false;
        var rows = new Rows(services);
        var app = new SettingsSection(Texts.About_App) { new OrganizationRow(services), Version(services, rows.Advanced) };
        foreach (var make in More) app.Add(make(services));
        app.Add(new SettingsRow(Texts.About_Mobile, Texts.About_MobileDetail, Kit.Row(8,
            SoftButton.Action(Texts.About_Apple, () => Pair(services, Texts.About_Apple), icon: AppIcon.Device).Id("fd.settings.pair.apple"),
            SoftButton.Action(Texts.About_Android, () => Pair(services, Texts.About_Android), icon: AppIcon.Device).Id("fd.settings.pair.android"))));
        if (rows.Advanced && services.Registry.OverlayOf(OverlayIds.Welcome) is not null)
        {
            app.Add(new SettingsRow(Texts.About_Welcome, Texts.About_WelcomeDetail, SoftButton.Action(Texts.About_Open, () =>
            {
                services.Shell.Overlays.Close(OverlayIds.Settings);
                services.Shell.Overlays.Show(OverlayIds.Welcome);
            })));
        }
        var mode = rows.Text(SettingsNavViewModel.ModeKey).As(m => m == "advanced", on => on ? "advanced" : "simple");
        app.Add(new SettingsRow(Texts.Settings_ShowAdvanced, Texts.Settings_ShowAdvancedDetail,
            Rows.Live(mode, (v, set) => Fields.Switch(v, set, Texts.Settings_ShowAdvanced).Id("fd.settings.advanced"))));
        if (rows.Advanced) app.Add(new CommandLineRow(services));
        Content = Kit.Column(0, app,
            new SettingsSection(Texts.About_Legal)
            {
                new SettingsRow(Texts.About_Privacy, Texts.About_PrivacyDetail, SoftButton.Action(Texts.About_ViewPolicy, () => Privacy(services)).Id("fd.settings.privacy")),
                new SettingsRow(Texts.About_Licenses, Texts.About_LicensesDetail, SoftButton.Action(Texts.About_ViewLicenses, () => Licenses(services)).Id("fd.settings.licenses")),
            },
            new PairedDevices(services));
    }

    private static SettingsRow Version(AppServices services, bool advanced)
    {
        var text = Kit.Text(AppVersion, 11, "SettingsMuted", mono: true);
        if (!advanced) return new(Texts.About_Version, Texts.About_VersionDetail, extra: text);
        var machine = services.Facts.Machine;
        var copy = new SoftButton { MinHeight = 16, Padding = new Thickness(4, 0, 4, 0), CornerRadius = new CornerRadius(4), Content = text }.Colors(null, "SettingsFill")
            .Tip(Texts.About_VersionTip.Fill(("daemon", machine?.Version ?? "?"), ("protocol", machine?.Protocol ?? 0))).Named(Texts.About_VersionName, "fd.settings.version")
            .Does(() => { if (services.Copy(AppVersion, "")) text.Text = Texts.About_Copied; });
        return new(Texts.About_Version, Texts.About_VersionDetail, extra: copy);
    }

    /// <summary>A code to scan with the phone: the pairing address of this machine.</summary>
    private static void Pair(AppServices services, string title) => Sheets.Show(services, close =>
    {
        var place = new Border { Width = 200, Height = 200, Child = new ProgressRing { Width = 20, Height = 20 }, HorizontalAlignment = HorizontalAlignment.Center };
        _ = Load();
        return Sheets.Frame(300, title, "", Kit.Column(12, place, Kit.Text(Texts.About_Scan, 13, "SettingsStrong").With(t => t.HorizontalAlignment = HorizontalAlignment.Center)),
            SoftButton.Action(Texts.About_Done, close, prominent: true).Id("fd.settings.sheet.done"));
        async Task Load()
        {
            var uri = (await services.Core.GetAsync("/api/pair")).Json is { } j && j.TryGetProperty("uri", out var u) ? u.GetString() : null;
            place.Child = uri is null ? Kit.Text(Texts.About_NoPairing, 12, "ErrorText", wrap: true) : (await QrCode.MakeAsync(uri, 200)).Named(Texts.About_Qr, "fd.settings.pairing.uri").With(q => q.IsTabStop = false);
        }
    });

    private static void Privacy(AppServices services)
    {
        var policy = Rust.PrivacyPolicy(PrivacyPlatform.Windows);
        TextBlock Words(string text) => Kit.Text(text, 13, "SettingsMuted", wrap: true).With(t => t.IsTextSelectionEnabled = true);
        var body = Kit.Column(18, [Words(policy.summary), .. policy.sections.Select(s =>
            Kit.Column(6, [Kit.Row(8, Symbol(s.symbol), Kit.Text(s.title, 14, "SettingsStrong", FontWeights.SemiBold).Heading(2)), .. s.paragraphs.Select(Words)]))]);
        Sheets.Show(services, close => Sheets.Frame(560, Texts.About_Privacy, policy.updated, body, SoftButton.Action(Texts.About_Done, close, prominent: true).Id("fd.settings.sheet.done")).With(f => f.MaxHeight = 640));
    }

    private static FluentIcons.WinUI.SymbolIcon Symbol(string name)
    {
        var (symbol, variant) = SfSymbols.Of(name);
        return new() { Symbol = symbol, IconVariant = variant, FontSize = 15, Foreground = Tokens.Brush("SettingsStrong") };
    }

    private static void Licenses(AppServices services)
    {
        var list = new StackPanel { Spacing = 14 };
        var none = Kit.Text(Texts.About_LicensesNone, 13, "SettingsMuted").Shown(false);
        var all = Notices.Read(out var problem);
        var search = Fields.Text("", Texts.About_LicensesSearch, double.NaN).Id("fd.settings.licenses.search");
        void Fill()
        {
            var q = search.Text.Trim();
            list.Children.Clear();
            foreach (var n in all.Where(n => q.Length == 0 || n.Name.Contains(q, StringComparison.CurrentCultureIgnoreCase) || n.License.Contains(q, StringComparison.CurrentCultureIgnoreCase)))
            {
                list.Children.Add(Kit.Column(2, Kit.Row(8, Kit.Text(n.Name, 13, "SettingsStrong", FontWeights.Medium), Kit.Text(n.License, 11, "SettingsMuted", mono: true)),
                    n.Notice.Length == 0 ? null : Kit.Text(n.Notice, 12, "SettingsMuted", wrap: true).With(t => t.IsTextSelectionEnabled = true)));
            }
            none.Shown(list.Children.Count == 0);
        }
        search.TextChanged += (_, _) => Fill();
        Fill();
        Sheets.Show(services, close => Sheets.Frame(520, Texts.About_Licenses, "", problem.Length > 0 ? new EmptyState(Texts.About_LicensesFailed, problem) : Kit.Column(12, search, none, list),
            SoftButton.Action(Texts.About_Done, close, prominent: true).Id("fd.settings.sheet.done")).With(f => f.MaxHeight = 520));
    }
}

/// <summary>A notice of <c>Assets/OpenSourceNotices.json</c>.</summary>
public sealed record NoticeEntry(string Name, string License, string Notice);

public static class Notices
{
    /// <summary>The notices beside the app; what is wrong with the file in <paramref name="problem"/>.</summary>
    public static IReadOnlyList<NoticeEntry> Read(out string problem)
    {
        problem = "";
        try
        {
            using var doc = JsonDocument.Parse(File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Assets", "OpenSourceNotices.json")));
            var all = new List<NoticeEntry>();
            foreach (var e in doc.RootElement.EnumerateArray())
            {
                if (e.ValueKind != JsonValueKind.Object) { problem = Texts.About_LicensesEntry.Fill(("n", all.Count + 1)); return []; }
                string Text(string key) => e.TryGetProperty(key, out var v) ? v.GetString() ?? "" : "";
                all.Add(new(Text("name"), Text("license"), Text("notice")));
            }
            return all;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException or InvalidOperationException) { problem = Texts.About_LicensesBad; return []; }
    }
}

/// <summary>A picture to scan, black on white whatever the theme.</summary>
internal static class QrCode
{
    public static async Task<ContentControl> MakeAsync(string text, double size)
    {
        var png = await Task.Run(() =>
        {
            using var data = QRCoder.QRCodeGenerator.GenerateQrCode(text, QRCoder.QRCodeGenerator.ECCLevel.M);
            return new QRCoder.PngByteQRCode(data).GetGraphic(8);
        });
        var picture = new BitmapImage();
        using var stream = new MemoryStream(png);
        await picture.SetSourceAsync(stream.AsRandomAccessStream());
        return new ContentControl { Width = size, Height = size, Content = new Image { Source = picture, Width = size, Height = size } };
    }
}

/// <summary>"This environment is managed by": only when a policy of an organization is in force (ManagedOrganizationRow).</summary>
public sealed partial class OrganizationRow : UserControl
{
    public OrganizationRow(AppServices services)
    {
        IsTabStop = false;
        this.Shown(false);
        void Draw()
        {
            if (services.Policy.Summary is not { } policy || Rust.PolicyOrganization(policy) is not { } name) { this.Shown(false); return; }
            Content = new SettingsRow(Texts.About_Organization, Texts.About_OrganizationDetail.Fill(("org", name)),
                policy.supportUrl is { Length: > 0 } url ? SoftButton.Action(Texts.About_GetHelp, () => services.OpenLink(url)) : null);
            this.Shown(true);
        }
        this.While(() => services.Policy.Changed += Draw, () => services.Policy.Changed -= Draw);
        _ = services.Policy.LoadAsync();
        Draw();
    }
}

/// <summary>What the policy of an organization forbids, in its words, above the settings it concerns (ManagedPolicyNote).</summary>
public sealed partial class PolicyNote : UserControl
{
    public PolicyNote(AppServices services, string capability)
    {
        IsTabStop = false;
        void Draw()
        {
            var said = services.Policy.Summary is { } p ? Rust.PolicyDenial(p, capability) : null;
            Content = said is null ? null : Kit.Row(8, Kit.Icon(AppIcon.Lock, 13, "SettingsMuted"), Kit.Text(said, 12.5, "SettingsMuted", wrap: true)).Pad(12, 0, 12, 12);
        }
        this.While(() => services.Policy.Changed += Draw, () => services.Policy.Changed -= Draw);
        _ = services.Policy.LoadAsync();
        Draw();
    }
}

/// <summary>The program fondationd for a terminal of this account (CliCommandRow).</summary>
public sealed partial class CommandLineRow : UserControl
{
    public CommandLineRow(AppServices services)
    {
        IsTabStop = false;
        _ = LookAsync(null);

        async Task LookAsync(Func<string?>? act)
        {
            var (state, error) = await Task.Run(() => { var e = act?.Invoke(); return (CommandLine.Look(), e); });
            var detail = error is not null ? $"{Texts.About_Wrong} {error}"
                : state.Other is { } other ? Texts.About_CommandOther.Fill(("path", other))
                : !state.Installed ? state.Source is null ? Texts.About_CommandMissing : Texts.About_CommandDetail
                : (state.OnPath ? Texts.About_CommandInstalled : Texts.About_CommandNoPath).Fill(("path", CommandLine.Link));
            if (error is not null) services.Log($"fondationd command: {error}");
            void Do(Func<string?> run) => _ = LookAsync(run);
            Content = new SettingsRow(Texts.About_Command, detail, Kit.Row(8,
                state.Installed ? null : SoftButton.Action(Texts.About_Install, () => Do(CommandLine.Install)).With(b => b.IsEnabled = state.Source is not null).Id("fd.settings.command.install"),
                state.Installed && !state.OnPath ? SoftButton.Action(Texts.About_AddPath, () => Do(CommandLine.AddToPath)) : null,
                state.Installed ? SoftButton.Action(Texts.About_Remove, () => Do(CommandLine.Remove)).Id("fd.settings.command.remove") : null));
        }
    }
}

/// <summary>The devices that joined with a link, and the end of their access (PairedClientsSettingsSection).</summary>
public sealed partial class PairedDevices : UserControl
{
    private readonly AppServices services;
    private readonly SettingsSection section;

    public PairedDevices(AppServices services)
    {
        this.services = services;
        IsTabStop = false;
        section = new(Texts.Paired_Title, Texts.Paired_Detail, accessory: SoftButton.Action(Texts.Paired_Refresh, () => _ = LoadAsync(), height: 24, icon: AppIcon.Refresh).Id("fd.settings.paired.refresh"));
        section.Add(new SettingsRow(Texts.Paired_Loading));
        Content = section;
        Loaded += (_, _) => _ = LoadAsync();
    }

    private async Task LoadAsync()
    {
        var answer = await services.Core.RunAsync(Rust.PairedClientsPlan());
        List<PairedClient>? list = null;
        try { if (answer.Ok) list = Rust.PairedClients(answer.Body); }
        catch (LogicException) { }
        section.Clear();
        if (list is null) { section.Add(new SettingsRow(Texts.Paired_Failed)); return; }
        if (list.Count == 0) { section.Add(new SettingsRow(Texts.Paired_None, Texts.Paired_NoneDetail)); return; }
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        foreach (var c in list.OrderByDescending(c => c.createdAtMs))
        {
            var used = c.lastUsedMs is { } at ? Texts.Paired_Used.Fill(("access", c.access), ("time", Ago.Long(at, now))) : Texts.Paired_Unused.Fill(("access", c.access));
            section.Add(new SettingsRow(c.label, used, SoftButton.Action(Texts.Paired_Revoke, height: 24)
                .Confirm(Texts.Paired_RevokeTitle.Fill(("label", c.label)), Texts.Paired_RevokeMessage, () => _ = RevokeAsync(c.id), Texts.Paired_Revoke, true)).Id("fd.settings.pairedClient." + c.id));
        }
    }

    private async Task RevokeAsync(string id)
    {
        var answer = await services.Core.RunAsync(Rust.RevokePairedClientPlan(id));
        if (!answer.Ok) services.Toasts.Show(ToastKind.Error, Texts.Paired_RevokeFailed, Texts.Paired_RevokeFailedDetail);
        await LoadAsync();
    }
}
