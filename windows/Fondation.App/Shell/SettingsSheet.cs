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

    public SettingsSheet(AppServices services, string? slug)
    {
        this.services = services;
        IsTabStop = false;
        MaxWidth = 1180;
        nav = new SettingsNavViewModel(services.Prefs);
        void Close() => services.Shell.Overlays.Close(OverlayIds.Settings);

        var bar = Kit.Line(8, ("*", Kit.Text(Texts.Settings_Title, 15, "SettingsStrong", FontWeights.Medium).Heading(1)),
            ("Auto", Kit.Row(4, [.. services.Registry.Make(Navigation.Slot.SettingsTitle)])), ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Settings_Close, Close, rest: "SettingsNavIcon").Id("fd.settings.close")))
            .With(g => { g.Height = 46; g.Padding = new Thickness(16, 0, 10, 0); });

        var search = Activity.Search(Texts.Settings_Search, text => { nav.Search = text; SettingsSearch.Query = text; }, 30, autofocus: false).Id("fd.settings.search");
        search.Background = Tokens.Brush("SettingsFill");
        search.BorderBrush = Tokens.Clear;
        search.KeyDown += (_, e) => { if (e.Key == VirtualKey.Enter) { nav.GoFirst(); e.Handled = true; } };
        var list = new ScrollViewer { Content = lines, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden, HorizontalScrollMode = ScrollMode.Disabled };
        var foot = SoftButton.OfRow(Kit.Line(6, ("Auto", Kit.Text(Texts.Settings_KeyboardShortcuts, 12.5, "SettingsMuted")), ("*", Kit.Icon(AppIcon.UpRight, 13, "SettingsMuted").With(i => i.HorizontalAlignment = HorizontalAlignment.Right)))
            .With(g => g.Padding = new Thickness(10, 0, 10, 0)), () => { if (!services.Keys.EnsureFile() || !services.OpenFile(services.Keys.File)) nav.Open("keybindings"); }, 32).Named(Texts.Settings_KeyboardShortcuts).Pad(8, 4, 8, 8);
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
        this.While(() => services.Shell.Overlays.Changed += Follow, () => { services.Shell.Overlays.Changed -= Follow; SettingsSearch.Query = ""; });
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
        page.Children.Clear();
        groups.Clear();
        foreach (var g in nav.Groups)
        {
            var title = nav.Advanced ? g.Name : g.SimpleNavTitle;
            var view = Kit.Column(0, Kit.Text(title, 20, "SettingsStrong", FontWeights.SemiBold).With(t => t.FontFamily = services.Theme.Heading).Heading(1).Pad(12, page.Children.Count == 0 ? 0 : 16, 12, 14),
                services.Registry.SettingsOf(g)).Id("fd.settings.group." + g.Slug);
            groups[g.Slug] = view;
            page.Children.Add(view);
        }
        scroller.ChangeView(null, 0, null, true);
        this.Named(Texts.Settings_View.Fill(("page", nav.Current.Title)), "fd.settings.view");
        AutomationProperties.SetItemStatus(this, nav.Current.Slug);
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

/// <summary>
/// Add project by a folder, until the area Chats builds the dialog of the Mac: a path to type, or the folder
/// dialog of Windows.
/// </summary>
public sealed partial class AddFolderView : UserControl
{
    public AddFolderView(AppServices services)
    {
        IsTabStop = false;
        void Close() => services.Shell.Overlays.Close(OverlayIds.AddProject);
        var box = Fields.Text("", @"C:\", double.NaN, mono: true, height: 32, label: Texts.Palette_AddProject).Id("fd.addProject.path");
        async void Add()
        {
            var path = box.Text.Trim().Trim('"');
            if (!System.IO.Directory.Exists(path)) { box.Focus(FocusState.Programmatic); return; }
            if (await services.Threads.CreateProjectAsync(new System.IO.DirectoryInfo(path).Name, path)) Close();
        }
        box.KeyDown += (_, e) => { if (e.Key == VirtualKey.Enter) { Add(); e.Handled = true; } };
        var browse = SoftButton.Action(Texts.Project_Browse, height: 32, icon: AppIcon.Folder);
        browse.Click += async (_, _) => { if (await services.PickFolderAsync() is { } path) box.Text = path; };
        Content = Kit.Box(Kit.Column(14, Kit.Text(Texts.Palette_AddProject, 15, "Fg", FontWeights.SemiBold).Heading(1), Kit.Line(7, ("*", box), ("Auto", browse)),
            Kit.Row(8, SoftButton.Action(Texts.Setting_Cancel, Close), SoftButton.Action(Texts.Palette_AddProject, Add, prominent: true).Id("fd.addProject.add")).With(r => r.HorizontalAlignment = HorizontalAlignment.Right)),
            "Palette", "PaletteBorder", 16, new Thickness(20)).With(b => { b.Width = 520; Motion.Shadow(b, 48); });
        Loaded += (_, _) => box.Focus(FocusState.Programmatic);
    }
}
