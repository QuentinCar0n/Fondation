using Fondation.App.Chats;
using Fondation.App.ChatViews;
using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using uniffi.fondation_client_core;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.Composer;

/// <summary>Colors that only the composer has: one brush each, that follows the mode and the contrast themes.</summary>
internal static class Ink
{
    private static readonly List<(SolidColorBrush Brush, uint Dark, uint Light, string Contrast)> All = [];

    static Ink() => Tokens.Changed += Paint;

    public static readonly SolidColorBrush Surface = Of(0xFF101010, 0xEBFFFFFF, "Popover"), Outline = Of(0x0DFFFFFF, 0x14000000, "Border"), Line = Of(0x0AFFFFFF, 0x0A000000, "RowHighlight"),
        Text = Of(0xFFF5F5F5, 0xFF0A0A0A, "Fg"), Secondary = Of(0xFFA1A1A1, 0xFF636363, "FgMuted"), Focus = Of(0xFF346BF1, 0xFF346BF1, "FocusRing"), Gold = Of(0xFFE5A50A, 0xFFE5A50A, "Amber"),
        Open = Of(0xFF6EE7B7, 0xFF059669, "Fg"), Draft = Of(0xE6A1A1AA, 0xFF71717A, "FgMuted"), Closed = Of(0xFFFCA5A5, 0xFFDC2626, "Fg"), Merged = Of(0xFFC4B5FD, 0xFF7C3AED, "Fg");

    private static SolidColorBrush Of(uint dark, uint light, string contrast)
    {
        var brush = new SolidColorBrush();
        All.Add((brush, dark, light, contrast));
        Set(All[^1]);
        return brush;
    }

    private static void Paint() => All.ForEach(Set);

    private static void Set((SolidColorBrush Brush, uint Dark, uint Light, string Contrast) i) =>
        i.Brush.Color = new Windows.UI.ViewManagement.AccessibilitySettings().HighContrast ? Tokens.Color(i.Contrast) : Tokens.Rgb(Tokens.Dark ? i.Dark : i.Light);
}

/// <summary>
/// What is attached above the composer and slides 17 pixels under it (ComposerAttachedDrawer): the queued messages,
/// then the menu of the field, the open stash, or its tab. The queue and the tab take room; the menu and the open
/// stash cover the conversation.
/// </summary>
public sealed partial class ComposerDrawer : UserControl
{
    public const double Overlap = 17, Inset = 21;
    private readonly ComposerViewModel composer;
    private readonly AppServices services;
    private readonly StackPanel room = new();
    private readonly Border over = new() { VerticalAlignment = VerticalAlignment.Top, Visibility = Visibility.Collapsed };
    private readonly TranslateTransform lift = new();
    private readonly TriggerList menu;
    private readonly Border menuSheet;
    private readonly StashTab tab;

    internal ComposerDrawer(AppServices services, ComposerViewModel composer, Action<ComposerTriggerItem> accept)
    {
        (this.services, this.composer) = (services, composer);
        IsTabStop = false;
        menu = new TriggerList(composer.Menu, accept, path => services.OpenFile(path));
        menuSheet = Sheet(menu, new Thickness(0, 0, 0, Overlap));
        tab = new StashTab(composer, false);
        over.RenderTransform = lift;
        over.SizeChanged += (_, _) => Place();
        SizeChanged += (_, _) => { over.Width = ActualWidth; Place(); };
        // What covers the conversation takes no room: a canvas has no size of its own.
        Content = new Grid { Children = { room, new Canvas { VerticalAlignment = VerticalAlignment.Top, Children = { over } } } };
        room.Children.Add(new QueueView(services, composer));
        room.Children.Add(tab);
        foreach (var view in services.Registry.Make(Slot.ComposerDrawer)) room.Children.Add(view);
        this.While(() => { composer.Menu.Changed += Draw; composer.StateChanged += Draw; composer.PropertyChanged += Property; Draw(); },
            () => { composer.Menu.Changed -= Draw; composer.StateChanged -= Draw; composer.PropertyChanged -= Property; });
    }

