using System.Text.Json;
using System.Text.Json.Nodes;
using Fondation.App.Controls;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.SettingsPages;

/// <summary>Accent palettes: the ready ones and those of the user, for one mode or both (AppearanceSettingsPage).</summary>
public sealed partial class PalettesSection : UserControl
{
    private const string Base = "pref.appearance.theme", Light = "pref.appearance.themeLight", Dark = "pref.appearance.themeDark", Custom = "pref.appearance.customThemes";
    private readonly AppServices services;
    private readonly ContentControl head = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
    private readonly CardGrid grid = new(170, 12);
    private readonly HashSet<string> chosen = [];
    private bool removing;
    private string query = "";

    public PalettesSection(AppServices services)
    {
        this.services = services;
        IsTabStop = false;
        Content = Kit.Column(12, head, grid.Named(Texts.Look_PalettesName, "fd.settings.palettes")).Pad(16, 32, 16, 32).Id(SettingsSearch.Anchor("Themes"));
        new Rows(services).OnPref(this, k => k is Base or Light or Dark or Custom, Draw);
        Draw();
    }

    private List<CustomTheme> Own => CustomThemes.Read(services.Prefs);

    private void Draw()
    {
        Head();
        Cards();
    }

    private void Head()
    {
        var own = Own;
        var search = own.Count + Rust.AccentPalettes().Count <= 12 ? null : Fields.Text(query, Texts.Look_SearchThemes, 160, height: 24).With(b =>
        {
            b.FontSize = 12;
            b.TextChanged += (_, _) => { query = b.Text; Cards(); };
        });
        var end = removing
            ? new[]
            {
                SoftButton.Action(Texts.Setting_Cancel, () => { removing = false; chosen.Clear(); Draw(); }, height: 24).Named(Texts.Look_CancelRemove),
                SoftButton.Action(Texts.Look_RemoveSelected, destructive: true, height: 24, icon: AppIcon.Delete).With(b => b.IsEnabled = chosen.Count > 0)
                    .Confirm(Texts.Look_RemoveThemes, Texts.Look_RemoveMessage, RemoveChosen, Texts.Look_RemoveSelected, true).Id("fd.settings.removeSelected"),
            }
            : new[]
            {
                own.Count == 0 ? null : SoftButton.Action(Texts.Look_RemoveThemes, () => { removing = true; Draw(); }, height: 24, icon: AppIcon.Delete).Id("fd.settings.removeThemes"),
                SoftButton.Action(Texts.Look_AddTheme, () => new ThemeImport(services, Added).Show(), height: 24, icon: AppIcon.Add).Id("fd.settings.addTheme"),
            };
        head.Content = Kit.Line(8, ("*", Kit.Text(Texts.Look_Palettes, 15, "SettingsStrong", FontWeights.SemiBold).Heading(2)),
            ("Auto", SoftButton.Action(Texts.Editor_Create, () => Edit(null), height: 24, icon: AppIcon.SettingsAppearance).Id("fd.settings.createTheme")), ("Auto", search), ("Auto", Kit.Row(8, end)));
    }

    private void Cards()
    {
        grid.Children.Clear();
        var prefs = services.Prefs;
        string Of(string half) => Canonical(prefs.Text(half) is { Length: > 0 } own ? own : prefs.Text(Base));
        string light = Of(Light), dark = Of(Dark);
        bool Fits(string name) => query.Trim().Length == 0 || name.Contains(query.Trim(), StringComparison.CurrentCultureIgnoreCase);
        foreach (var p in Rust.AccentPalettes().Where(p => Fits(p.name))) Add(p.id, p.name, p.light, p.dark, null);
        foreach (var t in Own.Where(t => Fits(t.Name))) Add("custom:" + t.Name, t.Name, t.Accent, t.Accent, t);

        void Add(string id, string name, uint l, uint d, CustomTheme? own)
        {
            var (inLight, inDark) = (id == light, id == dark);
            var card = new AccentCard(name, l, d, inLight || inDark, inLight == inDark ? "" : inLight ? Texts.Appearance_Light : Texts.Appearance_Dark, () => Use(id, true, true), () => Menu(id, name, l, own));
            if (!removing || own is null) { grid.Children.Add(card); return; }
            var box = new CheckBox { MinWidth = 0, MinHeight = 0, Padding = new Thickness(0), Margin = new Thickness(12), IsChecked = chosen.Contains(name), HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top };
            box.Click += (_, _) => { if (box.IsChecked == true) chosen.Add(name); else chosen.Remove(name); Head(); };
            grid.Children.Add(new Grid { Children = { card, box.Named(Texts.Look_Select.Fill(("name", name)), "fd.settings.select." + name) } });
        }
    }

