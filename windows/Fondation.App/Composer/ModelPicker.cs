using Fondation.App.ChatViews;
using Fondation.App.Controls;
using Fondation.App.Settings;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using uniffi.fondation_client_core;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.Composer;

/// <summary>The model, its account and its effort in the foot of the composer; it opens one of the two pickers (ModelPickerButton).</summary>
public sealed partial class ModelChip : UserControl
{
    private readonly AppServices services;
    private readonly ComposerViewModel composer;
    private readonly SoftButton button;
    private Flyout? open;
    private IPickerPanel? panel;

    public ModelChip(AppServices services, ComposerViewModel composer)
    {
        (this.services, this.composer) = (services, composer);
        IsTabStop = false;
        VerticalAlignment = VerticalAlignment.Center;
        button = new SoftButton { MinHeight = 28, CornerRadius = new CornerRadius(14), Padding = new Thickness(7, 0, 8, 0) }.Colors(null, "Fg06").Does(Toggle).Id("fd.composer.model");
        Content = button;
        void Pref(string key) { if (key is ModelChoice.LabelKey or ModelChoice.EffortKey or SettingsNavViewModel.ModeKey) DispatcherQueue.TryEnqueue(Draw); }
        List<IDisposable> commands = [];
        this.While(() =>
        {
            composer.Models.Changed += Draw;
            services.Prefs.Changed += Pref;
            var c = services.Commands;
            bool Mine(Action run) { if (ActualWidth == 0 || !IsLoaded) return false; run(); return true; }
            commands.Add(c.Handle("modelPicker.toggle", () => Mine(Toggle)));
            commands.Add(c.Handle("composer.effort", () => Mine(Toggle)));
            commands.Add(c.Flag("modelPickerOpen", () => panel is not null));
            commands.Add(c.HandleAll("modelPicker.jump.", n => panel is { } p && int.TryParse(n, out var number) && p.Jump(number)));
            commands.Add(c.Handle("modelPicker.nextProvider", () => panel?.Step(1) == true));
            commands.Add(c.Handle("modelPicker.previousProvider", () => panel?.Step(-1) == true));
            Draw();
        }, () =>
        {
            composer.Models.Changed -= Draw;
            services.Prefs.Changed -= Pref;
            foreach (var c in commands) c.Dispose();
            commands.Clear();
        });
        Draw();
    }

    private void Draw()
    {
        var models = composer.Models;
        var advanced = composer.Advanced;
        var label = advanced ? services.Prefs.Text(ModelChoice.LabelKey) : "compact";
        var m = models.Current;
        var level = Rust.EffortLevels().IndexOf(models.Effort);
        var bars = services.Prefs.Text(ModelChoice.EffortKey) == "bars";
        var row = Kit.Row(6);
        if (m is not null)
        {
            var logo = new ProviderMark(composer.Providers, m.instanceId.Length > 0 ? m.instanceId : "claude-default", 16, 9);
            row.Children.Add(label == "icon" ? new Grid
            {
                Children =
                {
                    logo, new Microsoft.UI.Xaml.Shapes.Ellipse
                    {
                        Width = 7, Height = 7, Fill = Ink.Focus, Opacity = new[] { 0.3, 0.5, 0.7, 0.85, 1 }[Math.Clamp(level, 0, 4)], Stroke = Tokens.Brush("Popover"), StrokeThickness = 1,
                        HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, -3, -4, 0),
                    },
                },
            } : logo);
        }
        if (label != "icon") row.Children.Add(Kit.Text(models.Several.Count > 1 ? models.SeveralLabel : m?.shortLabel ?? Texts.Model_Choose, 13.5, "Fg", FontWeights.Medium).With(t => t.MaxWidth = 220));
        if (label == "full" && models.Several.Count < 2 && m is not null)
        {
            row.Children.Add(bars ? new EffortBars(level + 1) : Kit.Text(Rust.EffortTitle(models.Effort), 12, "FgMuted").With(t => t.Opacity = 0.85));
            if (models.Fast && m.supportsFast) row.Children.Add(Kit.Icon(AppIcon.Command, 11));
        }
        row.Children.Add(Kit.Icon(AppIcon.Expand, 8.5).With(i => i.Opacity = 0.6));
        button.Content = row;
        button.Tip(services.Keys.WithHint(models.Description, "modelPicker.toggle")).Named(models.Description);
        panel?.Draw();
    }

    private void Toggle()
    {
        if (open is not null) { open.Hide(); return; }
        _ = composer.Models.RefreshAsync();
        var flyout = open = new Flyout { Placement = FlyoutPlacementMode.TopEdgeAlignedRight, FlyoutPresenterStyle = Popups.Bare() };
        void Close() => flyout.Hide();
        panel = composer.Models.Minimal ? new MinimalPicker(services, composer, Close) : new FullPicker(services, composer, Close);
        flyout.Content = (UIElement)panel;
        flyout.Closed += (_, _) => { open = null; panel = null; };
        flyout.ShowAt(button);
    }
}

