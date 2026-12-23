using Fondation.App.Chats;
using Fondation.App.Commands;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.ChatViews;

/// <summary>Under the title of the sidebar: the search, the projects it is limited to, New chat (sidebarSearchRow).</summary>
public sealed partial class SearchRow : UserControl
{
    private readonly AppServices services;
    private readonly SidebarViewModel list;
    private readonly SoftButton button, recent, clear, scope, compose;
    private readonly TextBox field;
    private readonly Grid active;

    public SearchRow(ListContext context)
    {
        IsTabStop = false;
        services = context.Services;
        list = context.List;
        button = SoftButton.OfRow(Kit.Row(8, Kit.Icon(AppIcon.Search), Kit.Text(Texts.Shell_Search, 14, "FgMuted")).With(r => r.Padding = new Thickness(8, 0, 8, 0)), Start, 30)
            .Named(Texts.Shell_SearchThreads, "fd.sidebar.search");
        field = Fields.Text("", Texts.Shell_Search, double.NaN, height: 32, label: Texts.Shell_SearchThreads).Id("fd.sidebar.searchField");
        field.Background = Tokens.Brush("FieldBg");
        field.Padding = new Thickness(30, 6, 28, 0);
        recent = SoftButton.OfIcon(AppIcon.Clock, Texts.Search_Recent, null, 20, 11).Id("fd.sidebar.recent");
        recent.Click += (_, _) => ChatMenuFlyout.Show(recent,
        [
            .. list.RecentSearches.Select(q => new ChatMenuItem(q, Run: () => { field.Text = q; field.Focus(FocusState.Programmatic); })),
            new(Texts.Search_ClearHistory, Run: () => { list.ClearSearchHistory(); field.Text = ""; Buttons(); }) { SeparatorBefore = true },
        ]);
        clear = SoftButton.OfIcon(AppIcon.Clear, Texts.Search_Clear, () => { field.Text = ""; field.Focus(FocusState.Programmatic); }, 20, 12).Id("fd.sidebar.searchClear");
        active = new Grid
        {
            Children =
            {
                field, Kit.Icon(AppIcon.Search).With(i => { i.HorizontalAlignment = HorizontalAlignment.Left; i.IsHitTestVisible = false; }).Pad(8, 0, 0, 0),
                Kit.Row(0, recent, clear).With(r => { r.HorizontalAlignment = HorizontalAlignment.Right; r.VerticalAlignment = VerticalAlignment.Center; }).Pad(0, 0, 4, 0),
            },
        }.Shown(false);
        field.TextChanged += (_, _) => { list.Search = field.Text; Buttons(); };
        field.LostFocus += (_, _) =>
        {
            // The menu of the recent searches takes the focus too.
            if (field.Text.Length == 0 && FocusStateOf(recent) == FocusState.Unfocused && !recent.IsPointerOver) End();
        };
        field.KeyDown += (_, e) =>
        {
            if (e.Key == VirtualKey.Escape) { End(); button.Focus(FocusState.Programmatic); e.Handled = true; }
            else if (e.Key == VirtualKey.Enter && list.FirstThreadId is { } id) { list.RememberSearch(); services.Shell.Open(id); e.Handled = true; }
        };

        scope = new SoftButton { Width = 28, Height = 28 }.Colors(null, "FgHover").Tip(Texts.Projects_Title).Named(Texts.Projects_Title, "fd.sidebar.scope");
        scope.Click += (_, _) =>
        {
            var flyout = new Flyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft, FlyoutPresenterStyle = Popups.Bare() };
            flyout.Content = new ScopeMenu(services, list, flyout.Hide);
            flyout.Opened += (_, _) => scope.Background = Tokens.Brush("Fg06");
            flyout.Closed += (_, _) => scope.Background = Tokens.Clear;
            flyout.ShowAt(scope);
        };
        compose = SoftButton.OfIcon(AppIcon.NewChat, Texts.Shell_NewChat, () =>
        {
            // With Shift, in the project on screen.
            if (RowSurface.Down(VirtualKey.Shift) && services.Shell.ActiveProject is { } p) services.Shell.StartDraft(p.Id);
            else services.Commands.Run("chat.new");
        }).Id("fd.sidebar.newThread");
        Content = Kit.Line(4, ("*", new Grid { Children = { button, active } }), ("Auto", scope), ("Auto", compose)).With(g => { g.MinHeight = 48; g.Padding = new Thickness(10, 0, 6, 0); });

