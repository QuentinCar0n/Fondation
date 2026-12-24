using Fondation.App.Browser;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.SettingsPages;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Windows.System;

namespace Fondation.App.BrowserViews;

/// <summary>Settings > Browser (BrowserSettingsPage). The rows the Mac hides (floating preview, keys and mouse in recordings) are not built.</summary>
public sealed partial class BrowserSettingsPage : UserControl
{
    private const string Viewport = "pref.browser.defaultViewport", Wide = "pref.browser.defaultViewportW", High = "pref.browser.defaultViewportH", Links = "pref.browser.openLinksIn", Engine = "pref.browser.searchEngine",
        SearchUrl = "pref.browser.searchURL", Zoom = "pref.browser.defaultZoom", Look = "pref.browser.defaultAppearance", Rate = "pref.browser.recordingFps";

    private static readonly string[] Zooms = [".25", ".33", ".5", ".67", ".75", ".8", ".9", "1", "1.1", "1.25", "1.5", "1.75", "2", "2.5", "3", "4", "5"];

    private static readonly (string Id, string Label, int Width, int Height)[] Presets =
    [
        ("iphone-se", "iPhone SE", 375, 667), ("iphone-xr", "iPhone XR", 414, 896), ("iphone-12-pro", "iPhone 12 Pro", 390, 844), ("iphone-14-pro-max", "iPhone 14 Pro Max", 430, 932), ("pixel-7", "Pixel 7", 412, 915),
        ("samsung-galaxy-s8-plus", "Samsung Galaxy S8+", 360, 740), ("samsung-galaxy-s20-ultra", "Samsung Galaxy S20 Ultra", 412, 915), ("ipad-mini", "iPad Mini", 768, 1024), ("ipad-air", "iPad Air", 820, 1180), ("ipad-pro", "iPad Pro", 1024, 1366),
        ("surface-pro-7", "Surface Pro 7", 912, 1368), ("surface-duo", "Surface Duo", 540, 720), ("galaxy-z-fold-5", "Galaxy Z Fold 5", 344, 882), ("asus-zenbook-fold", "Asus Zenbook Fold", 853, 1280),
        ("samsung-galaxy-a51-71", "Samsung Galaxy A51/71", 412, 914), ("nest-hub", "Nest Hub", 1024, 600),
    ];