internal interface IPickerPanel
{
    void Draw();

    /// <summary>Picks the Nth line; false: there is none.</summary>
    bool Jump(int number);

    /// <summary>The next or the previous account of the rail; false: this picker has none.</summary>
    bool Step(int by);
}

/// <summary>Three columns: accounts, models, reasoning; the speed and the permissions at the foot (ModelMenuPanel).</summary>
internal sealed partial class FullPicker : UserControl, IPickerPanel
{
    private readonly AppServices services;
    private readonly ComposerViewModel composer;
    private readonly ModelChoice models;
    private readonly Action close;
    private readonly StackPanel accounts = new() { Spacing = 4 }, rows = new() { Spacing = 2, Padding = new Thickness(12, 12, 12, 8) }, reasoning = new();
    private readonly ContentPresenter foot = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Center };
    private readonly TextBox search;
    private readonly RailItem star;
    private string? account;
    private bool favorites, more, agents;
    private List<string> order = [];

    public FullPicker(AppServices services, ComposerViewModel composer, Action close)
    {
        (this.services, this.composer, this.close, models) = (services, composer, close, composer.Models);
        IsTabStop = false;
        account = models.Current?.group;
        this.Named(Texts.Model_Picker, "fd.model.picker");
        search = PaletteLikeField(Texts.Model_Search, 14);
        var line = new Border { Height = 1, Background = Tokens.Brush("Fg06") };
        search.GotFocus += (_, _) => line.Background = Ink.Focus;
        search.LostFocus += (_, _) => line.Background = Tokens.Brush("Fg06");
        search.TextChanged += (_, _) => Draw();
        star = new RailItem(Texts.Model_Favorites, Kit.Icon(AppIcon.Star, 17).With(i => i.IconVariant = FluentIcons.Common.IconVariant.Filled), () => { favorites = true; more = false; Draw(); });
        void Settings() { close(); services.OpenSettings("providers"); }
        var rail = Kit.Stack(4, ("Auto", star), ("Auto", new Border { Height = 1, Width = 24, Background = Tokens.Brush("Fg06"), Margin = new Thickness(0, 2, 0, 2) }),
            ("*", new ScrollViewer { Content = accounts, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden }),
            ("Auto", new RailItem(Texts.Model_AddProvider, Kit.Icon(AppIcon.Add), Settings)), ("Auto", new RailItem(Texts.Model_ProviderSettings, Kit.Icon(AppIcon.Settings), Settings))).With(g => { g.Width = 44; g.Padding = new Thickness(0, 6, 0, 6); });
        var middle = Kit.Stack(0, ("Auto", Kit.Column(5, Kit.Line(4, ("Auto", Kit.Icon(AppIcon.Search).With(i => i.Opacity = 0.55)), ("*", search)), line).Pad(12, 9, 12, 0)),
            ("*", new ScrollViewer { Content = rows, HorizontalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden }));
        middle.Width = 315;
        reasoning.Width = 192;
        Border Edge(UIElement child) => new() { BorderBrush = Tokens.Brush("Fg06"), BorderThickness = new Thickness(1, 0, 0, 0), Child = child };
        Content = Kit.Stack(0, ("346", Kit.Line(0, ("Auto", rail), ("Auto", Edge(middle)), ("Auto", Edge(new ScrollViewer { Content = reasoning, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden })))),
            ("45", new Border { BorderBrush = Tokens.Brush("Fg06"), BorderThickness = new Thickness(0, 1, 0, 0), Padding = new Thickness(12, 0, 12, 0), Background = Tokens.Brush("Fg04"), Child = foot }));
        Loaded += (_, _) => search.Focus(FocusState.Programmatic);
        Draw();
    }

    internal static TextBox PaletteLikeField(string placeholder, double size)
    {
        var box = Shell.PaletteFrame.Field(placeholder, placeholder, "fd.model.search");
        box.Height = box.MinHeight = 26;
        box.Padding = new Thickness(0, 3, 0, 0);
        box.FontSize = size;
        return box;
    }

    private string? Group => favorites ? null : account ?? models.Models.FirstOrDefault()?.group;

    private List<string> Groups() => [.. models.Models.Select(m => m.group).Distinct(), .. Rust.PickerSetupGroups(composer.Providers.List).Where(g => models.Models.All(m => m.group != g))];

    public void Draw()
    {
        var groups = Groups();
        star.Selected = favorites;
        ((RoleIcon)star.Face).Foreground = favorites ? Ink.Gold : Tokens.Brush("FgMuted");
        accounts.Children.Clear();
        var setup = Rust.PickerSetupGroups(composer.Providers.List);
        foreach (var g in groups)
        {
            var of = composer.Providers.List.Find(p => Rust.PickerGroupName(p) == g);
            var ready = !setup.Contains(g);
            accounts.Children.Add(new RailItem(g, new ProviderMark(composer.Providers, of?.instanceId ?? "claude-default", 20, 12, g).With(m => m.Opacity = ready ? 1 : 0.45), () => { favorites = false; account = g; more = false; Draw(); })
            {
                Selected = !favorites && g == Group,
            }.With(r => { if (!ready) r.Named(Texts.Model_NotReady.Fill(("name", g))); }));
        }
        DrawModels(setup);
        DrawReasoning();
        DrawFoot();
    }

    private static TextBlock Muted(string words, double size = 14) => Kit.Text(words, size, "FgMuted", wrap: true);

    private void DrawModels(List<string> setup)
    {
        rows.Children.Clear();
        order = [];
        var query = search.Text;
        if (query.Trim().Length == 0 && Group is { } g && setup.Contains(g))
        {
            var p = composer.Providers.List.Find(x => Rust.PickerGroupName(x) == g);
            var signIn = p?.authRequired == "credentials";
            rows.Children.Add(Kit.Column(8, signIn ? Kit.Text(Texts.Model_Unauthenticated.Fill(("name", g)), 13, "Fg", FontWeights.Medium) : null, Muted(signIn ? Texts.Model_SignIn : Texts.Model_NotSetUp.Fill(("name", g)), 13),
                new SoftButton { MinHeight = 28, CornerRadius = new CornerRadius(6), Padding = new Thickness(10, 0, 10, 0), HorizontalAlignment = HorizontalAlignment.Left, Content = Kit.Text(Texts.Model_SetUp.Fill(("name", g)), 13, "Fg", FontWeights.Medium) }
                    .Colors("Fg08", "Fg06").Does(() => { close(); services.OpenSettings("providers"); }).Tip(Texts.Model_SetUpTip).Named(Texts.Model_SetUp.Fill(("name", g)))).Pad(8, 8, 8, 8));
            return;
        }
        var limited = services.Facts.Thread(services.Shell.ThreadId) is { limitResetAtMs: > 0 and var reset } t && Group is { } name && composer.Providers.Of(t.providerInstanceId) is { } own && Rust.PickerGroupName(own) == name
            ? Rust.LimitedAccountTitle(name, Chats.WallClock.Time(services.Prefs, Chats.WallClock.Local((long)reset))) : null;
        var list = Rust.PickerList(models.Models, Group, query, [.. models.Favorites], [.. models.Recents], more, limited);
        if (list.sections.Count == 0)
        {
            rows.Children.Add(Muted(favorites && query.Trim().Length == 0 ? Texts.Model_NoFavorites : !composer.Providers.Loaded && query.Length > 0 ? Texts.Model_Searching : Texts.Model_NoneFound)
                .With(x => { x.HorizontalAlignment = HorizontalAlignment.Center; x.MinHeight = 64; }).Pad(0, 20, 0, 0));
            return;
        }
        foreach (var s in list.sections)
        {
            if (s.title.Length > 0) rows.Children.Add(new Border { Height = 24, Padding = new Thickness(8, 4, 8, 0), Child = Kit.Text(s.title, 12, "FgMuted", FontWeights.Medium) }.Heading(3));
            foreach (var key in s.keys)
            {
                if (models.Model(key) is not { } m) continue;
                order.Add(key);
                rows.Children.Add(Row(m, order.Count, list.showsUpstream));
            }
        }
        if (list.more > 0) rows.Children.Add(SoftButton.OfRow(Kit.Text(more ? Texts.Error_ShowLess : Texts.Error_ShowMore, 14, "FgMuted").Pad(8, 0, 0, 0), () => { more = !more; Draw(); }, 28, 4).Named(more ? Texts.Error_ShowLess : Texts.Error_ShowMore, "fd.model.more"));
    }

    private Grid Row(PickerModel m, int number, bool upstream)
    {
        var chosen = models.Several.Count > 1 ? models.Several.Contains(m.key) : models.Current?.key == m.key;
        var liked = models.Favorites.Contains(m.key);
        var line = Kit.Line(8, ("Auto", new ProviderMark(composer.Providers, m.instanceId.Length > 0 ? m.instanceId : "claude-default", 16, 9)), ("Auto", Kit.Text(m.label, 14, "Fg").With(t => t.MaxWidth = 150)),
            ("*", upstream && m.upstream is { } u ? Kit.Text(u, 12, "FgMuted") : new Border()), ("Auto", m.isNew ? New() : null), ("Auto", chosen ? Kit.Icon(AppIcon.Check, 14, "Fg") : null), ("Auto", number <= 9 ? Key(number) : null));
        line.Padding = new Thickness(8, 0, 30, 0);
        var row = SoftButton.OfRow(line, () =>
        {
            if (RowSurface.Down(VirtualKey.Shift) && models.CanChooseSeveral) { models.ToggleSeveral(m.key); return; }
            models.Pick(m.key);
            close();
        }, 32, 4).Colors(chosen ? "Fg08" : null, "Fg06").Tip(m.modelId == m.label ? "" : m.modelId).Named(m.label, "fd.model." + m.key).State(chosen ? "selected" : "");
        var label = liked ? Texts.Model_Unstar : Texts.Model_Star;
        var mark = SoftButton.OfIcon(AppIcon.Star, label, () => models.ToggleFavorite(m.key), 24, 13).Pad(0, 0, 4, 0);
        mark.HorizontalAlignment = HorizontalAlignment.Right;
        if (liked) { ((RoleIcon)mark.Content).IconVariant = FluentIcons.Common.IconVariant.Filled; ((RoleIcon)mark.Content).Foreground = Ink.Gold; }
        mark.Opacity = liked ? 1 : 0;
        var grid = new Grid { Background = Tokens.Clear, Children = { row, mark } };
        void Reveal(bool on) => mark.Opacity = liked || on ? 1 : 0;
        grid.PointerEntered += (_, _) => Reveal(true);
        grid.PointerExited += (_, _) => Reveal(false);
        grid.GotFocus += (_, _) => Reveal(true);
        grid.LostFocus += (_, _) => Reveal(false);
        return grid;
    }

    private static Border New() => new Border { CornerRadius = new CornerRadius(3), Background = Tokens.Fixed(0x346BF1, 0.14), Padding = new Thickness(4, 1, 4, 1), VerticalAlignment = VerticalAlignment.Center, Child = Kit.Text(Texts.Model_NewBadge, 9, "Fg", FontWeights.Bold).With(t => { t.Foreground = Ink.Focus; t.CharacterSpacing = 40; }) }.Tip(Texts.Model_New).Named(Texts.Model_New);

    private static Border Key(int number) => new Border { CornerRadius = new CornerRadius(4), Background = Tokens.Brush("Fg06"), Padding = new Thickness(4, 1, 4, 1), VerticalAlignment = VerticalAlignment.Center, Child = Kit.Text(Texts.Model_Key.Fill(("number", number)), 11, "FgMuted") }.Named(Texts.Model_KeyLabel.Fill(("number", number)));

    private void DrawReasoning()
    {
        reasoning.Children.Clear();
        if (models.Current is not { } m) return;
        reasoning.Children.Add(new Border { Height = 33, Padding = new Thickness(12, 0, 12, 0), BorderBrush = Tokens.Brush("Fg06"), BorderThickness = new Thickness(0, 0, 0, 1), Child = Kit.Line(6, ("*", Kit.Text(Texts.Model_Reasoning, 14, "FgMuted")), ("Auto", Kit.Text(m.shortLabel, 12, "FgMuted").With(t => t.MaxWidth = 96))) });
        var levels = Kit.Column(0).Pad(6, 6, 6, 6);
        foreach (var e in m.efforts)
        {
            var on = models.Effort == e;
            levels.Children.Add(Choice(Rust.EffortTitle(e), on, () => models.SetEffort(e), "fd.model.effort." + e));
        }
        reasoning.Children.Add(levels);
        if (!m.supportsThinking && m.agents.Count == 0) return;
        reasoning.Children.Add(Kit.Rule("Fg06"));
        var options = Kit.Column(0).Pad(6, 6, 6, 6);
        if (m.supportsThinking)
        {
            options.Children.Add(Kit.Line(6, ("*", Kit.Text(Texts.Model_Thinking, 14, "Fg")), ("Auto", new SmallSwitch(models.Thinking, models.SetThinking, Texts.Model_Thinking).Id("fd.model.thinking"))).With(g => { g.MinHeight = 34; g.Padding = new Thickness(8, 0, 8, 0); }));
        }
        if (m.agents.Count > 0)
        {
            var now = Capital(models.Agent);
            options.Children.Add(SoftButton.OfRow(Kit.Line(6, ("*", Kit.Text(Texts.Model_Agent, 14, "Fg")), ("Auto", Kit.Text(now, 12, "FgMuted")), ("Auto", Kit.Icon(agents ? AppIcon.Collapse : AppIcon.Expand, 9))).With(g => g.Padding = new Thickness(8, 0, 8, 0)),
                () => { agents = !agents; Draw(); }, 34, 4).Named(Texts.Model_AgentLabel.Fill(("agent", now)), "fd.model.agent"));
            if (agents) foreach (var a in m.agents) options.Children.Add(Choice(Capital(a), a == models.Agent, () => { agents = false; models.SetAgent(a); }, "fd.model.agent." + a));
        }
        reasoning.Children.Add(options);
    }

    internal static string Capital(string word) => word.Length == 0 ? word : char.ToUpperInvariant(word[0]) + word[1..];

    private static SoftButton Choice(string title, bool on, Action choose, string id) =>
        SoftButton.OfRow(Kit.Line(6, ("*", Kit.Text(title, 14, "Fg")), ("Auto", on ? Kit.Icon(AppIcon.Check, 13, "Fg") : null)).With(g => g.Padding = new Thickness(8, 0, 8, 0)), choose, 32, 4).Named(title, id).State(on ? "selected" : "");

    private void DrawFoot()
    {
        var m = models.Current;
        var speed = m?.supportsFast != true ? null : new Segmented([("standard", Texts.Model_Standard), ("fast", Texts.Model_Fast)], models.Fast ? "fast" : "standard", v => models.SetFast(v == "fast"), Texts.Model_FastMode).Id("fd.model.speed");
        var ultra = new SoftButton { MinHeight = 24, CornerRadius = new CornerRadius(6), Padding = new Thickness(8, 0, 8, 0), Content = Kit.Row(4, Kit.Icon(AppIcon.Sparkle, 12, models.Ultracode ? "Fg" : "FgMuted"), Kit.Text(Texts.Model_Ultracode, 12, models.Ultracode ? "Fg" : "FgMuted")) }
            .Colors(models.Ultracode ? "Fg08" : null, "Fg06").Does(() => models.SetUltracode(!models.Ultracode)).Named(Texts.Model_Ultracode, "fd.model.ultracode").State(models.Ultracode ? "selected" : "");
        var mode = Rust.PermissionMode(composer.Mode);
        var permission = new SoftButton { MinHeight = 28, CornerRadius = new CornerRadius(6), Padding = new Thickness(8, 0, 8, 0), Content = Kit.Row(6, Kit.Icon(PermissionsPanel.IconOf(mode.mode), 14), Kit.Text(mode.title, 12, "FgMuted"), Kit.Icon(AppIcon.Collapse, 10)) }.Named(Texts.Permissions_Label.Fill(("title", mode.title)), "fd.model.permission");
        permission.Click += (_, _) =>
        {
            var flyout = new Flyout { Placement = FlyoutPlacementMode.TopEdgeAlignedRight, FlyoutPresenterStyle = Popups.Bare() };
            flyout.Content = new PermissionsPanel(composer, () => { flyout.Hide(); Draw(); });
            flyout.ShowAt(permission);
        };
        foot.Content = Kit.Line(8, ("*", Kit.Row(8, speed, ultra)), ("Auto", permission));
    }

    public bool Jump(int number)
    {
        if (number < 1 || number > Math.Min(9, order.Count)) return false;
        models.Pick(order[number - 1]);
        close();
        return true;
    }

    public bool Step(int by)
    {
        List<string?> all = [null, .. Groups()];
        var at = Math.Max(0, all.IndexOf(Group));
        var next = all[(at + by + all.Count) % all.Count];
        (favorites, more) = (next is null, false);
        if (next is not null) account = next;
        Draw();
        return true;
    }
}

