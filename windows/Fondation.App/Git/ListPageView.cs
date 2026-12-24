using Fondation.App.Controls;
using Fondation.App.Git;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Windows.System;

namespace Fondation.App.GitViews;

/// <summary>One of the four buttons of the bar of a list, and its menu.</summary>
internal sealed record ListControl(string Id, AppIcon Icon, Func<string> Title, string MoreTitle, Func<string> Label, Func<IReadOnlyList<ActivityMenuItem>> Items, bool Chevron = false, Func<bool>? Badge = null, Func<string>? MoreValue = null);

/// <summary>
/// The bar of the lists (ActivityHeaderBar): the kind, the search, the menus in one frame, refresh. In a narrow
/// column the menus are behind one button.
/// </summary>
internal sealed partial class ListHeader : Grid
{
    /// <summary>The bar with its margins: 720 on the Mac, less the 28 of its sides.</summary>
    private const double CompactBelow = 692;

    private readonly IReadOnlyList<ListControl> controls;
    private readonly Border group = new() { Height = 28, CornerRadius = new CornerRadius(7), BorderThickness = new Thickness(1), Background = Tokens.Brush("AuControl"), BorderBrush = Tokens.Brush("AuControlBorder") };
    private readonly Grid more;
    private readonly Border moreBadge;
    private readonly SoftButton refresh;
    private readonly RoleIcon refreshIcon;
    private readonly FrameworkElement title;
    private readonly Func<IReadOnlyList<ActivityMenuItem>> kinds;
    private Storyboard? turning;
    private string drawn = "";

    public ListHeader(FrameworkElement title, string placeholder, Action<string> search, IReadOnlyList<ListControl> controls, string refreshLabel, Action reload, string id, Func<IReadOnlyList<ActivityMenuItem>> kinds)
    {
        (this.title, this.kinds) = (title.Pad(0, 0, 6, 0), kinds);
        this.controls = controls;
        Search = Activity.Search(placeholder, search, 28, false).Id(id + ".search");
        Search.FontSize = 13;
        moreBadge = Badge();
        more = new Grid { Children = { SoftButton.OfIcon(AppIcon.More, Texts.List_MoreControls, () => Activity.ShowMenu(more!, MoreItems(), true), 28, 14, "AuMuted").Id(id + ".more"), moreBadge } };
        refresh = SoftButton.OfIcon(AppIcon.Refresh, refreshLabel, reload, 28, 14, "AuMuted").Colors("AuControl", "AuFgHover", "AuControlBorder").Id(id + ".refresh");
        refresh.CornerRadius = new CornerRadius(7);
        refreshIcon = (RoleIcon)refresh.Content;
        refreshIcon.RenderTransformOrigin = new(0.5, 0.5);
        refreshIcon.RenderTransform = new RotateTransform();
        var line = Kit.Line(10, ("Auto", title), ("*", Activity.WithGlass(Search).With(g => g.MinWidth = 140)), ("Auto", group), ("Auto", more), ("Auto", refresh));
        line.VerticalAlignment = VerticalAlignment.Center;
        Children.Add(line);
        SizeChanged += (_, _) => Fit();
        TitleBarControls = [title, Search, group, more, refresh];
        Draw(false, "");
    }

    public TextBox Search { get; }
    public IReadOnlyList<FrameworkElement> TitleBarControls { get; }

    /// <summary>What the menus say now; the mark of refresh turns while the list is read.</summary>
    public void Draw(bool loading, string refreshTip)
    {
        var now = string.Join('|', controls.Select(c => $"{c.Title()}{c.Badge?.Invoke()}{c.Label()}"));
        if (now != drawn)
        {
            drawn = now;
            var row = Kit.Row(0);
            foreach (var c in controls)
            {
                if (row.Children.Count > 0) row.Children.Add(new Border { Width = 1, Height = 16, Background = Tokens.Brush("AuControlBorder") });
                row.Children.Add(Button(c));
            }
            group.Child = row;
        }
        moreBadge.Shown(controls.Any(c => c.Badge?.Invoke() == true));
        refresh.Tip(refreshTip);
        if (loading == turning is not null) return;
        turning?.Stop();
        turning = null;
        if (loading && !Motion.Reduced) turning = Motion.To(refreshIcon.RenderTransform, "Angle", 360, TimeSpan.FromMilliseconds(900), 0, forever: true);
    }

    private static Border Badge() => new()
    {
        Width = 6, Height = 6, CornerRadius = new CornerRadius(3), Background = Tokens.Brush("AuBlue"), HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top, IsHitTestVisible = false, Margin = new Thickness(0, 4, 4, 0),
    };