    private void Property(object? _, System.ComponentModel.PropertyChangedEventArgs e) { if (e.PropertyName == nameof(ComposerViewModel.StashOpen)) Draw(); }

    /// <summary>Its bottom edge is 17 under the top of the composer, whatever its height.</summary>
    private void Place() => lift.Y = ActualHeight + Overlap - over.ActualHeight;

    private void Draw()
    {
        var count = composer.Stashed.Count;
        tab.Shown(count > 0 && !composer.StashOpen && !composer.Menu.IsOpen);
        if (composer.Menu.IsOpen)
        {
            if (over.Child != menuSheet) over.Child = menuSheet;
        }
        else if (composer.StashOpen) over.Child = Sheet(new StashList(composer), new Thickness(4, 4, 4, Overlap + 4));
        else over.Child = null;
        over.Shown(over.Child is not null);
    }

    internal static Border Sheet(UIElement child, Thickness padding)
    {
        return new Border
        {
            CornerRadius = new CornerRadius(16, 16, 0, 0), Background = Ink.Surface, BorderBrush = Ink.Outline, BorderThickness = new Thickness(1, 1, 1, 0), Padding = padding,
            Margin = new Thickness(Inset, 0, Inset, 0), Child = child,
        }.With(b => Motion.Shadow(b, 24));
    }
}

/// <summary>The lines of the menu that a character opened (ComposerTriggerMenu). The keys come from the field.</summary>
public sealed partial class TriggerList : UserControl
{
    private readonly TriggerMenu model;
    private readonly Action<ComposerTriggerItem> accept;
    private readonly Action<string> instructions;
    private readonly StackPanel rows = new() { Padding = new Thickness(8) };
    private readonly ScrollViewer scroller;
    private readonly List<Border> lines = [];
    private List<ComposerTriggerItem>? drawn;

    internal TriggerList(TriggerMenu model, Action<ComposerTriggerItem> accept, Action<string> instructions)
    {
        (this.model, this.accept, this.instructions) = (model, accept, instructions);
        IsTabStop = false;
        scroller = new ScrollViewer { Content = rows, MaxHeight = 288, HorizontalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden };
        this.Id("fd.composer.menu");
        AutomationProperties.SetLiveSetting(this, AutomationLiveSetting.Polite);
        this.While(() => { model.Changed += Draw; Draw(); }, () => model.Changed -= Draw);
    }