/// <summary>A square of the rail, with a blue line at its end while it is the one shown (RailItemButton).</summary>
internal sealed partial class RailItem : UserControl
{
    private readonly SoftButton button;
    private readonly Border bar = new() { Width = 2.5, Height = 18, CornerRadius = new CornerRadius(1.5, 0, 0, 1.5), Background = Ink.Focus, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center };

    public RailItem(string label, FrameworkElement face, Action choose)
    {
        IsTabStop = false;
        Face = face;
        button = new SoftButton { Width = 32, Height = 32, CornerRadius = new CornerRadius(8), Content = face, HorizontalAlignment = HorizontalAlignment.Center }.Colors(null, "Fg04").Does(choose).Tip(label).Named(label);
        Content = new Grid { Width = 44, Height = 36, Children = { button, bar } };
        Selected = false;
    }

    public FrameworkElement Face { get; }

    public bool Selected
    {
        set
        {
            bar.Shown(value);
            button.Colors(value ? "Fg08" : null, "Fg04");
            AutomationProperties.SetItemStatus(button, value ? "selected" : "");
        }
    }
}

/// <summary>One narrow column: the favorites and the last models, all of them behind "More models" (ModelMenuMinimalPanel).</summary>
internal sealed partial class MinimalPicker : UserControl, IPickerPanel
{
    private readonly ComposerViewModel composer;
    private readonly ModelChoice models;
    private readonly Action close;
    private readonly TextBox search;
    private readonly StackPanel rows = new() { Spacing = 1, Padding = new Thickness(5, 4, 5, 4) }, options = new();
    private readonly ScrollViewer scroller;
    private readonly Dictionary<string, SoftButton> buttons = [];
    private List<string> order = [];
    private string? highlighted;
    private bool expanded;

