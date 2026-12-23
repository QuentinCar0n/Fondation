using System.ComponentModel;
using Fondation.App.Chats;
using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;

namespace Fondation.App.ChatViews;

/// <summary>
/// The threads of the sidebar: the list, then the shelves (Working, Snoozed, Settled) at the foot of the column
/// when there is room (sidebarListContent of FondationMacApp.swift).
/// </summary>
public sealed partial class ThreadList : UserControl
{
    private static readonly TimeSpan Clock = TimeSpan.FromSeconds(5);

    public ThreadList(ListContext context)
    {
        IsTabStop = false;
        ItemsRepeater Repeater(object rows, string id) => new ItemsRepeater { ItemsSource = rows, ItemTemplate = new RowFactory(context), Layout = new StackLayout(), XYFocusKeyboardNavigation = XYFocusKeyboardNavigationMode.Enabled }.Named(Texts.Chats_Threads, id);
        Content = Kit.Stack(0, ("Auto", Repeater(context.List.Rows, "fd.sidebar.list")), ("*", new Border { MinHeight = 12 }), ("Auto", Repeater(context.List.Shelves, "fd.sidebar.shelves")));

        var clock = DispatcherQueue.CreateTimer();
        clock.Interval = Clock;
        clock.Tick += (_, _) => { if (context.List.Dragged.Length == 0) context.List.Refresh(); };
        ScrollViewer? scroller = null;
        void Fit(object? _ = null, object? __ = null)
        {
            if (scroller is null) return;
            var above = TransformToVisual((UIElement)scroller.Content).TransformPoint(new(0, 0)).Y;
            MinHeight = Math.Max(0, scroller.ViewportHeight - above - scroller.Padding.Top - scroller.Padding.Bottom);
        }
        this.While(() =>
        {
            clock.Start();
            for (DependencyObject? at = this; at is not null && scroller is null; at = VisualTreeHelper.GetParent(at)) scroller = at as ScrollViewer;
            if (scroller is not null)
            {
                scroller.SizeChanged += Fit;
                scroller.VerticalScrollBarVisibility = ScrollBarVisibility.Hidden;
            }
            LayoutUpdated += Settle;
        }, () => { clock.Stop(); if (scroller is not null) scroller.SizeChanged -= Fit; LayoutUpdated -= Settle; });
        void Settle(object? _, object __) => Fit();
        // Escape: no more selection of several, else the page over the conversation closes.
        KeyDown += (_, e) =>
        {
            if (e.Key != Windows.System.VirtualKey.Escape) return;
            if (context.List.Selection.Count > 0) context.List.ClearSelection();
            else if (context.Services.Shell.Page is not null and not PageIds.Bot) context.Services.Shell.ClosePage();
            else return;
            e.Handled = true;
        };
    }

    /// <summary>
    /// One view for each row, kept: a row that moves keeps its focus, and the field of a rename its text. The
    /// repeater never gives an element back to its factory for good, so a new view each time would pile up.
    /// </summary>
    private sealed partial class RowFactory(ListContext context) : IElementFactory
    {
        private readonly System.Runtime.CompilerServices.ConditionalWeakTable<object, UIElement> views = [];

        public UIElement GetElement(ElementFactoryGetArgs args) => views.GetValue(args.Data, Make);

        private UIElement Make(object row) => row switch
        {
            ThreadRow r => new ThreadRowView(context, r),
            GroupRow r => new GroupRowView(context, r),
            FolderRow r => new FolderRowView(context, r),
            ShelfRow r => new ShelfRowView(context, r),
            SectionRow r => new SectionView(context, r),
            MoreRow r => new MoreRowView(r),
            ButtonRow r => ListButtons.Of(r),
            DraftRow r => new DraftRowView(context, r),
            MessageHitRow r => new MessageHitView(r),
            MessageRow r => ListButtons.Message(r),
            _ => new Border(),
        };

        public void RecycleElement(ElementFactoryRecycleArgs args) { }
    }
}

internal static class RowBinding
{
    /// <summary>Draws now and at each change of the row, while the view is on screen.</summary>
    public static void Bind(this FrameworkElement view, INotifyPropertyChanged row, Action draw)
    {
        void Follow(object? _, PropertyChangedEventArgs __) => draw();
        view.While(() => { row.PropertyChanged += Follow; draw(); }, () => row.PropertyChanged -= Follow);
        draw();
    }