    private void Draw()
    {
        if (!model.IsOpen) return;
        this.Named(model.Title);
        if (model.Items.Count == 0)
        {
            drawn = null;
            Content = new TextBlock { Text = model.Message, FontSize = 12, Foreground = Ink.Secondary, Margin = new Thickness(20, 14, 20, 13), TextWrapping = TextWrapping.Wrap }.Id("fd.composer.menu.empty");
            return;
        }
        if (!ReferenceEquals(drawn, model.Items))
        {
            drawn = model.Items;
            rows.Children.Clear();
            lines.Clear();
            for (var i = 0; i < drawn.Count; i++)
            {
                if (drawn[i].header is { } header) rows.Children.Add(new Border { Height = 24, Padding = new Thickness(8, 6, 8, 0), Child = new TextBlock { Text = header, FontSize = 11, FontWeight = FontWeights.Medium, Foreground = Ink.Secondary } }.Heading(3));
                lines.Add(Line(drawn[i], i));
                rows.Children.Add(lines[i]);
            }
            Content = scroller;
        }
        for (var i = 0; i < lines.Count; i++)
        {
            var on = i == model.Highlighted;
            lines[i].Background = on ? Ink.Line : Tokens.Clear;
            AutomationProperties.SetItemStatus(lines[i], on ? "selected" : "");
            if (on) lines[i].StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false });
        }
        // Said without the focus leaving the field.
        if (model.Current is { } now) AutomationProperties.SetHelpText(this, $"{now.titlePrefix}{now.title}, {now.subtitle}");
    }

    private Border Line(ComposerTriggerItem item, int at)
    {
        var name = new TextBlock { FontSize = 12, FontWeight = FontWeights.Medium, Foreground = Ink.Text, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
        if (item.titlePrefix.Length > 0) name.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run { Text = item.titlePrefix, Foreground = Ink.Secondary });
        name.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run { Text = item.title });
        var about = item.subtitle.Length == 0 ? null : new TextBlock { Text = item.subtitle, FontSize = 12, Foreground = Ink.Secondary, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center }.Tip(item.subtitle);
        var source = item.source is { } s ? Source(s, item.sourceLabel) : null;
        var grid = Kit.Line(8, ("Auto", Glyph(item)), ("Auto", name), ("*", about ?? (UIElement)new Border()), ("Auto", source));
        var line = new Border { MinHeight = item.source is null ? 28 : 30, CornerRadius = new CornerRadius(8), Padding = new Thickness(8, 0, 8, 0), Child = grid }.Named($"{item.titlePrefix}{item.title}, {item.subtitle}", "fd.composer.menu.item");
        // The name takes at most 45 percent of the line.
        line.SizeChanged += (_, e) => name.MaxWidth = Math.Max(60, (e.NewSize.Width - 16) * (about is null ? 0.8 : 0.45));
        line.PointerMoved += (_, _) => model.Highlight(at);
        line.Tapped += (_, e) => { accept(item); e.Handled = true; };
        if (item.instructions.Length > 0)
        {
            line.ContextRequested += (_, e) =>
            {
                ChatMenuFlyout.Show(line, [new ChatMenuItem(Texts.Trigger_Instructions, "File", () => instructions(item.instructions))], e.TryGetPosition(line, out var p) ? p : null);
                e.Handled = true;
            };
        }
        return line;
    }

    private static FrameworkElement? Glyph(ComposerTriggerItem item) => item.icon switch
    {
        ComposerItemIcon.Folder => Kit.Icon(AppIcon.Folder, 16, "FgMuted"),
        ComposerItemIcon.File => VectorIcon.OfFile(item.title),
        ComposerItemIcon.PullRequest p => PullRequest(p.state, item.title),
        _ => null,
    };

    private static RoleIcon PullRequest(string state, string number)
    {
        var (word, icon, ink) = state switch
        {
            "draft" => (Texts.Trigger_Draft, AppIcon.PullRequest, Ink.Draft), "closed" => (Texts.Trigger_Closed, AppIcon.PullRequest, Ink.Closed),
            "merged" => (Texts.Trigger_Merged, AppIcon.Merge, Ink.Merged), _ => (Texts.Trigger_Open, AppIcon.PullRequest, Ink.Open),
        };
        return Kit.Icon(icon).With(i => i.Foreground = ink).Tip(Texts.Trigger_PullRequest.Fill(("number", number.TrimStart('#')), ("state", word))).Named(word);
    }

    private static Border Source(SkillSource source, string label)
    {
        var icon = source switch { SkillSource.App => AppIcon.Extension, SkillSource.Repo or SkillSource.Project => AppIcon.Folder, SkillSource.Personal => AppIcon.Person, SkillSource.System => AppIcon.Settings, _ => AppIcon.Storage };
        return new Border { Height = 18, CornerRadius = new CornerRadius(4), Padding = new Thickness(3, 0, 3, 0), Background = Ink.Line, Child = Kit.Row(3, Kit.Icon(icon, 12).With(i => i.Opacity = 0.8), new TextBlock { Text = label, FontSize = 12, FontWeight = FontWeights.Medium, Foreground = Ink.Secondary }) };
    }
}

/// <summary>"Stash 2" at the right above the composer; open, the head of the list.</summary>
public sealed partial class StashTab : UserControl
{
    private readonly ComposerViewModel composer;
    private readonly TextBlock count;
    private readonly SoftButton button;
    private readonly bool open;