    public MinimalPicker(AppServices services, ComposerViewModel composer, Action close)
    {
        _ = services;
        (this.composer, this.close, models) = (composer, close, composer.Models);
        IsTabStop = false;
        Width = 264;
        this.Named(Texts.Model_Picker, "fd.model.picker");
        search = FullPicker.PaletteLikeField(Texts.Model_SearchShort, 13);
        search.TextChanged += (_, _) => { highlighted = null; Draw(); if (search.Text.Trim().Length > 0) { highlighted = order.FirstOrDefault(); Draw(); } };
        search.PreviewKeyDown += (_, e) =>
        {
            var by = e.Key switch { VirtualKey.Down => 1, VirtualKey.Up => -1, _ => 0 };
            if (by != 0 && order.Count > 0)
            {
                var at = order.IndexOf(highlighted ?? models.Current?.key ?? "");
                highlighted = order[Math.Clamp((at < 0 ? by > 0 ? -1 : order.Count : at) + by, 0, order.Count - 1)];
                Draw();
                buttons.GetValueOrDefault(highlighted)?.StartBringIntoView();
                e.Handled = true;
            }
            else if (e.Key == VirtualKey.Enter && (highlighted ?? (search.Text.Trim().Length > 0 ? order.FirstOrDefault() : null)) is { } key)
            {
                Pick(key);
                e.Handled = true;
            }
        };
        scroller = new ScrollViewer { Content = rows, HorizontalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden, MaxHeight = 300 };
        Content = Kit.Column(0, new Border { MinHeight = 34, Padding = new Thickness(12, 4, 12, 0), BorderBrush = Tokens.Brush("Fg06"), BorderThickness = new Thickness(0, 0, 0, 1), Child = Kit.Line(6, ("Auto", Kit.Icon(AppIcon.Search, 13).With(i => i.Opacity = 0.6)), ("*", search)) }, scroller, options);
        Loaded += (_, _) => search.Focus(FocusState.Programmatic);
        Draw();
    }

