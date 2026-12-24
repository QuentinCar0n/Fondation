using System.Text.Json;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.SettingsPages;

/// <summary>Settings > Customize (CustomizeSettingsPage): the ways to the other pages, and the skills.</summary>
public sealed partial class CustomizePage : UserControl
{
    private readonly AppServices services;
    private IReadOnlyList<ComposerCatalogEntry>? skills;
    private int servers;
    private bool? memory;
    private bool all;

    public CustomizePage(AppServices services)
    {
        this.services = services;
        IsTabStop = false;
        this.While(() => { services.Providers.Changed += Draw; _ = LoadAsync(); }, () => services.Providers.Changed -= Draw);
        Draw();
    }

    private async Task LoadAsync()
    {
        async Task Servers() { if ((await services.Core.GetAsync("/api/mcp-servers")).Json is { ValueKind: JsonValueKind.Array } list) servers = list.GetArrayLength(); }
        async Task Memory() { var a = await services.Core.GetAsync("/api/memory"); if (a.Ok) memory = Rust.MemoryBackup((ushort)a.Status, a.Body)?.config.enabled; }
        async Task Skills() { var a = await services.Core.GetAsync("/api/composer/catalog"); skills = a.Ok ? Rust.ComposerCatalog(a.Body).skills : skills ?? []; }
        await Task.WhenAll(Servers(), Memory(), Skills());
        Draw();
    }

    private void Draw()
    {
        SettingsRow Way(string title, string detail, string value, string slug, string button = "") => new(title, detail, Kit.Row(10,
            value.Length == 0 ? null : Kit.Text(value, 13, "SettingsMuted"),
            SoftButton.Action(button.Length == 0 ? Texts.Customize_Open : button, () => services.OpenSettings(slug)).Named($"{(button.Length == 0 ? Texts.Customize_Open : button)}, {title}", "fd.settings.customize." + slug)));
        var providers = services.Providers.List.Count;
        var accounts = services.Providers.AccountCount;
        Content = Kit.Column(0,
            new SettingsSection(Texts.Customize_Title, Texts.Customize_Detail)
            {
                Way(Texts.Customize_Providers, Texts.Customize_ProvidersDetail, providers == 0 ? "" : Texts.Customize_Added.Fill(("n", providers)), "providers"),
                Way(Texts.Customize_Accounts, Texts.Customize_AccountsDetail, accounts <= 1 ? "" : Texts.Customize_AccountCount.Fill(("n", accounts)), "accounts"),
                Way(Texts.Servers_Title, Texts.Customize_ServersDetail, servers == 0 ? "" : Texts.Customize_Added.Fill(("n", servers)), "tools"),
                Way(Texts.Customize_Memory, Texts.Customize_MemoryDetail, memory switch { true => Texts.Customize_On, false => Texts.Customize_Off, null => "" }, "memory"),
                Way(Texts.Customize_Connectors, Texts.Customize_ConnectorsDetail, "", "connectors", Texts.Customize_Manage),
                new SettingsRow(Texts.Customize_Widgets, Texts.Customize_WidgetsDetail, SoftButton.Action(Texts.Customize_Edit, () => Sheets.Show(services, close => new WidgetsSheet(services).Frame(close))).Id("fd.settings.widgets")),
            }, Skills());
    }

    private SettingsSection Skills()
    {
        const int Few = 8;
        var section = new SettingsSection(Texts.Customize_Skills, Texts.Customize_SkillsDetail);
        if (skills is null) section.Add(new SettingsRow(Texts.Customize_SkillsLoading));
        else if (skills.Count == 0) section.Add(new SettingsRow(Texts.Customize_SkillsNone, Texts.Customize_SkillsNoneDetail));
        else
        {
            foreach (var s in all ? skills : skills.Take(Few)) section.Add(new SettingsRow(s.name, FirstSentence(s.description), Kit.Text(s.scope, 12.5, "SettingsMuted")));
            if (skills.Count > Few)
            {
                section.Add(new SettingsRow((all ? Texts.Customize_SkillsAll : Texts.Customize_SkillsMore).Fill(("n", all ? skills.Count : skills.Count - Few)), "",
                    SoftButton.Action(all ? Texts.Customize_ShowFewer : Texts.Customize_ShowAll, () => { all = !all; Draw(); })));
            }
        }
        return section;
    }

    /// <summary>Up to the first point when it comes early, else the first 177 letters.</summary>
    internal static string FirstSentence(string text)
    {
        var end = text.IndexOf(". ", StringComparison.Ordinal);
        if (end is >= 0 and < 180) return text[..(end + 1)];
        return text.Length <= 180 ? text : text[..177] + "...";
    }
}

/// <summary>The widgets of the iPhone and iPad, kept by the daemon (SettingsWidgets.swift).</summary>
internal sealed class WidgetsSheet(AppServices services)
{
    private sealed record Widget(string Id, string Name, string Description, string[] Families, string[] Sources, string[] Errors);

    private readonly StackPanel list = new();
    private readonly TextBlock problem = Sheets.Problem();
    private readonly SoftButton add = SoftButton.Action(Texts.Widgets_Add, icon: AppIcon.Add, trailing: AppIcon.Expand).With(b => b.IsEnabled = false).Id("fd.settings.widgets.add");
    private List<(string Id, string Name)> templates = [];