        void Changed(object? _, object __) => Scope();
        this.While(() => { list.Rows.CollectionChanged += Changed; services.Prefs.Changed += Follow; Scope(); }, () => { list.Rows.CollectionChanged -= Changed; services.Prefs.Changed -= Follow; });
        services.Commands.Handle("sidebar.search", Start);
        Buttons();
        Scope();
    }

    private static FocusState FocusStateOf(Control c) => c.FocusState;

    private void Follow(string key)
    {
        if (SidebarViewModel.Follows(key)) DispatcherQueue.TryEnqueue(Scope);
    }

    private void Scope()
    {
        var now = list.Scope;
        scope.Shown(list.Advanced || now != "all");
        scope.Content = list.ScopedProject is { } p ? new ProjectBadge { ProjectName = p.Name, Size = 16 }
            : now == "none" ? new ProjectBadge { HasProject = false, Size = 15 } : Kit.Icon(AppIcon.Folder);
        AutomationProperties.SetItemStatus(scope, list.ScopedProject?.Name ?? (now == "none" ? Texts.Projects_None : Texts.Projects_All));
        var key = services.Keys.Hint("chat.new") ?? "Ctrl+N";
        var tip = !list.Advanced ? Texts.NewChat_Simple : services.Shell.ActiveProject is null ? Texts.NewChat_Advanced : Texts.NewChat_InProject;
        compose.Tip(tip.Fill(("key", key))).Named(list.Advanced ? Texts.NewChat_Advanced.Replace(" ({key})", "") : Texts.Shell_NewChat);
    }

    private void Buttons()
    {
        recent.Shown(field.Text.Length == 0 && list.RecentSearches.Count > 0);
        clear.Shown(field.Text.Length > 0);
    }

    private void Start()
    {
        button.Shown(false);
        active.Shown(true);
        Buttons();
        field.Focus(FocusState.Programmatic);
    }

    private void End()
    {
        field.Text = "";
        active.Shown(false);
        button.Shown(true);
    }
}

/// <summary>Flyouts whose content draws its own frame.</summary>
internal static class Popups
{
    public static Style Bare(double most = 760) => new(typeof(FlyoutPresenter))
    {
        Setters =
        {
            new Setter(PaddingProperty, new Thickness(0)), new Setter(MaxWidthProperty, most), new Setter(MaxHeightProperty, 900.0), new Setter(MinWidthProperty, 0.0), new Setter(MinHeightProperty, 0.0),
            new Setter(CornerRadiusProperty, new CornerRadius(12)), new Setter(ScrollViewer.VerticalScrollModeProperty, ScrollMode.Disabled), new Setter(ScrollViewer.HorizontalScrollModeProperty, ScrollMode.Disabled),
            new Setter(ScrollViewer.VerticalScrollBarVisibilityProperty, ScrollBarVisibility.Disabled), new Setter(ScrollViewer.HorizontalScrollBarVisibilityProperty, ScrollBarVisibility.Disabled),
        },
    };

    private static DependencyProperty PaddingProperty => Control.PaddingProperty;
    private static DependencyProperty MaxWidthProperty => FrameworkElement.MaxWidthProperty;
    private static DependencyProperty MaxHeightProperty => FrameworkElement.MaxHeightProperty;
    private static DependencyProperty MinWidthProperty => FrameworkElement.MinWidthProperty;
    private static DependencyProperty MinHeightProperty => FrameworkElement.MinHeightProperty;
    private static DependencyProperty CornerRadiusProperty => Control.CornerRadiusProperty;
}

/// <summary>Which projects the list shows, and what can be done to each (ProjectScopeMenu of MacChrome.swift).</summary>
public sealed partial class ScopeMenu : UserControl
{
    private readonly AppServices services;
    private readonly SidebarViewModel list;
    private readonly Action close;
    private readonly StackPanel rows = new() { Padding = new Thickness(4) };
    private string query = "";

    public ScopeMenu(AppServices services, SidebarViewModel list, Action close)
    {
        (this.services, this.list, this.close) = (services, list, close);
        IsTabStop = false;
        Width = 286;
        var field = PaletteFrame.Field(Texts.Projects_Search, Texts.Projects_SearchLabel, "fd.scope.search");
        field.MinHeight = 26;
        field.Height = 28;
        field.Padding = new Thickness(0, 4, 0, 0);
        var line = new Border { Height = 1, Background = Tokens.Brush("Hairline") };
        field.GotFocus += (_, _) => line.Background = Tokens.Brush("FocusRing");
        field.LostFocus += (_, _) => line.Background = Tokens.Brush("Hairline");
        field.TextChanged += (_, _) => { query = field.Text.Trim(); Draw(); };
        Content = Kit.Column(0,
            Kit.Column(6, Kit.Line(6, ("Auto", Kit.Icon(AppIcon.Search)), ("*", field)), line).Pad(12, 10, 12, 0),
            new ScrollViewer { Content = rows, MaxHeight = 420, HorizontalScrollMode = ScrollMode.Disabled });
        Loaded += (_, _) => field.Focus(FocusState.Programmatic);
        Draw();
    }