    private void Pick(string key)
    {
        models.Pick(key);
        close();
    }

    public void Draw()
    {
        rows.Children.Clear();
        buttons.Clear();
        order = [];
        var searching = search.Text.Trim().Length > 0;
        var list = Rust.MinimalPickerList(models.Models, models.Current?.key, search.Text, [.. models.Favorites], [.. models.Recents], expanded);
        for (var i = 0; i < list.sections.Count; i++)
        {
            var s = list.sections[i];
            if (s.title.Length > 0) rows.Children.Add(new Border { Height = 22, Padding = new Thickness(8, 5, 8, 0), Child = Kit.Text(s.title, 11, "FgMuted", FontWeights.Medium) }.Heading(3));
            foreach (var key in s.keys)
            {
                if (models.Model(key) is not { } m) continue;
                order.Add(key);
                rows.Children.Add(buttons[key] = Row(m, order.Count, i == 0 && list.namesAccounts));
            }
            if (i == 0 && list.more > 0) rows.Children.Add(More(list.more));
        }
        if (searching && order.Count == 0) rows.Children.Add(Kit.Text(Texts.Model_NoneFound, 13, "FgMuted").With(t => { t.HorizontalAlignment = HorizontalAlignment.Center; t.MinHeight = 44; }).Pad(0, 12, 0, 0));
        options.Children.Clear();
        if (composer.Advanced && models.Current is { } now) Options(now);
    }