    /// <summary>Takes a thread that is dropped here.</summary>
    public static void TakesThreads(this UIElement view, Func<string, Task> drop)
    {
        view.AllowDrop = true;
        view.DragOver += (_, e) =>
        {
            if (!e.DataView.Properties.ContainsKey(ThreadRowView.DragFormat)) return;
            e.AcceptedOperation = DataPackageOperation.Move;
            e.DragUIOverride.IsCaptionVisible = false;
            e.Handled = true;
        };
        view.Drop += async (_, e) =>
        {
            if (!e.DataView.Properties.TryGetValue(ThreadRowView.DragFormat, out var id) || id is not string thread) return;
            e.Handled = true;
            await drop(thread);
        };
    }
}

/// <summary>"Pinned", "Projects"; during a drag a place to drop on.</summary>
internal sealed partial class SectionView : UserControl
{
    public SectionView(ListContext context, SectionRow row)
    {
        IsTabStop = false;
        Content = new Grid
        {
            MinHeight = 26, Padding = new Thickness(18, 0, 18, 0), Background = row.Target.Length > 0 ? Tokens.Brush("Fg04") : Tokens.Clear,
            Children = { Kit.Text(row.Title, 12, "TextMuted", FontWeights.Medium).Heading(2) },
        };
        this.Named(row.Title, "fd.sidebar." + row.Key);
        if (row.Target.Length > 0) this.TakesThreads(id => context.Chats.DropAsync(id, row.Target));
    }
}

/// <summary>The header of a group of threads.</summary>
internal sealed partial class GroupRowView : RowSurface
{
    private readonly ListContext context;
    private readonly GroupRow row;

    public GroupRowView(ListContext context, GroupRow row)
    {
        (this.context, this.row) = (context, row);
        var chevron = Kit.Icon(AppIcon.FolderOpen, 9, "Text");
        var count = Kit.Text("", 12, "TextMuted");
        var tip = Texts.Group_Actions.Fill(("name", row.Name));
        var more = SoftButton.OfIcon(AppIcon.More, tip, null, 22, 14);
        more.Click += (_, _) => ChatMenuFlyout.Show(more, Menu());
        Content = Kit.Line(6, ("Auto", chevron), ("Auto", Kit.Text(row.Name, 12.5, "Text", FontWeights.Medium).With(t => t.MaxWidth = 170)), ("*", count), ("Auto", more))
            .With(g => { g.MinHeight = 30; g.Padding = new Thickness(18, 0, 12, 0); });
        this.Named(row.Name, "fd.sidebar.group." + row.Name);
        this.Bind(row, () =>
        {
            chevron.Role = row.Collapsed ? AppIcon.FolderClosed : AppIcon.FolderOpen;
            count.Text = row.ThreadIds.Count.ToString();
            State = row.Collapsed ? Texts.Folder_Collapsed : Texts.Folder_Expanded;
        });
        this.TakesThreads(id => context.Chats.DropOnGroupAsync(id, row.Name));
    }

    protected override void Press(bool ctrl, bool shift) => row.ToggleCommand.Execute(null);

    protected override IReadOnlyList<ChatMenuItem> Menu() => context.Menus.OfGroup(row.Name, row.ThreadIds);
}

/// <summary>A project folder, or "Chats": the threads without a project.</summary>
internal sealed partial class FolderRowView : RowSurface
{
    private const string DragFormat = "dragged-project";
    private readonly ListContext context;
    private readonly FolderRow row;