    private static SoftButton Button(ListControl c)
    {
        var face = Kit.Row(5, Kit.Icon(c.Icon, 14, "AuMuted"), Kit.Text(c.Title(), 13, "AuFg", FontWeights.Medium), c.Chevron ? Kit.Icon(AppIcon.Expand, 11, "AuMuted").With(i => i.Opacity = 0.7) : null);
        var on = c.Badge?.Invoke() == true;
        var b = new SoftButton { MinHeight = 26, CornerRadius = new CornerRadius(0), Padding = new Thickness(9, 0, 9, 0), Content = on ? new Grid { Children = { face, Badge().With(x => x.Margin = new Thickness(0, -2, -6, 0)) } } : face }.Colors(null, "AuFgHover");
        b.Does(() => Activity.ShowMenu(b, c.Items(), true));
        return b.Tip(c.Label()).Named(c.Label(), "fd.list." + c.Id).State(on ? Texts.List_On : "");
    }

    /// <summary>The menus one under the other. Each is a submenu: the Mac opens the menu again in its place.</summary>
    private List<ActivityMenuItem> MoreItems() =>
        [.. title.Visibility == Visibility.Visible ? [] : kinds(), .. controls.Select((c, i) => new ActivityMenuItem("more." + c.Id, c.MoreTitle) { Icon = c.Icon, Value = c.MoreValue?.Invoke() ?? (c.Badge?.Invoke() == true ? Texts.List_On : ""), Items = c.Items(), SeparatorBefore = i == 0 && title.Visibility != Visibility.Visible })];

    private void Fit()
    {
        var compact = ActualWidth < CompactBelow * ForgeKit.TextScale;
        group.Shown(!compact);
        more.Shown(compact);
        // Too narrow for the switch and the search: the switch goes into the menu.
        title.Shown(ActualWidth >= 440 * ForgeKit.TextScale);
    }
}

/// <summary>
/// The rows of a list, kept by their key: a new answer changes only the rows that changed. The arrows move the
/// chosen one, Enter opens it.
/// </summary>
internal sealed partial class RowsView : UserControl
{
    private readonly StackPanel stack = new() { Spacing = 2, Padding = new Thickness(0, 0, 0, 48) };
    private readonly ContentControl top = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
    private readonly StackPanel rows = new() { Spacing = 2 };
    private readonly ContentControl foot = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
    private readonly Dictionary<string, (object Item, FrameworkElement View)> views = [];
    private object? footState;

    public RowsView(string name, string id)
    {
        stack.Children.Add(top);
        stack.Children.Add(rows);
        stack.Children.Add(foot);
        Scroll = new ScrollViewer { Content = stack, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden, HorizontalScrollMode = ScrollMode.Disabled, IsTabStop = false };
        Content = Scroll;
        IsTabStop = true;
        UseSystemFocusVisuals = true;
        this.Named(name, id);
        KeyDown += (_, e) =>
        {
            var by = e.Key switch { VirtualKey.Down => 1, VirtualKey.Up => -1, _ => 0 };
            if (by != 0) Moved?.Invoke(by); else if (e.Key == VirtualKey.Enter) Entered?.Invoke(); else return;
            e.Handled = true;
        };
    }

    public ScrollViewer Scroll { get; }
    public event Action<int>? Moved;
    public event Action? Entered;

    public UIElement? Top { get => top.Content as UIElement; set => top.Content = value; }

    public IReadOnlyList<string> Keys { get; private set; } = [];

    public void Set<T>(IReadOnlyList<T> items, Func<T, string> key, Func<T, object> state, Func<T, FrameworkElement> make)
    {
        var keep = new HashSet<string>();
        var at = 0;
        foreach (var item in items)
        {
            var (k, s) = (key(item), state(item));
            keep.Add(k);
            if (!views.TryGetValue(k, out var v) || !Equals(v.Item, s))
            {
                var next = make(item);
                if (v.View is not null) rows.Children.Remove(v.View);
                views[k] = v = (s, next);
            }
            if (at < rows.Children.Count && ReferenceEquals(rows.Children[at], v.View)) { at++; continue; }
            rows.Children.Remove(v.View);
            rows.Children.Insert(at++, v.View);
        }
        foreach (var gone in views.Keys.Where(k => !keep.Contains(k)).ToList())
        {
            rows.Children.Remove(views[gone].View);
            views.Remove(gone);
        }
        Keys = [.. items.Select(key)];
    }

    public FrameworkElement? RowOf(string key) => views.GetValueOrDefault(key).View;

    /// <summary>The row under a point of the list.</summary>
    public string? At(double y) => Keys.FirstOrDefault(k => views[k].View is { } v && v.TransformToVisual(rows).TransformPoint(new(0, 0)).Y is var from && from <= y && y < from + v.ActualHeight + 2);

    public UIElement Rows => rows;