    private SoftButton More(uint count)
    {
        var words = expanded ? Texts.Model_Fewer : Texts.Model_More;
        return SoftButton.OfRow(Kit.Line(6, ("Auto", Kit.Icon(expanded ? AppIcon.FolderOpen : AppIcon.FolderClosed, 9).With(i => i.Width = 16)), ("*", Kit.Text(words, 13, "FgMuted")), ("Auto", expanded ? null : Kit.Text(count.ToString(), 11, "FgMuted").With(t => t.Opacity = 0.7))).With(g => g.Padding = new Thickness(8, 0, 8, 0)),
            () => { expanded = !expanded; Draw(); }, 26, 5).Named(expanded ? words : Texts.Model_MoreLabel.Fill(("count", count)), "fd.model.more");
    }

    private SoftButton Row(PickerModel m, int number, bool account)
    {
        var chosen = models.Several.Count > 1 ? models.Several.Contains(m.key) : models.Current?.key == m.key;
        var liked = models.Favorites.Contains(m.key);
        var other = m.group != m.provider;
        var line = Kit.Line(6, ("Auto", new ProviderMark(composer.Providers, m.instanceId.Length > 0 ? m.instanceId : "claude-default", 14, 8).With(p => p.Margin = new Thickness(1, 0, 1, 0))), ("Auto", Kit.Text(m.shortLabel, 13, "Fg").With(t => t.MaxWidth = 120)),
            ("*", account && other ? Kit.Text(m.group, 11, "FgMuted") : new Border()), ("Auto", liked ? Kit.Icon(AppIcon.Star, 9).With(i => { i.Foreground = Ink.Gold; i.IconVariant = FluentIcons.Common.IconVariant.Filled; }).Named(Texts.Model_Favorite) : null),
            ("Auto", number <= 9 ? Kit.Text(Texts.Model_Key.Fill(("number", number)), 11, "FgMuted").With(t => t.Opacity = 0.7).Named(Texts.Model_KeyLabel.Fill(("number", number))) : null), ("Auto", Kit.Icon(AppIcon.Check, 12, "Fg").With(i => i.Opacity = chosen ? 1 : 0)));
        line.Padding = new Thickness(8, 0, 6, 0);
        var row = SoftButton.OfRow(line, () =>
        {
            if (RowSurface.Down(VirtualKey.Shift) && models.CanChooseSeveral) models.ToggleSeveral(m.key); else Pick(m.key);
        }, 26, 5).Colors(highlighted == m.key ? "Fg08" : null, "Fg08").Named(other ? $"{m.label}, {m.group}" : m.label, "fd.model." + m.key).State(chosen ? "selected" : "");
        row.ContextRequested += (_, e) =>
        {
            ChatMenuFlyout.Show(row, [new Chats.ChatMenuItem(liked ? Texts.Model_UnstarMenu : Texts.Model_StarMenu, "Star", () => models.ToggleFavorite(m.key))], e.TryGetPosition(row, out var p) ? p : null);
            e.Handled = true;
        };
        return row;
    }