    private readonly AppServices services;
    private readonly BrowserProfiles profiles;
    private readonly ContentControl list = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };

    public BrowserSettingsPage(AppServices services)
    {
        this.services = services;
        profiles = services.BrowserProfiles!;
        IsTabStop = false;
        var rows = new Rows(services);
        var access = new ScopedValue(services, "agentBrowserAccess", "true");
        this.While(() => services.Scope.Changed += Load, () => services.Scope.Changed -= Load);
        Loaded += (_, _) => Load();
        void Load() => _ = access.LoadAsync();

        var add = SoftButton.Action(Texts.BrowserSet_Add, icon: AppIcon.Add).Id("fd.settings.browser.add");
        add.Does(() => AddMenu(add));
        rows.OnPref(list, k => k is BrowserProfiles.ListKey or BrowserProfiles.DefaultKey, Profiles);
        Profiles();

        var engine = rows.Text(Engine);
        var url = Fields.Text(services.Prefs.Text(SearchUrl), Texts.BrowserSet_UrlExample, double.NaN, true, label: Texts.BrowserSet_Url).Id("fd.settings.browser.template");
        var help = Kit.Text("", 13, "SettingsMuted", wrap: true);
        void Valid() => help.Text = Rust.IsSearchTemplate(url.Text) ? Texts.BrowserSet_UrlGood : Texts.BrowserSet_UrlBad;
        url.TextChanged += (_, _) => Valid();
        url.Commit(v => services.Prefs.Set(SearchUrl, v), autosave: true);
        Valid();
        var custom = Rows.When(new Border { Child = Kit.Column(8, Kit.Text(Texts.BrowserSet_Url, 14, "SettingsStrong"), help, url), Padding = new Thickness(12, 10, 12, 10) }, engine, () => services.Prefs.Text(Engine) == "custom");

        Content = Kit.Column(0, rows.ScopeBar("browser"),
            new SettingsSection(Texts.BrowserSet_Access) { rows.Switch(rows.Machine(access).As(j => j == "true", on => on ? "true" : "false"), Texts.BrowserSet_Agent, Texts.BrowserSet_AgentDetail, extra: new InheritanceMark(services, access)) },
            new PolicyNote(services, "browserCookieImport").Pad(4, -12, 4, 12),
            new SettingsSection(Texts.BrowserSet_Browsing)
            {
                new SettingsStackRow(Texts.BrowserSet_Profiles, Texts.BrowserSet_ProfilesDetail, list, add),
                rows.Pick(Links, Texts.BrowserSet_Links, Texts.BrowserSet_LinksDetail, [new("system", Texts.BrowserSet_System), new("app", Texts.BrowserSet_App)], reset: Texts.BrowserSet_LinksReset, width: 190),
                rows.Pick(engine, Texts.BrowserSet_Engine, Texts.BrowserSet_EngineDetail, [new("duckduckgo", "DuckDuckGo"), new("google", "Google"), new("bing", "Bing"), new("kagi", "Kagi"), new("custom", Texts.BrowserSet_Custom)], width: 160),
                custom,
                SettingsStackRow.Advanced(
                    new SettingsRow(Texts.BrowserSet_Viewport, Texts.BrowserSet_ViewportDetail, Size(rows)),
                    rows.Pick(Zoom, Texts.BrowserSet_Zoom, Texts.BrowserSet_ZoomDetail, [.. Zooms.Select(z => new PickerOption(z, $"{(int)(double.Parse(z, System.Globalization.CultureInfo.InvariantCulture) * 100 + 0.5)}%"))], width: 128),
                    rows.Pick(Look, Texts.BrowserSet_Look, Texts.BrowserSet_LookDetail, [new("system", Texts.BrowserSet_LookSystem), new("light", Texts.BrowserSet_LookLight), new("dark", Texts.BrowserSet_LookDark)], reset: Texts.BrowserSet_LookReset)),
            },
            new SettingsSection(Texts.BrowserSet_Recordings) { rows.Pick(Rate, Texts.BrowserSet_Rate, Texts.BrowserSet_RateDetail, [new("30", Texts.BrowserSet_Fps.Fill(("n", 30))), new("60", Texts.BrowserSet_Fps.Fill(("n", 60)))]) });
    }

    // The viewport of a new tab

    private Border Size(Rows rows)
    {
        var host = new Border();
        var prefs = services.Prefs;
        void Draw()
        {
            var value = prefs.Text(Viewport) is { Length: > 0 } v ? v : "fill";
            int w = (int)prefs.Number(Wide, 1280), h = (int)prefs.Number(High, 800);
            var label = value == "fill" ? Texts.BrowserSet_Fill : Presets.FirstOrDefault(p => p.Id == value).Label ?? Texts.BrowserSet_Responsive;
            var menu = (SoftButton)Rows.Wide(Fields.Dropdown(Kit.Text(label, 14, "SettingsStrong"), $"{Texts.BrowserSet_Viewport}, {label}").Id("fd.settings.browser.viewport"), 176);
            menu.Does(() => Activity.ShowMenu(menu,
            [
                new("fill", Texts.BrowserSet_Fill) { Checked = value == "fill", Run = () => prefs.Set(Viewport, "fill") }, new("responsive", Texts.BrowserSet_Responsive) { Checked = value == "responsive", Run = () => prefs.Set(Viewport, "responsive") },
                new("standard", Texts.BrowserSet_Standard) { Disabled = true, SeparatorBefore = true },
                .. Presets.Select(p => new ActivityMenuItem(p.Id, $"{p.Label}  {p.Width} × {p.Height}") { Checked = value == p.Id, Run = () => { prefs.Set(Wide, p.Width); prefs.Set(High, p.Height); prefs.Set(Viewport, p.Id); } }),
            ], true));
            if (value == "fill") { host.Child = menu; return; }
            var turn = SoftButton.OfIcon(AppIcon.Refresh, Texts.Browser_Rotate, () => { prefs.Set(Wide, h); prefs.Set(High, w); prefs.Set(Viewport, "responsive"); }, 28, 14, "SettingsMuted").Named(h >= w ? Texts.BrowserSet_Landscape : Texts.BrowserSet_Portrait, "fd.settings.browser.rotate");
            host.Child = Kit.Row(4, Fields.Number(w, 50, 4000, v => prefs.Set(Wide, v), Texts.BrowserSet_Width, 64), Kit.Text("×", 12, "SettingsMuted"), Fields.Number(h, 50, 4000, v => prefs.Set(High, v), Texts.BrowserSet_Height, 64), turn, menu);
        }
        rows.OnPref(host, k => k is Viewport or Wide or High, Draw);
        Draw();
        return host;
    }

    // The profiles

    private void Profiles()
    {
        var box = new StackPanel();
        var usual = profiles.Default;
        var all = profiles.All;
        foreach (var p in all)
        {
            if (box.Children.Count > 0) box.Children.Add(Kit.Rule("SettingsRowDivider"));
            var more = SoftButton.OfIcon(AppIcon.More, Texts.BrowserSet_Options.Fill(("name", p)), null, 24, 14, "SettingsMuted").Id("fd.settings.browser.profile." + p);
            more.Does(() => Activity.ShowMenu(more,
            [
                new("rename", Texts.BrowserSet_Rename.Fill(("name", p))) { Run = () => Ask(more, p, Texts.BrowserSet_RenameButton, name => profiles.Rename(p, name)) },
                new("default", Texts.BrowserSet_SetDefault) { Run = () => profiles.SetDefault(p), Disabled = p == usual },
                new("clear", Texts.BrowserSet_ClearData) { Run = () => _ = profiles.ClearAsync(p) },
                new("remove", Texts.BrowserSet_Remove) { Run = () => _ = RemoveAsync(p), Destructive = true, Disabled = all.Count <= 1, SeparatorBefore = true },
            ], true));
            box.Children.Add(Kit.Line(7, ("Auto", Kit.Text(p, 14, "SettingsStrong").With(t => t.MaxWidth = 360)),
                ("*", p != usual ? new Border() : new Border { CornerRadius = new CornerRadius(4), MinHeight = 18, Padding = new Thickness(4, 0, 4, 0), HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Center, Background = Tokens.Brush("SettingsSwitchOn"), Child = Kit.Text(Texts.BrowserSet_Default, 12, "SettingsSwitchThumb", FontWeights.Medium) }),
                ("Auto", more)).With(g => { g.MinHeight = 40; g.Padding = new Thickness(12, 0, 12, 0); }));
        }
        list.Content = Kit.Box(box, border: "SettingsRowDivider", radius: 8);
    }

    /// <summary>The name of a profile, in a small panel; it stays open while the name cannot be taken.</summary>
    private static void Ask(FrameworkElement at, string text, string button, Func<string, bool> take)
    {
        var flyout = new Flyout { Placement = FlyoutPlacementMode.Bottom };
        var box = Fields.Text(text, Texts.BrowserSet_ProfileName, 180).Id("fd.settings.browser.name");
        void Go() { if (take(box.Text)) flyout.Hide(); else { Platform.WindowsFiles.Beep(); box.Focus(FocusState.Programmatic); } }
        box.KeyDown += (_, e) => { if (e.Key == VirtualKey.Enter) { e.Handled = true; Go(); } };
        box.Loaded += (_, _) => { box.Focus(FocusState.Programmatic); box.SelectAll(); };
        flyout.Content = Kit.Row(8, box, SoftButton.Action(button, Go, prominent: true).Id("fd.settings.browser.name.ok"));
        flyout.ShowAt(at);
    }

    private void AddMenu(SoftButton at)
    {
        var found = CookieSource.Installed();
        var online = services.Core.Connection == CoreConnection.Online;
        Activity.ShowMenu(at,
        [
            new("new", Texts.BrowserSet_New) { Run = () => Ask(at, "", Texts.BrowserSet_AddButton, profiles.Add) }, new("blank", Texts.BrowserSet_Blank) { Run = profiles.AddBlank },
            new("import", Texts.BrowserSet_Import) { Disabled = true, SeparatorBefore = true },
            .. found.Count == 0 ? [new ActivityMenuItem("none", Texts.BrowserSet_NoBrowser) { Disabled = true }] : !online ? [new ActivityMenuItem("offline", Texts.BrowserSet_Connect) { Disabled = true }]
                : found.Select(b => new ActivityMenuItem("import." + b.Id, b.Name) { Run = () => Sheets.Show(services, close => new CookieSheet(new CookieImport(services, profiles, b), close)) }),
        ], true);
    }

    private async Task RemoveAsync(string p)
    {
        if (await Dialogs.AskAsync(XamlRoot, Texts.BrowserSet_RemoveTitle.Fill(("name", p)), Texts.BrowserSet_RemoveDetail, Texts.BrowserSet_RemoveButton, true)) await profiles.RemoveAsync(p);
    }
}