    /// <summary>The foot asks for the next page when it comes on screen; a new one asks again.</summary>
    public void SetFoot((bool Failed, bool Loading)? phase, int token, string noun, Action more, Action retry)
    {
        object state = (phase, token);
        if (Equals(state, footState)) return;
        footState = state;
        foot.Content = phase switch
        {
            null => null,
            { Failed: true } => Activity.ListFooter(ListPhase.Failed, noun, retry),
            { Loading: true } => Activity.ListFooter(ListPhase.Loading, noun, more),
            _ => Activity.ListFooter(ListPhase.End, noun, more),
        };
    }

    public void BringIntoView(string key) => RowOf(key)?.StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false, VerticalOffset = 0 });
}

/// <summary>A row of a list (ActivityRowChrome): under the pointer, chosen, or marked by a sweep.</summary>
internal partial class ForgeRow : ChatViews.RowSurface
{
    private readonly Border chrome;
    private readonly Action open;
    private readonly Func<IReadOnlyList<ActivityMenuItem>> menu;
    private CancellationTokenSource? resting;

    public ForgeRow(UIElement content, string name, string id, Action open, Func<IReadOnlyList<ActivityMenuItem>> menu, Action rested)
    {
        (this.open, this.menu) = (open, menu);
        // The list has the keyboard: the arrows go from row to row.
        IsTabStop = false;
        chrome = new Border { CornerRadius = new CornerRadius(8), Padding = new Thickness(12, 9, 12, 9), BorderThickness = new Thickness(1), Child = content };
        Content = new Grid { Children = { chrome } };
        this.Named(name, id);
        ContextRequested += (_, e) =>
        {
            Activity.Menu(menu()).ShowAt(this, new Microsoft.UI.Xaml.Controls.Primitives.FlyoutShowOptions { Position = e.TryGetPosition(this, out var at) ? at : null });
            e.Handled = true;
        };
        HoverChanged += on =>
        {
            resting?.Cancel();
            if (!on) return;
            // A pointer that rests: what it is about to open is read ahead.
            _ = Rest((resting = new()).Token);
        };
        async Task Rest(CancellationToken stop)
        {
            try { await Task.Delay(180, stop); }
            catch (OperationCanceledException) { return; }
            rested();
        }
        Paint();
    }

    public event Action<bool>? HoverChanged;
    public bool Hover => IsHovered;
    public bool Selected { get; private set; }
    public bool Danger { get; private set; }

    public void Set(bool selected, bool danger)
    {
        if (selected == Selected && danger == Danger) return;
        (Selected, Danger) = (selected, danger);
        State = selected ? "selected" : "";
        Paint();
    }

    protected override void Press(bool ctrl, bool shift) => open();

    protected override void Hovered(bool on)
    {
        Paint();
        // The pointer can enter while the list is laid out: nothing is added or removed at that moment.
        DispatcherQueue.TryEnqueue(() => HoverChanged?.Invoke(IsHovered));
    }

    private void Paint()
    {
        chrome.Background = Danger ? Tokens.Brush("Removed", 0.12) : Selected ? Tokens.Brush("AuBlue", Tokens.Dark ? 0.16 : 0.10) : IsHovered ? Tokens.Brush("AuFg", 0.045) : Tokens.Clear;
        chrome.BorderBrush = Selected ? Tokens.Brush("AuBlue", 0.35) : Tokens.Clear;
    }
}

/// <summary>
/// The line under the title of a row (ActivityMetaLine): what does not fit goes, the labels first, then the name of
/// the project, then the author.
/// </summary>
internal sealed partial class MetaLine : Panel
{
    private readonly FrameworkElement project, author;
    private readonly FrameworkElement? two, none;

    public MetaLine(AppServices services, string projectName, ulong number, string by, string updatedAt, IReadOnlyList<string> labels)
    {
        Height = 18 * ForgeKit.TextScale;
        TextBlock Word(string text) => Kit.Text(text, 12, "AuMuted");
        TextBlock Dot() => Word("·").With(t => t.Opacity = 0.7);
        Children.Add(new ProjectBadge { ProjectName = projectName, Size = 13, VerticalAlignment = VerticalAlignment.Center }.Tip(projectName));
        Children.Add(project = Word(projectName));
        Children.Add(Word($"#{number}").Digits());
        Children.Add(author = Kit.Row(5, Dot(), Word(by)));
        Children.Add(Dot());
        Children.Add(Word(ForgeKit.Age(updatedAt)).Tip(ForgeKit.Moment(services, updatedAt)));
        if (labels.Count > 0)
        {
            Children.Add(two = ForgeKit.LabelStrip(labels, 2).Pad(4, 0, 0, 0));
            Children.Add(none = ForgeKit.LabelStrip(labels, 0).Pad(4, 0, 0, 0));
        }
        SizeChanged += (_, _) => Clip = new RectangleGeometry { Rect = new(0, 0, ActualWidth, ActualHeight) };
    }