    public FrameworkElement Frame(Action close)
    {
        add.HorizontalAlignment = HorizontalAlignment.Left;
        add.Click += (_, _) =>
        {
            var menu = new MenuFlyout();
            foreach (var (id, name) in templates)
            {
                var item = new MenuFlyoutItem { Text = name };
                item.Click += (_, _) => _ = Act("POST", $"/api/widgets/templates/{Uri.EscapeDataString(id)}");
                menu.Items.Add(item);
            }
            menu.ShowAt(add);
        };
        list.Children.Add(Kit.Text(Texts.Widgets_Loading, 13, "SettingsMuted").Pad(16, 14, 16, 14));
        _ = Load();
        return Sheets.Frame(560, Texts.Customize_Widgets, Texts.Widgets_Detail, Kit.Column(14, add, Kit.Box(list, "GroupFill", "GroupBorder", 14), problem),
            SoftButton.Action(Texts.About_Done, close, prominent: true).Id("fd.settings.sheet.done")).With(f => { f.MinHeight = 320; f.MaxHeight = 640; });
    }

    private async Task Act(string method, string path)
    {
        using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(40));
        await services.Core.RequestAsync(method, path, method == "POST" ? "{}" : null, stop.Token);
        await Load();
    }

    private async Task Load()
    {
        var answer = await services.Core.GetAsync("/api/widgets");
        if (templates.Count == 0 && (await services.Core.GetAsync("/api/widgets/templates")).Json is { ValueKind: JsonValueKind.Object } t && t.TryGetProperty("templates", out var known) && known.ValueKind == JsonValueKind.Array)
        {
            templates = [.. known.EnumerateArray().Select(o => (Text(o, "id"), Text(o, "name"))).Where(o => o.Item1.Length > 0 && o.Item2.Length > 0)];
        }
        add.IsEnabled = templates.Count > 0;
        problem.Say(answer.Ok ? null : Texts.Widgets_Unreachable);
        var widgets = answer.Json is { ValueKind: JsonValueKind.Object } j && j.TryGetProperty("widgets", out var w) && w.ValueKind == JsonValueKind.Array ? w.EnumerateArray().Select(Read).ToList() : [];
        list.Children.Clear();
        if (widgets.Count == 0) list.Children.Add(Kit.Text(Texts.Widgets_None, 13, "SettingsMuted").Pad(16, 14, 16, 14));
        foreach (var one in widgets)
        {
            if (list.Children.Count > 0) list.Children.Add(Kit.Rule("SettingsRowDivider").Pad(12, 0, 0, 0));
            list.Children.Add(Row(one));
        }
    }

    private static string Text(JsonElement o, string key) => o.ValueKind == JsonValueKind.Object && o.TryGetProperty(key, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString()! : "";

    private static Widget Read(JsonElement o)
    {
        static JsonElement? Part(JsonElement? from, string key) => from is { ValueKind: JsonValueKind.Object } f && f.TryGetProperty(key, out var v) && v.ValueKind == JsonValueKind.Object ? v : null;
        var layouts = Part(o, "layouts");
        return new(Text(o, "id"), Text(o, "name") is { Length: > 0 } n ? n : Texts.Widgets_One, Text(o, "description"),
            [.. new[] { "small", "medium", "large" }.Where(f => layouts?.TryGetProperty(f, out _) == true)],
            [.. (Part(o, "sources")?.EnumerateObject().Select(p => p.Name) ?? []).Order()],
            [.. (Part(Part(o, "resolved"), "errors")?.EnumerateObject().Select(p => $"{p.Name}: {p.Value}") ?? []).Order()]);
    }

    private Grid Row(Widget w)
    {
        var path = "/api/widgets/" + Uri.EscapeDataString(w.Id);
        var line = string.Join("  ·  ", new[] { string.Join(", ", w.Families), w.Sources.Length == 0 ? "" : Texts.Widgets_Sources.Fill(("sources", string.Join(", ", w.Sources))) }.Where(s => s.Length > 0));
        var words = Kit.Column(3, [Kit.Text(w.Name, 13.5, "SettingsStrong", FontWeights.SemiBold), w.Description.Length == 0 ? null : Kit.Text(w.Description, 12, "SettingsMuted", wrap: true),
            Kit.Text(line, 11, "SettingsMuted").With(t => t.FontFamily = services.Theme.Status),
            .. w.Errors.Select(e => Kit.Line(4, ("Auto", Kit.Icon(AppIcon.Warning, 12, "Amber")), ("*", Kit.Text(e, 11.5, "Amber", wrap: true).With(t => t.MaxLines = 2))))]);
        return Kit.Line(12, ("22", Kit.Icon(AppIcon.Layers, 15, "Accent").With(i => i.VerticalAlignment = VerticalAlignment.Top)), ("*", words),
            ("Auto", w.Sources.Length == 0 ? null : SoftButton.OfIcon(AppIcon.Refresh, Texts.Widgets_Refresh, () => _ = Act("POST", path + "/refresh"), rest: "SettingsMuted")),
            ("Auto", SoftButton.OfIcon(AppIcon.Delete, Texts.Widgets_Delete, () => _ = Act("DELETE", path), rest: "ToneDanger").Id("fd.settings.widget.delete." + w.Id))).With(g => g.Padding = new Thickness(16, 12, 16, 12));
    }
}