    public StashTab(ComposerViewModel composer, bool open)
    {
        (this.composer, this.open) = (composer, open);
        IsTabStop = false;
        count = new TextBlock { FontSize = 12, FontWeight = FontWeights.Medium, Foreground = Ink.Text, MinWidth = 24, TextAlignment = TextAlignment.Center, VerticalAlignment = VerticalAlignment.Center }.Digits();
        var word = new TextBlock { Text = Texts.Stash_Title, FontSize = 12, FontWeight = FontWeights.Medium, Foreground = Ink.Text, VerticalAlignment = VerticalAlignment.Center };
        var mark = Kit.Icon(AppIcon.StashPrompt, 12).With(i => i.Width = 24);
        button = new SoftButton
        {
            MinHeight = 24, CornerRadius = new CornerRadius(12), HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Content = open ? Kit.Line(0, ("Auto", mark), ("*", word), ("Auto", count), ("Auto", Kit.Icon(AppIcon.Expand, 14).Pad(0, 0, 6, 0))) : Kit.Row(0, mark, word, count),
        }.Colors(null, "Fg06").Does(() => composer.StashOpen = !open).Id("fd.composer.stash");
        Content = open ? button : ComposerDrawer.Sheet(button, new Thickness(4, 5, 4, ComposerDrawer.Overlap + 5)).With(b => { b.HorizontalAlignment = HorizontalAlignment.Right; b.Margin = new Thickness(ComposerDrawer.Inset, 0, ComposerDrawer.Inset, -ComposerDrawer.Overlap); });
        this.While(() => { composer.StateChanged += Draw; composer.JustStashed += Flash; Draw(); }, () => { composer.StateChanged -= Draw; composer.JustStashed -= Flash; });
        Draw();
    }

    private void Draw()
    {
        var n = composer.Stashed.Count;
        count.Text = n.ToString();
        button.Tip(open ? Texts.Stash_Close : Texts.Stash_Count.Fill(("count", n))).Named(open ? Texts.Stash_Close : Texts.Stash_OpenLabel.Fill(("count", n)));
    }

    /// <summary>In the accent color for half a second: a prompt just went there.</summary>
    private void Flash()
    {
        if (!count.IsLoaded) return;
        count.Foreground = Tokens.Brush("AccentText");
        var timer = DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromMilliseconds(700);
        timer.IsRepeating = false;
        timer.Tick += (_, _) => count.Foreground = Ink.Text;
        timer.Start();
    }
}

/// <summary>The prompts put aside, the newest first.</summary>
public sealed partial class StashList : UserControl
{
    public StashList(ComposerViewModel composer)
    {
        IsTabStop = false;
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var rows = new StackPanel();
        foreach (var p in composer.Stashed)
        {
            var words = p.text.Trim().Length > 0 ? p.text.Replace('\r', ' ').Replace('\n', ' ') : (p.attachments.Count == 1 ? Texts.Stash_File : Texts.Stash_Files).Fill(("count", p.attachments.Count));
            var restore = SoftButton.OfRow(Kit.Line(6, ("Auto", Kit.Icon(AppIcon.Text, 12)), ("*", new TextBlock { Text = words, FontSize = 12, Opacity = 0.8, Foreground = Ink.Text, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center }),
                ("Auto", new TextBlock { Text = Rust.StashAge(p.createdAtMs, now), FontSize = 12, Foreground = Ink.Secondary, VerticalAlignment = VerticalAlignment.Center })).With(g => g.Padding = new Thickness(6, 0, 4, 0)),
                () => composer.Restore(p.id), 24, 8).Tip(Texts.Stash_Restore).Named(Texts.Stash_RestoreLabel.Fill(("text", words)), "fd.composer.stash.item");
            rows.Children.Add(Kit.Line(2, ("*", restore), ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Stash_Delete, () => composer.DeleteStashed(p.id), 24, 10))));
        }
        if (rows.Children.Count == 0) rows.Children.Add(new TextBlock { Text = Texts.Stash_Empty, FontSize = 12, Foreground = Ink.Secondary, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(8, 6, 8, 6) });
        Content = Kit.Column(2, new StashTab(composer, true), new ScrollViewer { Content = rows, MaxHeight = 240, HorizontalScrollMode = ScrollMode.Disabled }.Named(Texts.Stash_List));
        KeyDown += (_, e) => { if (e.Key == VirtualKey.Escape) { composer.StashOpen = false; e.Handled = true; } };
    }
}