    public FolderRowView(ListContext context, FolderRow row)
    {
        (this.context, this.row) = (context, row);
        var chats = !row.IsProject;
        var name = Kit.Text("", chats ? 12 : 14, chats ? "TextMuted" : "Text", chats ? FontWeights.Medium : FontWeights.Normal);
        var count = Kit.Text("", chats ? 12 : 11.5, "TextMuted").Digits();
        if (chats) count.Opacity = 0.7;
        var age = Kit.Text("", 11.5, "TextMuted");
        var chevron = Kit.Icon(AppIcon.FolderOpen, chats ? 9 : 10, "TextMuted");
        var add = SoftButton.OfIcon(AppIcon.Add, "", () => Start(), chats ? 22 : 24, 14, "TextMuted");
        var line = new Border { Height = 2, Background = Tokens.Brush("Accent"), VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(12, 0, 12, 0) }.Shown(false);
        var cells = chats
            ? Kit.Line(6, ("Auto", name), ("Auto", count), ("Auto", chevron), ("*", new Border()), ("Auto", add)).With(g => { g.MinHeight = 26; g.Padding = new Thickness(18, 0, 14, 0); })
            : Kit.Line(8, ("Auto", new ProjectBadge { Size = 18 }), ("Auto", name), ("*", count), ("Auto", age), ("Auto", add), ("Auto", chevron)).With(g => { g.MinHeight = 38; g.Padding = new Thickness(17, 0, 15, 0); });
        Content = new Grid { Children = { cells, line } };
        this.Id(row.Id);
        this.Bind(row, () =>
        {
            name.Text = row.Name;
            name.MaxWidth = 150;
            count.Text = row.Count;
            age.Text = row.Age;
            chevron.Role = row.Collapsed ? AppIcon.FolderClosed : AppIcon.FolderOpen;
            if (!chats) ((ProjectBadge)cells.Children[0]).ProjectName = row.Name;
            var start = chats ? Texts.Folder_NewWithout : Texts.Folder_NewChat.Fill(("project", row.Name));
            add.Tip(start).Named(start);
            this.Named(chats ? Texts.Folder_Chats.Fill(("count", row.Count)) : row.Name).Tip(row.Path);
            AutomationProperties.SetHelpText(this, chats ? "" : (row.Collapsed ? Texts.Folder_Expand : Texts.Folder_Collapse).Fill(("project", row.Name)));
            State = row.Collapsed ? Texts.Folder_Collapsed : Texts.Folder_Expanded;
        });
        if (chats) return;

        // The manual order: the headers move by hand.
        CanDrag = context.List.CanOrderProjects;
        if (CanDrag) AutomationProperties.SetFullDescription(this, Texts.Folder_Reorder);
        DragStarting += (_, e) => { e.Data.Properties[DragFormat] = row.Id; e.Data.SetText(row.Name); e.Data.RequestedOperation = DataPackageOperation.Move; };
        AllowDrop = true;
        DragOver += (_, e) =>
        {
            if (!context.List.CanOrderProjects || !e.DataView.Properties.ContainsKey(DragFormat)) return;
            line.Shown(true);
            e.AcceptedOperation = DataPackageOperation.Move;
            e.DragUIOverride.IsCaptionVisible = false;
            e.Handled = true;
        };
        DragLeave += (_, _) => line.Shown(false);
        Drop += (_, e) =>
        {
            line.Shown(false);
            if (!e.DataView.Properties.TryGetValue(DragFormat, out var id) || id is not string project) return;
            e.Handled = true;
            context.List.MoveProject(project, row.Id);
        };
    }

    private void Start()
    {
        if (row.IsProject) context.Services.Shell.StartDraft(row.Id); else context.Services.Commands.Run("chat.newWithoutProject");
    }

    protected override void Press(bool ctrl, bool shift) => row.ToggleCommand.Execute(null);

    protected override IReadOnlyList<ChatMenuItem> Menu() => context.List.ProjectOf(row.Id) is { } p ? context.Menus.OfFolder(p) : [];
}

/// <summary>Working, Snoozed, Settled.</summary>
internal sealed partial class ShelfRowView : RowSurface
{
    private readonly ListContext context;
    private readonly ShelfRow row;

    public ShelfRowView(ListContext context, ShelfRow row)
    {
        (this.context, this.row) = (context, row);
        var count = Kit.Text("", 12.5);
        var chevron = Kit.Icon(AppIcon.FolderClosed, 9.5, "Text");
        Content = Kit.Line(8, ("*", Kit.Text(row.Title, 12.5)), ("Auto", count), ("Auto", chevron)).With(g => { g.MinHeight = 33; g.Padding = new Thickness(18, 0, 18, 0); });
        this.Bind(row, () =>
        {
            count.Text = row.Count;
            chevron.Role = row.Open ? AppIcon.FolderOpen : AppIcon.FolderClosed;
            this.Named($"{row.Title}, {row.Count}", "fd.sidebar.shelf." + row.Id);
            State = row.Open ? Texts.Folder_Expanded : Texts.Folder_Collapsed;
        });
        if (row.Id == "settled") this.TakesThreads(id => context.Chats.DropAsync(id, "settled"));
    }

