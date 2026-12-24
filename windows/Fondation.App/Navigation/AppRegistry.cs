using Fondation.App.Commands;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Microsoft.UI.Xaml;

namespace Fondation.App.Navigation;

/// <summary>
/// A page that takes the place of the conversation. <see cref="Create"/> gets its argument (a bot, an
/// automation); the view is kept for as long as the argument is the same.
/// </summary>
public sealed record PageSpec(string Id, string Title, Func<AppServices, string?, UIElement> Create);

/// <summary>A tab of the right panel. <paramref name="Letter"/>: its key in the list of surfaces.</summary>
public sealed record SurfaceSpec(string Id, string Title, AppIcon Icon, char Letter, Func<AppServices, UIElement> Create)
{
    /// <summary>What the tab says now (the title of a page); it is asked again on <see cref="AppRegistry.TabsChanged"/>.</summary>
    public Func<AppServices, string>? TabTitle { get; init; }

    /// <summary>Lines of its own at the top of the menu of the tab; without an action, the line is off.</summary>
    public Func<AppServices, IEnumerable<(string Title, Action? Run)>>? TabMenu { get; init; }

    /// <summary>The setting that keeps the name a person gave the tab: it can be renamed.</summary>
    public string? NameKey { get; init; }

    /// <summary>Listed only in the advanced interface.</summary>
    public bool Advanced { get; init; }

    /// <summary>Another window can show it: "Open in a window".</summary>
    public bool PopsOut { get; init; } = true;

    /// <summary>False until its area builds it: the panel says so.</summary>
    public bool Built { get; init; } = true;
}

/// <summary>Where the overlay is and what is behind it.</summary>
public enum OverlayFrame
{
    /// <summary>A sheet in the middle, at most 1280 x 960, black 80 percent behind: settings, usage.</summary>
    Sheet,
    /// <summary>At its own size, its top at a quarter of the window, black 64 percent and a blur behind: palette, Add project.</summary>
    Palette,
    /// <summary>At its own size in the middle, black 64 percent behind: a dialog.</summary>
    Dialog,
    /// <summary>The whole window: the welcome guide.</summary>
    Full,
}

public sealed record OverlaySpec(string Id, OverlayFrame Frame, Func<AppServices, object?, UIElement> Create);

/// <summary>What draws one item of a thread.</summary>
/// <param name="Item">As the core gives it now; <see cref="ITimelineRow.Update"/> brings the next ones.</param>
public sealed record RowContext(AppServices Services, string ThreadId, TimelineEntry Item)
{
    /// <summary>The panel of the sub-agents shows a thread that takes no answer: no buttons.</summary>
    public bool ReadOnly { get; init; }

    /// <summary>The page the row is in: the open thread, or that of a sub-agent.</summary>
    internal ThreadPageViewModel? Page { get; init; }

    /// <summary>In a side chat, only what asks something can be acted on.</summary>
    internal static bool IsClosed(ThreadPageViewModel page, TimelineEntry item) =>
        page.Side && item.Type is not ("approval_request" or "user_input_request" or "secret_request" or "proposed_plan" or "feedback_request" or "handoff_request" or "link_request");
}

/// <summary>A row that can take a new state of its item in place, while a text is being written.</summary>
public interface ITimelineRow
{
    void Update(TimelineEntry item);
}

/// <summary>The places of the window an area fills without touching the shell. In each, from the lowest order to the highest.</summary>
public enum Slot
{
    /// <summary>Beside the wordmark: the bell.</summary>
    SidebarTitle,
    /// <summary>Under the title: the search, the projects, New chat.</summary>
    SidebarSearch,
    /// <summary>Under the search field: Health.</summary>
    SidebarNavigation,
    /// <summary>In the list that scrolls: bots, automations; the threads are at order 100.</summary>
    SidebarList,
    /// <summary>Above the foot: alerts, the connection.</summary>
    SidebarNotice,
    /// <summary>The foot, from the left: settings is at order 0.</summary>
    SidebarFooter,
    /// <summary>The foot, at the right: the account and its limits.</summary>
    AccountBar,

    /// <summary>Over the whole column, never in the way of the pointer: what a dropped folder does.</summary>
    SidebarOverlay,

    /// <summary>In place of the title of the thread; without any, the shell writes project and title.</summary>
    ThreadTitle,
    /// <summary>At the right of the title: git, editor, details. The button of the panel is at order 100.</summary>
    ThreadActions,
    /// <summary>Over the timeline, across: the find bar.</summary>
    ThreadTop,
    /// <summary>Over the timeline, wherever it places itself: details card, minimap, Scroll to end.</summary>
    ThreadOverlay,
    /// <summary>The last line of the timeline: the working row.</summary>
    ThreadEnd,
    /// <summary>Between the timeline and the composer: approvals, questions, plans. The banners are at order 0.</summary>
    AboveComposer,
    /// <summary>The composer. One only: the last one registered.</summary>
    Composer,
    /// <summary>Attached above the composer, its bottom under it: the open question.</summary>
    ComposerDrawer,
    /// <summary>In the foot of the composer, from the left: attach, model, permissions.</summary>
    ComposerStart,
    /// <summary>In the foot of the composer, before the send button: the microphone.</summary>
    ComposerEnd,
    /// <summary>The page of a new chat, above the composer: suggestions, recent projects.</summary>
    NewChat,

