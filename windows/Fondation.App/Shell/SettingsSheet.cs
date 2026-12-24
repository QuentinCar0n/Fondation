using Fondation.App.Controls;
using Fondation.App.Settings;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.Shell;

/// <summary>
/// The settings, a sheet over the window (SettingsRootView): the places and the search on the left, the
/// groups of the open place one under the other. What a group holds comes from <c>AppRegistry.SettingsPage</c>.
/// </summary>
public sealed partial class SettingsSheet : UserControl
{
    private readonly AppServices services;
    private readonly SettingsNavViewModel nav;
    private readonly StackPanel lines = new() { Padding = new Thickness(8, 0, 8, 12) };
    private readonly StackPanel page = new();
    private readonly ScrollViewer scroller;
    private readonly Dictionary<string, FrameworkElement> groups = [];
    private readonly SoftButton restore, info;

    public SettingsSheet(AppServices services, string? slug)
    {
        this.services = services;
        IsTabStop = false;
        MaxWidth = 1180;
        nav = new SettingsNavViewModel(services.Prefs);
        void Close() => services.Shell.Overlays.Close(OverlayIds.Settings);

        services.Scope.Set("");
        restore = SoftButton.Ghost(Texts.Settings_Restore, AskRestore, AppIcon.Reset, 13).Shown(false).Id("fd.settings.restore");
        info = SoftButton.OfIcon(AppIcon.Info, Texts.Settings_AboutPage, null, rest: "SettingsNavIcon").Shown(false).Id("fd.settings.info");
        info.Click += (_, _) => new Flyout
        {
            Placement = Microsoft.UI.Xaml.Controls.Primitives.FlyoutPlacementMode.BottomEdgeAlignedRight,
            Content = new ScrollViewer { MaxHeight = 420, Content = Kit.Column(12, [.. PageNotes.List.Select(n => Kit.Column(4, n.Title.Length == 0 ? null : Kit.Text(n.Title, 13, "SettingsStrong", FontWeights.SemiBold), Kit.Text(n.Text, 12, "SettingsMuted", wrap: true)))]).With(c => c.Width = 300) },
        }.ShowAt(info);
        var bar = Kit.Line(8, ("*", Kit.Text(Texts.Settings_Title, 15, "SettingsStrong", FontWeights.Medium).Heading(1)), ("Auto", restore), ("Auto", info),
            ("Auto", Kit.Row(4, [.. services.Registry.Make(Navigation.Slot.SettingsTitle)])), ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Settings_Close, Close, rest: "SettingsNavIcon").Id("fd.settings.close")))
            .With(g => { g.Height = 46; g.Padding = new Thickness(16, 0, 10, 0); });

        var search = Activity.Search(Texts.Settings_Search, text => { nav.Search = text; SettingsSearch.Query = text; }, 30, autofocus: false).Id("fd.settings.search");
        search.Background = Tokens.Brush("SettingsFill");
        search.BorderBrush = Tokens.Clear;
        search.KeyDown += (_, e) => { if (e.Key == VirtualKey.Enter) { nav.GoFirst(); e.Handled = true; } };
        var list = new ScrollViewer { Content = lines, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden, HorizontalScrollMode = ScrollMode.Disabled };
        var foot = SoftButton.OfRow(Kit.Line(6, ("Auto", Kit.Text(Texts.Settings_KeyboardShortcuts, 12.5, "SettingsMuted")), ("*", Kit.Icon(AppIcon.UpRight, 13, "SettingsMuted").With(i => i.HorizontalAlignment = HorizontalAlignment.Right)))
            .With(g => g.Padding = new Thickness(10, 0, 10, 0)), () => { if (!services.Keys.EnsureFile() || !services.OpenFile(services.Keys.File)) nav.Open("keybindings"); }, 32)
            .Tip(Texts.Settings_OpenFile).Named(Texts.Settings_OpenFileName, "fd.settings.shortcuts").Pad(8, 4, 8, 8);
        var side = new Border
        {
            Background = Tokens.Brush("SettingsSidebar"), BorderBrush = Tokens.Brush("SettingsHairline"), BorderThickness = new Thickness(0, 0, 1, 0),
            Child = Kit.Stack(0, ("Auto", Activity.WithGlass(search).Pad(12, 12, 12, 8)), ("*", list), ("Auto", foot)),
        };
        scroller = new ScrollViewer
        {
            HorizontalScrollMode = ScrollMode.Disabled, Background = Tokens.Brush("SettingsWindow"),
            Content = new Grid { Padding = new Thickness(20, 18, 20, 32), Children = { page.With(p => p.MaxWidth = 880) } },
        }.Id("fd.settings.page");
        Content = new Border
        {
            CornerRadius = new CornerRadius(12), Background = Tokens.Brush("SettingsWindow"), BorderBrush = Tokens.Brush("SettingsPanelBorder"), BorderThickness = new Thickness(1),
            Child = Kit.Stack(0, ("Auto", bar), ("Auto", Kit.Rule("SettingsHairline")), ("*", Kit.Line(0, ("232", side), ("*", scroller)))),
        };
        void Foot() => foot.Shown(nav.Advanced);
        nav.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(SettingsNavViewModel.Groups)) ShowPage();
            if (e.PropertyName == nameof(SettingsNavViewModel.NothingFound)) ShowLines();
            if (e.PropertyName == nameof(SettingsNavViewModel.Advanced)) Foot();
        };
        nav.Target += GoTo;
        void Follow(string id)
        {
            // Asked again while it is open: another page.
            if (id == OverlayIds.Settings && services.Shell.Overlays.Open.FirstOrDefault(o => o.Id == id).Argument is string next) nav.Open(next);
        }
        void Changed(string key) { if (key.StartsWith("pref.", StringComparison.Ordinal)) services.Post(Restorable); }
        this.While(() => { services.Shell.Overlays.Changed += Follow; services.Prefs.Changed += Changed; },
            () => { services.Shell.Overlays.Changed -= Follow; services.Prefs.Changed -= Changed; SettingsSearch.Query = ""; services.Scope.Set(""); });
        // "/" goes to the search from anywhere but a field.
        CharacterReceived += (_, e) =>
        {
            if (e.Character != '/' || Microsoft.UI.Xaml.Input.FocusManager.GetFocusedElement(XamlRoot) is TextBox or PasswordBox) return;
            search.Focus(FocusState.Keyboard);
            e.Handled = true;
        };
        ShowLines();
        ShowPage();
        Foot();
        if (slug is not null) nav.Open(slug);
        Loaded += (_, _) => (lines.Children.OfType<SoftButton>().FirstOrDefault(b => AutomationProperties.GetItemStatus(b) == "selected") ?? lines.Children.OfType<SoftButton>().FirstOrDefault())?.Focus(FocusState.Programmatic);
    }

    private void ShowLines()
    {
        lines.Children.Clear();
        if (nav.NothingFound) lines.Children.Add(Kit.Text(Texts.Settings_NoneFound, 13, "SettingsMuted").Pad(10, 8, 10, 8));
        foreach (var l in nav.Lines)
        {
            if (l.IsHeader)
            {
                lines.Children.Add(Kit.Rule("SettingsHairline", 12).Pad(12, 8, 12, 6));
                lines.Children.Add(Kit.Text(l.Title, 11.5, "SettingsMuted", FontWeights.Medium).Pad(10, 0, 10, 4).Heading(2));
                continue;
            }
            var hint = l.Hint.Length == 0 ? null : Kit.Text(l.Hint, l.IsPlace ? 11.5 : 11, "SettingsMuted").With(t => t.Opacity = l.IsPlace ? 1 : 0.7);
            var text = Highlight.Text(l.Title, nav.Search, l.IsPlace ? 14 : 12.5, l.Row is null ? "SettingsStrong" : "SettingsMuted", l.IsResult && l.Row is null ? FontWeights.Medium : null);
            var face = l.IsPlace
                ? Kit.Line(10, ("18", Kit.Icon(Enum.Parse<AppIcon>(l.Place!.Icon), 16, "SettingsNavIcon")), ("*", text), ("Auto", hint)).With(g => g.Padding = new Thickness(10, 0, 10, 0))
                : l.IsAdvancedResult ? Kit.Stack(0, ("Auto", text), ("Auto", hint)).With(g => { g.Padding = new Thickness(38, 0, 8, 0); g.VerticalAlignment = VerticalAlignment.Center; })
                : Kit.Line(6, ("Auto", text), ("*", hint)).With(g => g.Padding = new Thickness(38, 0, 8, 0));
            var b = SoftButton.OfRow(face, () => nav.Go(l), l.IsPlace ? 33 : l.IsAdvancedResult ? 36 : 24, l.IsPlace ? 8 : 6)
                .Named(l.AccessibleName, l.IsPlace ? "fd.settings.nav." + l.Place!.Slug : $"fd.settings.result.{l.Group!.Slug}.{l.Row}");
            void Mark() => b.Colors(l.IsSelected ? "SettingsNavPill" : null, "SettingsNavHover").State(l.IsSelected ? "selected" : "");
            l.PropertyChanged += (_, _) => Mark();
            Mark();
            lines.Children.Add(b);
        }
    }

    private void ShowPage()
    {
        // The switch of the advanced interface makes the page again: the keyboard stays on it.
        var focused = XamlRoot is null ? "" : Microsoft.UI.Xaml.Input.FocusManager.GetFocusedElement(XamlRoot) is FrameworkElement e && Find(page, AutomationProperties.GetAutomationId(e)) == e ? AutomationProperties.GetAutomationId(e) : "";
        page.Children.Clear();
        groups.Clear();
        PageNotes.List.Clear();
        TextBlock Title(string text) => Kit.Text(text, 19, "SettingsStrong", FontWeights.SemiBold).With(t => t.FontFamily = services.Theme.Heading).Heading(1);
        // A link to a place of the advanced interface, from the simple one: only its title and the way there.
        var hidden = nav.Current.Members(nav.Advanced).Length == 0;
        if (hidden) page.Children.Add(Title(nav.Current.Title).Pad(16, 0, 16, 14));
        foreach (var g in hidden ? [] : nav.Groups)
        {
            var first = page.Children.Count == 0;
            var view = Kit.Column(0, first ? null : Kit.Rule("SettingsHairline").Pad(16, 8, 16, 0), first ? null : Title(nav.Advanced ? g.NavTitle : g.SimpleNavTitle).Pad(16, 28, 16, 14),
                Make(g)).Id("fd.settings.group." + g.Slug);
            groups[g.Slug] = view;
            page.Children.Add(view);
        }
        if (!nav.Advanced && nav.Current.Slug != "about")
        {
            var more = SoftButton.Ghost(Texts.Settings_ShowAdvanced, () => nav.Go(SettingsMap.Places.First(p => p.Slug == "about"), SettingsMap.Group("about"), Texts.Settings_ShowAdvanced), size: 12.5, text: "Accent").Id("fd.settings.showAdvanced");
            page.Children.Add(Kit.Row(8, Kit.Text(nav.Current.Advanced ? Texts.Settings_PartAdvanced : Texts.Settings_MoreAdvanced, 12.5, "SettingsMuted"), more).Pad(16, 4, 16, 0));
        }
        info.Shown(PageNotes.List.Count > 0);
        if (focused.Length > 0) DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () => (Find(page, focused) as Control)?.Focus(FocusState.Programmatic));
        Restorable();
        scroller.ChangeView(null, 0, null, true);
        this.Named(Texts.Settings_View.Fill(("page", nav.Current.Title)), "fd.settings.view");
        AutomationProperties.SetItemStatus(this, nav.Current.Slug);
    }

    /// <summary>A page that cannot be made does not take the others with it.</summary>
    private UIElement Make(SettingsGroup group)
    {
        try { return services.Registry.SettingsOf(group); }
        catch (Exception e)
        {
            services.Log($"settings page {group.Slug}: {e}");
            return new InlineError(Texts.Settings_PageFailed, e.Message, retry: ShowPage).Pad(12, 0, 12, 24);
        }
    }

    private void Restorable() => restore.Shown(nav.Advanced && new DeviceDefaults(services).Changed(nav.Groups));

    private void AskRestore()
    {
        var model = new DeviceDefaults(services);
        SettingsPages.Sheets.Show(services, close =>
        {
            SoftButton Button(string title, bool machine, string id) => SoftButton.Action(title, async () => { close(); await model.RestoreAsync(machine); ShowPage(); }, destructive: true).Id(id);
            return SettingsPages.Sheets.Frame(620, Texts.Settings_RestoreTitle, "", Kit.Text(model.Message(), 14, "SettingsMuted", wrap: true), SoftButton.Action(Texts.Setting_Cancel, close),
                Button(Texts.Settings_Restore, false, "fd.settings.restore.device"), Button(Texts.Settings_RestoreBoth, true, "fd.settings.restore.both"));
        });
    }

    /// <summary>The group first, then the row when one has exactly this title.</summary>
    private void GoTo(SettingsGroup? group, string? row)
    {
        if (group is null || !groups.TryGetValue(group.Slug, out var view)) return;
        DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            var target = row is null ? view : Find(view, SettingsSearch.Anchor(row)) ?? view;
            target.StartBringIntoView(new BringIntoViewOptions { VerticalAlignmentRatio = ReferenceEquals(target, view) ? 0 : 0.3, AnimationDesired = false });
        });
    }

    private static FrameworkElement? Find(DependencyObject from, string id)
    {
        for (var i = 0; i < Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChildrenCount(from); i++)
        {
            var c = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(from, i);
            if (c is FrameworkElement e && AutomationProperties.GetAutomationId(e) == id) return e;
            if (Find(c, id) is { } found) return found;
        }
        return null;
    }
}

/// <summary>A sheet whose area is not built.</summary>
public sealed partial class SheetPlaceholder : UserControl
{
    public SheetPlaceholder(string title)
    {
        Content = Kit.Box(new Navigation.Placeholder(title), "SettingsWindow", "SettingsPanelBorder", 12);
        IsTabStop = false;
        this.Named(title);
    }
}