    protected override void Press(bool ctrl, bool shift) => row.ToggleCommand.Execute(null);

    protected override IReadOnlyList<ChatMenuItem> Menu() => row.Id == "settled" ? context.Menus.OfSettled() : [];
}

/// <summary>"Show 4 more", "Show less".</summary>
internal sealed partial class MoreRowView : RowSurface
{
    private readonly MoreRow row;

    public MoreRowView(MoreRow row)
    {
        this.row = row;
        var chevron = Kit.Icon(AppIcon.FolderOpen, 10, "TextMuted");
        var text = Kit.Text("", 12.5, "TextMuted");
        Content = Kit.Row(6, chevron, text).With(p => { p.MinHeight = 30; p.Margin = new Thickness(row.FolderId == "settled" ? 10 : 36, 0, 0, 0); });
        Margin = new Thickness(8, 0, 8, 0);
        this.Bind(row, () =>
        {
            text.Text = row.Text;
            Motion.Turn(chevron, row.Expanded ? 180 : 0);
            this.Named(row.Text, "fd.sidebar.more." + row.FolderId);
        });
    }

    protected override void Press(bool ctrl, bool shift) => row.ToggleCommand.Execute(null);
}

internal static class ListButtons
{
    public static FrameworkElement Message(MessageRow row) => row.Centered
        ? new Grid { Height = 64, Children = { Kit.Text(row.Text, 12, "TextMuted", wrap: true).With(t => { t.HorizontalAlignment = HorizontalAlignment.Center; t.TextAlignment = TextAlignment.Center; }) } }
        : Kit.Text(row.Text, 12.5, "TextMuted", wrap: true).Pad(17, 9, 17, 9);

    public static FrameworkElement Of(ButtonRow row)
    {
        switch (row.Kind)
        {
            case ListButtonKind.Plain:
                return SoftButton.Ghost(row.Title, row.Run, text: "Fg").With(b => b.HorizontalAlignment = HorizontalAlignment.Center).Id("fd.sidebar.showAll");
            case ListButtonKind.AddProject:
                return new SoftButton
                {
                    MinHeight = 24, Padding = new Thickness(8, 0, 8, 0), CornerRadius = new CornerRadius(6), HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(17, 0, 0, 8),
                    Content = Kit.Row(5, Kit.Icon(AppIcon.Add, 10, "Text"), Kit.Text(row.Title, 12, weight: FontWeights.Medium)),
                }.Colors(null, "Fg06", "Border").Does(row.Run).Named(row.Title, "fd.sidebar.addProject");
            default:
                var count = Kit.Text("", 12.5, "TextMuted");
                var next = Kit.Icon(AppIcon.Next, 9.5, "TextMuted");
                var words = Kit.Text(row.Title, 12.5, "TextMuted");
                var b = SoftButton.OfRow(Kit.Line(8, ("Auto", Kit.Icon(AppIcon.Archive, 13, "TextMuted")), ("*", words), ("Auto", count), ("Auto", next)), row.Run, 30, 0);
                b.Padding = new Thickness(18, 0, 18, 0);
                b.HoverFill = Tokens.Clear;
                b.PointerEntered += (_, _) => words.Foreground = Tokens.Brush("Text");
                b.PointerExited += (_, _) => words.Foreground = Tokens.Brush("TextMuted");
                b.Bind(row, () =>
                {
                    count.Text = row.Count;
                    next.Shown(row.Count.Length > 0);
                    b.Named(row.Count.Length > 0 ? Texts.Chats_ArchivedCount.Fill(("title", row.Title), ("count", row.Count)) : row.Title, "fd.sidebar." + (row.Count.Length > 0 ? "archived" : "archiveSettled"));
                });
                return b;
        }
    }
}

/// <summary>A message found: the title of its thread, then the words around.</summary>
internal sealed partial class MessageHitView : RowSurface
{
    private readonly MessageHitRow row;