    /// <summary>In the card "Thread details", over the changes: the row of the git actions.</summary>
    DetailsGit,
    /// <summary>In the card "Thread details": the limits of the account of the thread.</summary>
    DetailsUsage,

    /// <summary>At the right of the tabs of the panel, before its own buttons.</summary>
    PanelActions,
    /// <summary>At the right of the title of the settings, before the cross.</summary>
    SettingsTitle,
    /// <summary>Over the whole window, never in the way of the pointer unless it draws something: banners of the notices.</summary>
    Window,
}

/// <summary>
/// What each area adds to the window. It is filled once at the start by the classes of <c>Areas/</c>; the
/// shell reads it and knows no area. README.md has an example of each.
/// </summary>
public sealed class AppRegistry(AppServices services)
{
    private readonly Dictionary<string, PageSpec> pages = [];
    private readonly Dictionary<string, SurfaceSpec> surfaces = [];
    private readonly Dictionary<string, OverlaySpec> overlays = [];
    private readonly Dictionary<string, Func<AppServices, UIElement>> settings = [];
    private readonly Dictionary<string, Func<RowContext, FrameworkElement>> rows = [];
    private readonly Dictionary<Slot, List<(double Order, Func<AppServices, UIElement> Create)>> slots = [];
    private readonly List<(AppMenu Menu, string After)> menus = [];

    public AppServices Services => services;

    /// <summary>The same id again replaces the first: an area takes the place of its placeholder.</summary>
    public void Page(PageSpec page) => pages[page.Id] = page;

    public void Surface(SurfaceSpec surface) => surfaces[surface.Id] = surface;

    public void Overlay(OverlaySpec overlay) => overlays[overlay.Id] = overlay;

    /// <summary>The content of a group of the settings, by its slug in <see cref="SettingsMap"/>.</summary>
    public void SettingsPage(string slug, Func<AppServices, UIElement> create)
    {
        if (SettingsMap.Group(slug) is null) throw new ArgumentException($"{slug} is not a group of SettingsMap");
        settings[slug] = create;
    }

    /// <summary>What draws the items of this type (<c>assistant_message</c>). <c>*</c>: those without one.</summary>
    public void TimelineRow(string type, Func<RowContext, FrameworkElement> create) => rows[type] = create;

    public void Fill(Slot slot, double order, Func<AppServices, UIElement> create)
    {
        if (!slots.TryGetValue(slot, out var list)) slots[slot] = list = [];
        list.Add((order, create));
    }

    /// <summary>A menu of the app, after the one with this id.</summary>
    public void Menu(AppMenu menu, string after = "chat") => menus.Add((menu, after));

    public PageSpec PageOf(string id) => pages.GetValueOrDefault(id) ?? new(id, id, (_, _) => new Placeholder(id));

    /// <summary>The surfaces in the order they were registered.</summary>
    public IReadOnlyList<SurfaceSpec> Surfaces => [.. surfaces.Values];

    public SurfaceSpec? SurfaceOf(string id) => surfaces.GetValueOrDefault(id);

    public OverlaySpec? OverlayOf(string id) => overlays.GetValueOrDefault(id);

    public UIElement SettingsOf(SettingsGroup group) => settings.TryGetValue(group.Slug, out var create) ? create(services) : new Placeholder(group.Name);

    public bool HasSettings(string slug) => settings.ContainsKey(slug);

    public FrameworkElement RowOf(RowContext context) => (rows.GetValueOrDefault(context.Item.Type) ?? rows["*"])(context);

    /// <summary>New views of what fills a place, in order.</summary>
    public IReadOnlyList<UIElement> Make(Slot slot) =>
        slots.TryGetValue(slot, out var list) ? [.. list.OrderBy(s => s.Order).Select(s => s.Create(services))] : [];

    public bool IsFilled(Slot slot) => slots.ContainsKey(slot);

    public IReadOnlyList<AppMenu> Menus
    {
        get
        {
            var all = AppMenus.All.ToList();
            foreach (var (menu, after) in menus) all.Insert(all.FindIndex(m => m.Id == after) + 1, menu);
            return all;
        }
    }

    /// <summary>The titles of the tabs of the panel may have changed.</summary>
    public event Action? TabsChanged;

    public void RefreshTabs() => TabsChanged?.Invoke();
}

/// <summary>Where a page is that its area has not built yet.</summary>
public sealed partial class Placeholder : Microsoft.UI.Xaml.Controls.UserControl
{
    public Placeholder(string title)
    {
        Content = new EmptyState(Texts.Shell_NotBuilt.Fill(("page", title)), Texts.Shell_NotBuiltDetail, AppIcon.Wrench).Pad(24, 24, 24, 24);
        IsTabStop = false;
        this.Id("fd.placeholder");
    }
}