    private void Options(PickerModel m)
    {
        options.Children.Add(Kit.Rule("Fg06"));
        var levels = Kit.Row(1);
        foreach (var e in m.efforts)
        {
            var on = models.Effort == e;
            levels.Children.Add(new SoftButton { MinHeight = 22, Width = e == "max" ? 34 : 26, CornerRadius = new CornerRadius(5), Content = Kit.Text(Rust.EffortShortTitle(e), 11.5, on ? "Fg" : "FgMuted", FontWeights.Medium) }
                .Colors(on ? "Fg08" : null, "Fg06").Does(() => models.SetEffort(e)).Tip(Rust.EffortTitle(e)).Named(Rust.EffortTitle(e), "fd.model.effort." + e).State(on ? "selected" : ""));
        }
        options.Children.Add(Kit.Line(6, ("*", Kit.Text(Texts.Model_Reasoning, 12, "FgMuted")), ("Auto", levels)).With(g => { g.MinHeight = 38; g.Padding = new Thickness(10, 0, 10, 0); }));
        CheckBox Box(string title, bool on, Action<bool> set, string id)
        {
            var box = new CheckBox { Content = Kit.Text(title, 12, "Fg").With(t => t.Opacity = 0.85), IsChecked = on, MinWidth = 0, MinHeight = 24, Padding = new Thickness(5, 0, 0, 0), VerticalContentAlignment = VerticalAlignment.Center }.Named(title, id);
            box.Click += (_, _) => set(box.IsChecked == true);
            return box;
        }
        SoftButton? agent = null;
        if (m.agents.Count > 0)
        {
            var name = FullPicker.Capital(models.Agent);
            agent = SoftButton.Ghost(Texts.Model_AgentValue.Fill(("agent", name)), text: "Fg").Named(Texts.Model_AgentLabel.Fill(("agent", name)), "fd.model.agent");
            agent.Click += (_, _) => ChatMenuFlyout.Show(agent, [.. m.agents.Select(a => new Chats.ChatMenuItem(FullPicker.Capital(a), Run: () => models.SetAgent(a)) { Checked = a == models.Agent })]);
        }
        options.Children.Add(new Border
        {
            MinHeight = 32, BorderBrush = Tokens.Brush("Fg06"), BorderThickness = new Thickness(0, 1, 0, 0), Padding = new Thickness(10, 2, 10, 2),
            Child = new WrapRow(10).Fill([m.supportsFast ? Box(Texts.Model_Fast, models.Fast, models.SetFast, "fd.model.fast") : null, m.supportsThinking ? Box(Texts.Model_Thinking, models.Thinking, models.SetThinking, "fd.model.thinking") : null,
                Box(Texts.Model_Ultracode, models.Ultracode, models.SetUltracode, "fd.model.ultracode"), agent]),
        });
    }

    public bool Jump(int number)
    {
        if (number < 1 || number > Math.Min(9, order.Count)) return false;
        Pick(order[number - 1]);
        return true;
    }

    public bool Step(int by) => false;
}