    private static string Canonical(string id) => id.StartsWith("custom:", StringComparison.Ordinal) ? id : Rust.AccentCanonicalId(id);

    private MenuFlyout Menu(string id, string name, uint accent, CustomTheme? own)
    {
        var menu = new MenuFlyout();
        void Item(string text, Action run)
        {
            var i = new MenuFlyoutItem { Text = text };
            i.Click += (_, _) => run();
            menu.Items.Add(i);
        }
        void Now(bool light, bool dark, string said) { if (Use(id, light, dark)) services.Toasts.Show(ToastKind.Success, name, said); }
        Item(Texts.Look_OnlyLight, () => Now(true, false, Texts.Look_NowLight));
        Item(Texts.Look_OnlyDark, () => Now(false, true, Texts.Look_NowDark));
        Item(Texts.Look_Both, () => Now(true, true, Texts.Look_NowActive));
        menu.Items.Add(new MenuFlyoutSeparator());
        Item(Texts.Look_Duplicate, () => CustomThemes.Save(services.Prefs, new JsonObject { ["name"] = Rust.ThemeCopyName(name, [.. Own.Select(t => t.Name)]), ["accent"] = accent }, null));
        if (own is not null) Item(Texts.Look_Edit, () => Edit(name));
        Item(Texts.Look_Export, () => _ = ExportAsync(name, own?.Json ?? new JsonObject { ["name"] = name, ["accent"] = accent }));
        if (own is null) return menu;
        menu.Items.Add(new MenuFlyoutSeparator());
        Item(Texts.Look_Remove, () => Remove(name));
        ((MenuFlyoutItem)menu.Items[^1]).Foreground = Tokens.Brush("ToneDanger");
        return menu;
    }

    private bool Use(string id, bool light, bool dark)
    {
        try { Rust.UseAccent(services.Prefs.State, id, light, dark); return true; }
        catch (StateException e) { services.Log($"theme not kept: {e.GetType().Name}"); return false; }
    }

    private void Remove(string name)
    {
        try { Rust.RemoveCustomTheme(services.Prefs.State, name); }
        catch (StateException e) { services.Log($"theme not removed: {e.GetType().Name}"); }
    }

    private void RemoveChosen()
    {
        foreach (var name in chosen.ToList()) Remove(name);
        chosen.Clear();
        removing = false;
        Draw();
    }

    private void Added(string name)
    {
        var id = "custom:" + name;
        Use(id, true, true);
        if (services.Prefs.Text(Base) != id) services.Toasts.Show(ToastKind.Error, name, Texts.Look_NotSelected);
    }

    private void Edit(string? name)
    {
        // The editor is a view of its own; here it is shown over the settings.
        var before = Own.Select(t => t.Name).ToHashSet();
        Sheets.Show(services, close => new ThemeEditor(services.Prefs, name, () =>
        {
            close();
            if (name is null && Own.Select(t => t.Name).FirstOrDefault(n => !before.Contains(n)) is { } made) Use("custom:" + made, true, true);
        }));
    }

    private static readonly JsonSerializerOptions Pretty = new() { WriteIndented = true };

    private async Task ExportAsync(string name, JsonObject theme)
    {
        if (await services.PickSaveAsync(name, ".json", "JSON") is not { } file) return;
        var sorted = new JsonObject(theme.OrderBy(p => p.Key, StringComparer.Ordinal).Select(p => KeyValuePair.Create(p.Key, p.Value?.DeepClone())));
        try { await File.WriteAllTextAsync(file, sorted.ToJsonString(Pretty)); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { services.Toasts.Show(ToastKind.Error, Texts.Look_ExportFailed, e.Message); }
    }
}

/// <summary>"Add a theme": a file of Fondation or VS Code, dropped, picked or pasted (ThemeImportSheet).</summary>
internal sealed class ThemeImport(AppServices services, Action<string> added)
{
    public void Show() => Sheets.Show(services, Make);