/// <summary>"Import cookies from Firefox" (BrowserCookieImportSheet).</summary>
internal sealed partial class CookieSheet : UserControl
{
    private readonly CookieImport model;
    private readonly Action close;

    public CookieSheet(CookieImport model, Action close)
    {
        (this.model, this.close) = (model, close);
        IsTabStop = false;
        this.While(() => { model.Changed += Draw; Draw(); }, () => model.Changed -= Draw);
    }

    private void Draw()
    {
        var name = model.Source.Name;
        SoftButton Button(string title, Action run, string id, bool prominent = false) => SoftButton.Action(title, run, prominent).Id("fd.cookies." + id);
        void Start() => _ = model.StartAsync();
        var (body, buttons) = model.At switch
        {
            CookieImport.Step.Choose => (Choose(), new[] { Button(Texts.Cookies_Cancel, close, "cancel"), Button(Texts.Cookies_Import, Start, "import", true) }),
            CookieImport.Step.Quit => (Kit.Column(6, Kit.Text(Texts.Cookies_Quit.Fill(("browser", name)), 13, "SettingsStrong", FontWeights.Medium), Fields.Muted(Texts.Cookies_QuitDetail.Fill(("browser", name)))), [Button(Texts.Cookies_Cancel, close, "cancel"), Button(Texts.Cookies_Continue, Start, "continue", true)]),
            CookieImport.Step.Importing => (Kit.Row(8, new ProgressRing { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0 }, Fields.Muted(Texts.Cookies_Importing)), []),
            CookieImport.Step.Done => (Kit.Column(0, Fields.Muted(model.Message).Id("fd.cookies.said")), [Button(Texts.Cookies_Done, close, "done", true)]),
            _ => (Kit.Column(0, Kit.Text(model.Message, 12, "ErrorText", wrap: true).Id("fd.cookies.said")), [Button(Texts.Cookies_Close, close, "close"), Button(Texts.Cookies_Again, model.Again, "again", true)]),
        };
        Content = Sheets.Frame(460, Texts.Cookies_Title.Fill(("browser", name)), "", body, buttons);
    }