    public MessageHitView(MessageHitRow row)
    {
        this.row = row;
        var text = new TextBlock { FontSize = 12, TextWrapping = TextWrapping.Wrap, MaxLines = 2, TextTrimming = TextTrimming.CharacterEllipsis, Foreground = Tokens.Brush("TextMuted") };
        var x = row.Excerpt;
        if (x.prefix is { } who) text.Inlines.Add(new Run { Text = who + " ", FontWeight = FontWeights.Medium, Foreground = x.fromUser ? Tokens.Brush("TextMuted") : Tokens.Fixed(Tokens.Dark ? 0x33D499u : 0x059669u) });
        var at = 0;
        foreach (var h in x.highlights)
        {
            var (from, to) = ((int)h.start, (int)h.end);
            if (from < at || to > x.text.Length) continue;
            if (from > at) text.Inlines.Add(new Run { Text = x.text[at..from] });
            text.Inlines.Add(new Run { Text = x.text[from..to], FontWeight = FontWeights.Bold, Foreground = Tokens.Brush("Text") });
            at = to;
        }
        if (at < x.text.Length) text.Inlines.Add(new Run { Text = x.text[at..] });
        var fill = new Border { CornerRadius = new CornerRadius(8), Padding = new Thickness(10, 7, 10, 7), Child = Kit.Column(3, Kit.Text(row.ThreadTitle, 13, "TextStrong", FontWeights.Medium), text) };
        Content = fill;
        Margin = new Thickness(8, 0, 8, 0);
        this.Named($"{row.ThreadTitle}, {x.prefix} {x.text}", "fd.sidebar.hit." + row.ThreadId);
        PointerEntered += (_, _) => fill.Background = Tokens.Brush("Fg04");
        PointerExited += (_, _) => fill.Background = null;
    }

    protected override void Press(bool ctrl, bool shift) => row.OpenCommand.Execute(null);
}

/// <summary>The new chat that waits, at the top of the list.</summary>
internal sealed partial class DraftRowView : RowSurface
{
    private readonly ListContext context;
    private readonly DraftRow row;
    private readonly Border fill;
    private readonly SoftButton discard;

    public DraftRowView(ListContext context, DraftRow row)
    {
        (this.context, this.row) = (context, row);
        discard = SoftButton.OfIcon(AppIcon.Close, Texts.Draft_Discard, () => context.Services.Commands.Run("draft.discard"), 18, 9).Id("fd.sidebar.draft.discard");
        discard.Opacity = 0;
        fill = new Border { CornerRadius = new CornerRadius(8), Padding = new Thickness(10, 6, 10, 6) };
        Content = fill;
        Margin = new Thickness(8, 0, 8, 2);
        this.Bind(row, Draw);
    }

    private void Draw()
    {
        var face = row.Face;
        fill.Background = face.Selected ? Tokens.Brush("SelectedRow") : IsHovered ? Tokens.Brush("Fg04") : null;
        (discard.Parent as Panel)?.Children.Remove(discard);
        fill.Child = Kit.Column(2,
            Kit.Line(6, ("Auto", Kit.Icon(AppIcon.NewChat, 10, "Amber").Decorative()), ("Auto", new ProjectBadge { ProjectName = face.Project?.Name ?? "", HasProject = face.Project is not null, Size = 14 }),
                ("*", Kit.Text(face.Project?.Name ?? Texts.Chats_NoProject, 12.5, "TextMuted")), ("Auto", discard)).With(g => g.MinHeight = 20),
            Kit.Text(face.Preview, 14, "TextStrong"));
        this.Named(Rust.DraftAccessibilityLabel(face.Preview), "fd.sidebar.draft");
    }

    protected override void Hovered(bool on)
    {
        discard.Opacity = on ? 1 : 0;
        discard.IsHitTestVisible = on;
        fill.Background = row.Face.Selected ? Tokens.Brush("SelectedRow") : on ? Tokens.Brush("Fg04") : null;
    }

    protected override void Press(bool ctrl, bool shift) => context.Services.Shell.StartDraft(row.Face.Project?.Id);

    protected override IReadOnlyList<ChatMenuItem> Menu() => context.Menus.OfDraft(row.Face.Project, "", () => context.Services.Commands.Run("draft.discard"));
}