/// <summary>The messages that wait behind the turn, as dashed bubbles at the right (QueuedMessagesView).</summary>
public sealed partial class QueueView : UserControl
{
    private const int CollapseAbove = 3;
    private readonly AppServices services;
    private readonly ComposerViewModel composer;
    private readonly StackPanel column = new() { Spacing = 12, HorizontalAlignment = HorizontalAlignment.Right };
    private bool expanded;
    private string drawn = "";

    public QueueView(AppServices services, ComposerViewModel composer)
    {
        (this.services, this.composer) = (services, composer);
        IsTabStop = false;
        Content = column;
        this.Id("fd.composer.queue");
        this.While(() => { composer.Queue.Changed += Draw; composer.StateChanged += Draw; Draw(); }, () => { composer.Queue.Changed -= Draw; composer.StateChanged -= Draw; });
    }

    private void Draw()
    {
        var queue = composer.Queue;
        var list = queue.Messages;
        var state = $"{composer.Working}|{queue.Held}|{queue.ResumeError}|{queue.Editing?.runId}|{expanded}|{string.Join('|', list.Select(m => m.runId + m.text + m.attachments.Count))}";
        if (state == drawn) return;
        drawn = state;
        column.Children.Clear();
        this.Shown(list.Count > 0);
        if (list.Count == 0) return;
        Margin = new Thickness(0, 0, 0, 16);
        this.Named((list.Count == 1 ? Texts.Queue_One : Texts.Queue_Several).Fill(("count", list.Count)));
        if (queue.Held)
        {
            column.Children.Add(Kit.Row(8, Kit.Icon(AppIcon.Stop, 12), Muted(queue.ResumeError.Length > 0 ? queue.ResumeError : Texts.Queue_Paused), Ghost(Texts.Queue_Resume, () => _ = queue.ResumeAsync()).Id("fd.composer.queue.resume"))
                .With(r => r.HorizontalAlignment = HorizontalAlignment.Right).Pad(0, 0, 4, 0));
        }
        var shown = list.Count > CollapseAbove && !expanded ? list.Take(2).ToList() : list;
        for (var i = 0; i < shown.Count; i++) column.Children.Add(Bubble(shown[i], i, list.Count));
        if (list.Count <= CollapseAbove) return;
        var chevron = Kit.Icon(AppIcon.Expand, 14);
        if (expanded) Motion.Turn(chevron, 180);
        var words = expanded ? Texts.Queue_Fewer : Texts.Queue_All.Fill(("count", list.Count));
        column.Children.Add(new SoftButton { Padding = new Thickness(4, 2, 4, 2), HorizontalAlignment = HorizontalAlignment.Right, Content = Kit.Row(4, Muted(words), chevron) }.Does(() => { expanded = !expanded; Draw(); }).Named(words, "fd.composer.queue.all"));
    }

    private static TextBlock Muted(string text) => new() { Text = text, FontSize = 12, Foreground = Ink.Secondary, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis };

    private static SoftButton Ghost(string title, Action run) => new SoftButton { MinHeight = 24, CornerRadius = new CornerRadius(8), Padding = new Thickness(6, 0, 6, 0), Content = Muted(title) }.Does(run).Named(title);