    private bool Matches(string text) => query.Length == 0 || text.Contains(query, StringComparison.CurrentCultureIgnoreCase);

    private void Draw()
    {
        rows.Children.Clear();
        if (Matches(Texts.Projects_Add)) rows.Children.Add(Row(Kit.Icon(AppIcon.NewFolder, 15), Texts.Projects_Add, false, () => { close(); services.Commands.Run("addProject"); }, "add"));
        if (Matches(Texts.Projects_All)) rows.Children.Add(Row(AllIcon(), Texts.Projects_All, list.Scope == "all", () => Choose("all"), "all"));
        var pinned = services.PinnedProjects;
        var found = services.Shell.Projects.Where(p => Matches(p.Name)).OrderByDescending(p => pinned.Contains(p.Id)).ThenBy(p => p.Name.ToLowerInvariant(), StringComparer.Ordinal).ToList();
        foreach (var p in found) rows.Children.Add(Row(new ProjectBadge { ProjectName = p.Name, Size = 16 }, p.Name, list.Scope == p.Id, () => Choose(p.Id), p.Id, p, pinned.Contains(p.Id)));
        var none = Matches(Texts.Projects_None);
        if (none) rows.Children.Add(Row(new ProjectBadge { HasProject = false, Size = 15 }, Texts.Projects_None, list.Scope == "none", () => Choose("none"), "none", gear: true));
        if (found.Count == 0 && !none) rows.Children.Add(Kit.Text(Texts.Projects_NoMatch, 13, "FgMuted").Pad(8, 8, 8, 8));
    }

    private Grid AllIcon()
    {
        var grid = new Grid { Width = 16, Height = 16, Children = { Kit.Icon(AppIcon.Folder, 15) } };
        if (list.Scope == "all")
        {
            grid.Children.Add(Kit.Icon(AppIcon.CheckCircle, 9, "AuBlue").With(i => { i.Foreground = Tokens.Fixed(0x3B82F6); i.IconVariant = FluentIcons.Common.IconVariant.Filled; i.HorizontalAlignment = HorizontalAlignment.Right; i.VerticalAlignment = VerticalAlignment.Bottom; }).Pad(0, 0, -3, -3));
        }
        return grid;
    }

    private void Choose(string scope)
    {
        list.SetScope(scope);
        close();
    }

    private Grid Row(UIElement icon, string title, bool selected, Action choose, string id, ProjectInfo? project = null, bool pinned = false, bool gear = false)
    {
        var row = SoftButton.OfRow(Kit.Row(8, icon, Kit.Text(title, 14, "Fg").With(t => t.MaxWidth = 180)).With(r => r.Padding = new Thickness(8, 0, 8, 0)), choose, 32, 4)
            .Colors(selected ? "Fg06" : null, "Fg08").Named(title, "fd.scope." + id).State(selected ? "selected" : "");
        var settings = project is null && !gear ? null
            : SoftButton.OfIcon(AppIcon.Settings, Texts.Projects_Settings.Fill(("title", title)), () => { close(); services.OpenSettings("projects"); }, 24, 14);
        SoftButton? pin = null;
        if (project is not null)
        {
            var name = (pinned ? Texts.Projects_Unpin : Texts.Projects_Pin).Fill(("title", title));
            pin = SoftButton.OfIcon(pinned ? AppIcon.Unpin : AppIcon.Pin, name, () => { services.TogglePinnedProject(project.Id); Draw(); }, 24, 14);
            if (pinned) ((RoleIcon)pin.Content).IconVariant = FluentIcons.Common.IconVariant.Filled;
        }
        var ends = Kit.Row(0, settings, pin).With(r => { r.HorizontalAlignment = HorizontalAlignment.Right; r.VerticalAlignment = VerticalAlignment.Center; }).Pad(0, 0, 4, 0);
        // The keyboard shows them too, else only the pointer could reach them.
        void Reveal(bool on)
        {
            if (settings is not null) settings.Opacity = on ? 1 : 0;
            if (pin is not null) pin.Opacity = on || pinned ? 1 : 0;
        }
        var grid = new Grid { Background = Tokens.Clear, Children = { row, ends } };
        grid.PointerEntered += (_, _) => Reveal(true);
        grid.PointerExited += (_, _) => Reveal(false);
        grid.GotFocus += (_, _) => Reveal(true);
        grid.LostFocus += (_, _) => Reveal(false);
        Reveal(false);
        return grid;
    }
}