    private UIElement Make(Action close)
    {
        var text = Fields.Area("", "", 160, Texts.Import_Json, mono: true).With(t => t.FontSize = 12).Id("fd.themeImport.json");
        var update = Fields.Switch(false, _ => { }, Texts.Import_Update);
        var again = Kit.Line(8, ("*", Kit.Text(Texts.Import_Update, 13, "SettingsStrong")), ("Auto", update)).Shown(false);
        var error = Kit.Text("", 12, "ErrorText", wrap: true).Shown(false);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetLiveSetting(error, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Assertive);
        void Say(string what) { error.Text = what; error.Shown(what.Length > 0); }

        JsonObject? Read() => Rust.ThemeFromFile(text.Text) is { } json ? JsonNode.Parse(json) as JsonObject : null;
        List<string> Names() => [.. CustomThemes.Read(services.Prefs).Select(t => t.Name)];
        void Take()
        {
            if (Read() is not { } theme) { Say(Texts.Import_Unknown); return; }
            var name = (string)theme["name"]!;
            var clash = Names().Contains(name);
            if (clash && !update.IsOn) theme["name"] = name = Rust.ThemeCopyName(name, Names());
            CustomThemes.Save(services.Prefs, theme, clash && update.IsOn ? name : null);
            close();
            added(name);
        }
        async Task Open(string file)
        {
            var limit = Rust.ThemeFileLimit();
            try
            {
                var size = new FileInfo(file).Length;
                if ((ulong)size > limit) { Say(Texts.Import_TooLarge.Fill(("size", Composer.FileSize.Of(size)), ("limit", Composer.FileSize.Of((long)limit)))); return; }
                text.Text = await File.ReadAllTextAsync(file);
                Say("");
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Say(Texts.Import_Unreadable); }
        }

        var add = SoftButton.Action(Texts.Look_AddTheme, Take, prominent: true).With(b => b.IsEnabled = false).Id("fd.themeImport.add");
        text.TextChanged += (_, _) =>
        {
            add.IsEnabled = text.Text.Trim().Length > 0;
            again.Shown(Read() is { } t && Names().Contains((string)t["name"]!));
        };
        var pick = SoftButton.Ghost(Texts.Import_File, async () => { if (await services.PickFileAsync(".json") is { } f) await Open(f); }, size: 13, text: "Accent");
        var edge = new Microsoft.UI.Xaml.Shapes.Rectangle { RadiusX = 10, RadiusY = 10, StrokeThickness = 1, StrokeDashArray = [4, 3], Stroke = Tokens.Brush("SettingsFieldBorder"), Fill = Tokens.Clear };
        var zone = new Grid
        {
            AllowDrop = true,
            Children = { edge, Kit.Column(6, Kit.Icon(AppIcon.Upload, 18, "SettingsMuted"), Kit.Text(Texts.Import_Drop, 13, "SettingsStrong"), pick).With(c => { c.Margin = new Thickness(18); c.HorizontalAlignment = HorizontalAlignment.Center; foreach (var x in c.Children.OfType<FrameworkElement>()) x.HorizontalAlignment = HorizontalAlignment.Center; }) },
        };
        zone.DragOver += (_, e) =>
        {
            if (!e.DataView.Contains(Windows.ApplicationModel.DataTransfer.StandardDataFormats.StorageItems)) return;
            e.AcceptedOperation = Windows.ApplicationModel.DataTransfer.DataPackageOperation.Copy;
            edge.Stroke = Tokens.Brush("Accent");
        };
        zone.DragLeave += (_, _) => edge.Stroke = Tokens.Brush("SettingsFieldBorder");
        zone.Drop += async (_, e) =>
        {
            edge.Stroke = Tokens.Brush("SettingsFieldBorder");
            if ((await e.DataView.GetStorageItemsAsync()).FirstOrDefault() is { } item) await Open(item.Path);
        };
        return Sheets.Frame(460, Texts.Import_Title, "", Kit.Column(14, zone, Kit.Column(6, Kit.Text(Texts.Import_Json, 12, "SettingsMuted", FontWeights.Medium), text), again, error),
            SoftButton.Action(Texts.Setting_Cancel, close), add);
    }
}