    /// <summary>One choice: a new profile, or one that is there.</summary>
    private StackPanel Choose()
    {
        var column = Kit.Column(8, Kit.Text(Texts.Cookies_Into.ToUpperInvariant(), 11, "SettingsMuted", FontWeights.Medium).With(t => t.CharacterSpacing = 55));
        RadioButton One(string title, string detail, string? value, string id)
        {
            var b = new RadioButton { GroupName = "cookies", IsChecked = model.Into == value, MinHeight = 0, Content = Kit.Column(1, Kit.Text(title, 13, "SettingsStrong"), Kit.Text(detail, 11, "SettingsMuted")) }.Named(title, "fd.cookies.into." + id);
            b.Checked += (_, _) => model.Into = value;
            return b;
        }
        if (model.CanAdd) column.Children.Add(One(Texts.Cookies_New, Texts.Cookies_NewDetail, null, "new"));
        else column.Children.Add(Kit.Box(Kit.Column(2, Kit.Text(Texts.Cookies_Limit, 13, "SettingsStrong", FontWeights.Medium), Fields.Muted(Texts.Cookies_LimitDetail)), border: "SettingsFieldBorder", radius: 8, padding: new Thickness(10)));
        var rest = new StackPanel { Spacing = 4 };
        foreach (var p in model.Existing) rest.Children.Add(One(p, Texts.Cookies_Existing, p, p));
        column.Children.Add(new ScrollViewer { Content = rest, MaxHeight = 180 });
        return column;
    }
}