    private StackPanel Bubble(QueuedTurn m, int at, int total)
    {
        var queue = composer.Queue;
        var (editing, first, last) = (queue.Editing?.runId == m.runId, at == 0, queue.Messages[^1].runId == m.runId);
        var text = new TextBlock { Text = m.text, FontSize = 14, TextWrapping = TextWrapping.Wrap, MaxLines = 6, TextTrimming = TextTrimming.CharacterEllipsis, Foreground = editing ? Ink.Text : Ink.Secondary };
        var files = m.attachments.Count == 0 ? null : Kit.Row(4, [.. m.attachments.Select(a => new AttachmentPicture(services, composer.Files, a, 32, 6))]);
        var bubble = new Grid
        {
            Children =
            {
                new Microsoft.UI.Xaml.Shapes.Rectangle { RadiusX = 16, RadiusY = 16, StrokeThickness = 1, StrokeDashArray = [3, 3], Stroke = editing ? Tokens.Brush("Accent", 0.6) : Ink.Secondary, Opacity = editing ? 1 : 0.4 },
                Kit.Column(6, files, m.text.Length > 0 ? text : null).Pad(12, 8, 12, 8),
            },
            HorizontalAlignment = HorizontalAlignment.Right,
        }.Named(Texts.Queue_Label.Fill(("position", at + 1), ("total", total)) + ": " + m.text, "fd.composer.queue.item");
        SizeChanged += (_, _) => bubble.MaxWidth = Math.Max(200, ActualWidth * 0.8);
        bubble.MaxWidth = Math.Max(200, ActualWidth * 0.8);
        bubble.ContextRequested += (_, e) =>
        {
            ChatMenuFlyout.Show(bubble, Menu(m, first), e.TryGetPosition(bubble, out var p) ? p : null);
            e.Handled = true;
        };
        var time = Muted(WallClock.Time(services.Prefs, WallClock.Local(m.queuedAtMs))).With(t => t.Opacity = 0);
        StackPanel foot;
        if (editing)
        {
            foot = Kit.Row(2, new TextBlock { Text = Texts.Queue_Editing, FontSize = 12, Foreground = Ink.Text, VerticalAlignment = VerticalAlignment.Center }, Ghost(Texts.Setting_Cancel, composer.CancelQueuedEdit).Named(Texts.Queue_CancelEdit));
        }
        else
        {
            var now = Rust.SendNowTexts(m.text, composer.Working);
            var send = Ghost(Texts.Queue_SendNow, () => _ = composer.SendQueuedNowAsync(m));
            send.Content = Kit.Row(4, Kit.Icon(AppIcon.Up, 12), Muted(Texts.Queue_SendNow), first ? new KeyCaps([Texts.Queue_SendNowKey]) : null);
            send.Tip(first ? $"{now.title} ({Texts.Queue_SendNowKey})" : now.title).Id("fd.composer.queue.sendNow");
            var why = queue.LabelOf(m);
            foot = Kit.Row(2, time, why.Length == 0 ? null : Muted(why).With(t => { t.FontSize = 11; t.MaxWidth = 260; }).Tip(Texts.Queue_WhyTip), send,
                SoftButton.OfIcon(AppIcon.Edit, last ? Texts.Queue_EditTipKey : Texts.Queue_EditTip, () => composer.EditQueued(m), 24, 13).Named(Texts.Queue_EditLabel, "fd.composer.queue.edit"),
                SoftButton.OfIcon(AppIcon.Close, Texts.Queue_RemoveTip, () => _ = queue.RemoveAsync(m), 24, 11).Named(Texts.Queue_RemoveLabel, "fd.composer.queue.remove"));
        }
        foot.HorizontalAlignment = HorizontalAlignment.Right;
        var row = Kit.Column(4, bubble, foot.Pad(0, 0, 4, 0));
        row.Background = Tokens.Clear;
        row.PointerEntered += (_, _) => time.Opacity = 1;
        row.PointerExited += (_, _) => time.Opacity = 0;
        return row;
    }

    private IReadOnlyList<ChatMenuItem> Menu(QueuedTurn m, bool first)
    {
        List<ChatMenuItem> items = [new(Texts.Queue_EditTip, "Edit", () => composer.EditQueued(m)), new(composer.Working ? Texts.Queue_IntoTurn : Texts.Queue_StartTurn, "Up", () => _ = composer.SendQueuedNowAsync(m))];
        if (!first) items.Add(new(Texts.Queue_ToFront, "Up", () => _ = composer.Queue.MoveToFrontAsync(m)));
        items.Add(new(Texts.Queue_RemoveTip, "Delete", () => _ = composer.Queue.RemoveAsync(m)) { Destructive = true, SeparatorBefore = true });
        return items;
    }
}