    private HashSet<UIElement> shown = [];

    protected override Windows.Foundation.Size MeasureOverride(Windows.Foundation.Size available)
    {
        foreach (var c in Children) c.Measure(new(double.PositiveInfinity, Height));
        HashSet<UIElement> All(params UIElement?[] without) => [.. Children.Where(c => !without.Contains(c))];
        // The first that fits.
        foreach (var next in new[] { All(none), All(two), All(two, none), All(two, none, project), All(two, none, project, author) })
        {
            shown = next;
            if (Total(next) <= available.Width) break;
        }
        return new(Math.Min(available.Width, Total(shown)), Height);
    }

    private static double Total(IEnumerable<UIElement> all) => all.Sum(c => c.DesiredSize.Width + 5) - 5;

    protected override Windows.Foundation.Size ArrangeOverride(Windows.Foundation.Size final)
    {
        var x = 0.0;
        foreach (var c in Children)
        {
            var d = c.DesiredSize;
            if (!shown.Contains(c)) { c.Arrange(new(-10_000, 0, d.Width, d.Height)); continue; }
            c.Arrange(new(x, Math.Max(0, (Height - d.Height) / 2), d.Width, d.Height));
            x += d.Width + 5;
        }
        return final;
    }
}

/// <summary>The title of the bar: the switch between the two lists, or a plain title when one is off.</summary>
internal static class KindToggle
{
    public static FrameworkElement Of(AppServices services, string current)
    {
        var (pulls, issues) = (services.Prefs.Bool("pref.nav.prs"), services.Prefs.Bool("pref.nav.issues"));
        if (!(pulls && issues)) return Kit.Text(current == PageIds.Issues ? Texts.Issues_Title : Texts.Pulls_Title, 14, "Fg", FontWeights.Medium).Heading(1).Id("fd.page.title");
        return new Segmented([(PageIds.PullRequests, Texts.Pulls_Title), (PageIds.Issues, Texts.Issues_Title)], current, to => services.Post(() => services.Shell.ShowPage(to)), Texts.List_Kinds) { Width = 210 * ForgeKit.TextScale }.Id("fd.list.kind");
    }

    /// <summary>The same choice as lines of the menu of a narrow page.</summary>
    public static IReadOnlyList<ActivityMenuItem> Items(AppServices services, string current) => !(services.Prefs.Bool("pref.nav.prs") && services.Prefs.Bool("pref.nav.issues")) ? [] :
    [
        new("kind.pulls", Texts.Pulls_Title) { Icon = AppIcon.PullRequest, Checked = current == PageIds.PullRequests, Run = () => services.Shell.ShowPage(PageIds.PullRequests) },
        new("kind.issues", Texts.Issues_Title) { Icon = AppIcon.IssueOpen, Checked = current == PageIds.Issues, Run = () => services.Shell.ShowPage(PageIds.Issues) },
    ];
}

/// <summary>The menus the two lists share.</summary>
internal static class ListMenus
{
    public static List<ActivityMenuItem> Views<T>(AppServices services, ActivityList<T> list)
    {
        var views = list.Views;
        var items = new List<ActivityMenuItem> { new("views.save", Texts.List_SaveView) { Icon = AppIcon.Add, Run = () => _ = SaveAsync(services, list) } };
        items.AddRange(views.Select((v, i) => new ActivityMenuItem("views.v." + v.name, v.name) { Icon = AppIcon.Bookmark, SeparatorBefore = i == 0, Run = () => list.Apply(v) }));
        if (views.Count > 0) items.Add(new("views.delete", Texts.List_DeleteView)
        {
            Icon = AppIcon.Delete, SeparatorBefore = true, Items = [.. views.Select(v => new ActivityMenuItem("views.del." + v.name, v.name) { Icon = AppIcon.Bookmark, Run = () => list.DeleteView(v.name) })],
        });
        return items;
    }

    private static async Task SaveAsync<T>(AppServices services, ActivityList<T> list)
    {
        if (services.MainRoot() is { } root && await ForgeKit.FieldAsync(root, Texts.List_ViewTitle, "", Texts.List_ViewName, Texts.List_ViewSave) is { } name) list.SaveView(name);
    }

    /// <summary>A filter as a submenu; its value is written beside it.</summary>
    public static ActivityMenuItem Choice<T>(ActivityList<T> list, string setting, string title, AppIcon icon, IReadOnlyList<(string, string, AppIcon)> options, bool separator = false, string? value = null)
    {
        var now = list.Setting(setting);
        var item = ActivityMenuItem.Choice(title, options, now, v => list.Set(setting, v), icon);
        return item with { SeparatorBefore = separator, Value = value ?? (item.Value.Length > 0 ? item.Value : now) };
    }
}
