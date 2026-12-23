using Fondation.App.Chats;
using Fondation.App.Composer;
using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.ChatViews;

/// <summary>What the rows of the list share: the models, and the card under the pointer.</summary>
public sealed record ListContext(AppServices Services, ChatsViewModel Chats, ChatMenus Menus, HoverCard Card)
{
    public SidebarViewModel List => Chats.List;

    /// <summary>Files dropped on a thread: it opens, then its composer takes them.</summary>
    public Action<string, IReadOnlyList<IStorageItem>> FilesDropped { get; init; } = (_, _) => { };
}

/// <summary>
/// A thread of the sidebar: a card on the lines of its layout, or one line in a folder and on the shelves
/// (cardRowContent, slimRowContent of FondationMacApp.swift).
/// </summary>
public sealed partial class ThreadRowView : RowSurface
{
    /// <summary>The kind of the data of a dragged thread.</summary>
    public const string DragFormat = "dragged-thread";

    private static readonly TimeSpan ArmedFor = TimeSpan.FromSeconds(3);
    private readonly ListContext context;
    private readonly ThreadRow row;
    private readonly Border fill = new(), bar = new() { Width = 3, CornerRadius = new CornerRadius(1.5), HorizontalAlignment = HorizontalAlignment.Left, Background = Tokens.Brush("Accent") };
    private readonly ContentPresenter body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private ContentPresenter end = new();
    private TextBox? field;

    public ThreadRowView(ListContext context, ThreadRow row)
    {
        this.context = context;
        this.row = row;
        var radius = new CornerRadius(row.IsCard ? 8 : 7);
        fill.CornerRadius = radius;
        CornerRadius = radius;
        bar.Margin = new Thickness(-5, row.IsCard ? 12 : 8, 0, row.IsCard ? 12 : 8);
        body.Margin = row.IsCard ? new Thickness(10, 6, 10, 6) : new Thickness(row.Kind == ThreadRowKind.Grouped ? 36 : 10, 0, 10, 0);
        if (!row.IsCard) MinHeight = 34;
        Margin = new Thickness(8, 0, 8, row.IsCard ? 2 : 0);
        Content = new Grid { Children = { fill, body, bar } };
        body.VerticalAlignment = VerticalAlignment.Center;
        this.Id(row.Id);
        AutomationProperties.SetPositionInSet(this, 0);

        void Follow(object? _, System.ComponentModel.PropertyChangedEventArgs e) { if (e.PropertyName == nameof(ThreadRow.Face)) Draw(); }
        this.While(() => { row.PropertyChanged += Follow; Tokens.Changed += Draw; Draw(); }, () => { row.PropertyChanged -= Follow; Tokens.Changed -= Draw; context.Card.Leave(row.Id); });
        DoubleTapped += (_, e) => { if (row.Kind != ThreadRowKind.Settled) { context.List.StartRename(row.Id); e.Handled = true; } };
        KeyDown += (_, e) =>
        {
            if (ReferenceEquals(e.OriginalSource, this) && e.Key == VirtualKey.F2) { context.List.StartRename(row.Id); e.Handled = true; }
        };
        DragAndDrop();
        Draw();
    }

    private ThreadFace Face => row.Face;

    private bool Advanced => context.List.Advanced;

    protected override void Press(bool ctrl, bool shift)
    {
        context.Card.Close();
        if (row.Kind == ThreadRowKind.Settled) row.OpenCommand.Execute(null); else context.List.Click(row.Id, ctrl, shift);
    }

    protected override IReadOnlyList<ChatMenuItem> Menu()
    {
        context.Card.Close();
        return context.Menus.OfRow(row.Id);
    }

    protected override void Hovered(bool on)
    {
        Paint();
        end.Content = End();
        if (on && !Face.Renaming && context.List.Dragged.Length == 0 && (Advanced || !row.IsCard)) context.Card.Rest(this, row.Id, Face);
        else context.Card.Leave(row.Id);
    }

    private void Draw()
    {
        this.Named(row.AccessibleName);
        AutomationProperties.SetHelpText(this, row.StatusText);
        State = Face.IsSelected ? "selected" : "";
        CanDrag = !Face.Renaming;
        Paint();
        field = null;
        end = new ContentPresenter { VerticalAlignment = VerticalAlignment.Center };
        body.Content = row.IsCard ? Card() : Kit.Line(6, ("*", TitleOf(false)), ("Auto", end));
        end.Content = End();
        if (field is { } f && f.Tag is null)
        {
            f.Tag = true;
            f.Loaded += (_, _) => { f.Focus(FocusState.Programmatic); f.SelectAll(); };
        }
    }

    private void Paint()
    {
        fill.Background = Face.IsSelected ? Tokens.Brush("AccentSoft") : IsHovered ? Tokens.Brush("Fg04") : null;
        fill.BorderBrush = Tokens.Brush("AccentBorder");
        fill.BorderThickness = new Thickness(Face.IsSelected && row.IsCard ? 1 : 0);
        bar.Shown(Face.IsSelected);
    }

    // The lines of a card

    private StackPanel Card()
    {
        var lines = Face.Lines.Split('\n', StringSplitOptions.RemoveEmptyEntries).Select(l => l.Split(' ')).ToList();
        var column = Kit.Column(lines.Count > 2 ? 5 : 2);
        foreach (var line in lines) column.Children.Add(Line(line[0], line[1..]));
        return column;
    }

    /// <summary>Tokens from left to right; a spacer takes the room that is left, else the end of the line does.</summary>
    private Grid Line(string line, string[] tokens)
    {
        var cells = new List<(string, UIElement?)>();
        var spaced = tokens.Contains("spacer");
        for (var i = 0; i < tokens.Length; i++)
        {
            var parts = tokens[i].Split(':');
            var (id, form) = (parts[0], parts.Length > 1 ? parts[1] : "");
            var element = id == "spacer" ? new Border { MinWidth = 0 } : Token(id, form, i > 0 && tokens[i - 1] == "projectName");
            // The title takes the room before the spacer, so that it is what gets shorter.
            var title = id == "title";
            cells.Add((title || (id == "spacer" && !tokens.Any(t => t.StartsWith("title", StringComparison.Ordinal))) ? "*" : "Auto", element));
        }
        if (!spaced && !tokens.Any(t => t.StartsWith("title", StringComparison.Ordinal))) cells.Add(("*", new Border()));
        return Kit.Line(6, [.. cells]).With(g => g.MinHeight = line == "top" ? 20 : 18);
    }

    private FrameworkElement? Token(string id, string form, bool afterProject)
    {
        TextBlock Words(string text, double most = 160) => Kit.Text(text, 12, "TextMuted").With(t => t.MaxWidth = most);
        FrameworkElement Counter(AppIcon icon, int n, string help) => Kit.Row(3, Kit.Icon(icon, 11, "TextMuted"), Kit.Text(n.ToString(), 12, "TextMuted")).Tip(help).Named($"{help}: {n}");
        switch (id)
        {
            case "title": return TitleOf(form == "wrap");
            case "projectIcon": return new ProjectBadge { ProjectName = Face.ProjectName, HasProject = Face.HasProject, Size = 14 };
            case "projectName": return Words(Face.ProjectName);
            case "environment" when afterProject && form != "compact": return Words("· " + Face.Machine, 90).Tip(Face.Machine);
            case "environment": return Kit.Row(6, Kit.Icon(AppIcon.Laptop, 12, "TextMuted"), form == "compact" ? null : Words(Face.Machine, 90)).Tip(Face.Machine);
            case "branch": return Kit.Row(4, Kit.Icon(AppIcon.Branch, 11, "TextMuted"), form == "compact" ? null : Words(Face.Branch, 110)).Tip(Face.Branch);
            case "subagents": return Counter(AppIcon.Bot, Face.Subagents, Texts.Row_Subagents);
            case "agents": return new ProviderMark(context.Chats.Providers, Face.ProviderId, 12, 9).Tip(Face.ProviderLabel);
            case "time": return end;
            default: return null;
        }
    }

    private FrameworkElement TitleOf(bool wrap)
    {
        if (Face.Renaming)
        {
            field = Fields.Text(Face.Title, Texts.Row_TitlePlaceholder, double.NaN, height: 22, label: Texts.Row_TitlePlaceholder).Id("fd.sidebar.rename");
            field.Padding = new Thickness(4, 1, 4, 1);
            field.MinHeight = 22;
            var done = false;
            field.KeyDown += async (_, e) =>
            {
                if (e.Key == VirtualKey.Escape) { done = true; e.Handled = true; context.List.StartRename(null); }
                else if (e.Key == VirtualKey.Enter)
                {
                    e.Handled = true;
                    if (await context.Chats.RenameAsync(row.Id, field.Text)) done = true; else MessageBeep(0);
                }
            };
            var mine = field;
            field.LostFocus += (_, _) => DispatcherQueue.TryEnqueue(() =>
            {
                // A row drawn again has another field, and one that moves in the list takes the focus back.
                if (done || field != mine || context.List.Renaming != row.Id) return;
                if (mine.IsLoaded && mine.FocusState == FocusState.Unfocused) context.List.StartRename(null);
            });
            return field;
        }
        var bold = Face.Unread || (Face.IsSelected && row.IsCard);
        var title = new FadingText(Face.Title, 14, row.IsCard ? Face.IsSelected ? "TextStrong" : "Text" : Face.IsSelected ? "TextStrong" : "TextMuted",
            row.IsCard ? bold ? FontWeights.SemiBold : FontWeights.Medium : FontWeights.Normal, wrap ? 2 : 1);
        if (!Face.Unread || !row.IsCard) return title;
        return Kit.Line(6, ("Auto", new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 6, Height = 6, Fill = Tokens.Brush("Working") }.Tip(Texts.Row_Unread).Named(Texts.Row_Unread)), ("*", title));
    }

    /// <summary>The sound of Windows for a key that did nothing.</summary>
    [System.Runtime.InteropServices.DllImport("user32.dll")]
    [return: System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.Bool)]
    private static extern bool MessageBeep(uint type);

    internal static void Beep() => MessageBeep(0);

    // What is at the end of the title

    private StackPanel End()
    {
        var acting = IsHovered && !Face.Renaming;
        return row.Kind switch
        {
            ThreadRowKind.Snoozed when acting => Kit.Row(2, Action(AppIcon.Sunrise, Texts.Row_WakeNow, () => _ = context.Chats.WakeAsync([row.Id]))),
            ThreadRowKind.Snoozed => Kit.Row(4, Kit.Icon(AppIcon.Clock, 10, "Working"), Kit.Text(Face.Moment, 12, "Working")),
            ThreadRowKind.Settled when acting => Kit.Row(2, Action(AppIcon.Settle, Texts.Row_Unsettle, () => _ = context.Chats.UnsettleAsync([row.Id])), Archive()),
            ThreadRowKind.Settled => Kit.Row(0, Kit.Text(Face.Moment, 12, "TextMuted")),
            ThreadRowKind.Grouped when acting && Advanced => Kit.Row(2, Snooze(), Settle()),
            ThreadRowKind.Grouped => Kit.Row(7, Draft(), Status()),
            _ => CardEnd(acting),
        };
    }

    private StackPanel CardEnd(bool acting)
    {
        SoftButton? woke = null;
        if (Face.Woke)
        {
            woke = new SoftButton
            {
                MinHeight = 18, Padding = new Thickness(2, 0, 2, 0),
                Content = Kit.Row(4, Kit.Icon(AppIcon.Alarm, 11, "Amber"), Kit.Text(Texts.Row_Woke, 12.5, "Amber", FontWeights.Medium)),
            }.Does(() => _ = context.Chats.WakeAsync([row.Id])).Tip(Texts.Row_DismissWoke).Named(Texts.Row_DismissWoke);
        }
        if (acting)
        {
            return Kit.Row(7, woke, Kit.Row(2, Face.Pinned ? Action(AppIcon.Unpin, Texts.Row_Unpin, () => _ = context.Chats.PinAsync([row.Id], false)) : null,
                Advanced ? Snooze() : null, Advanced ? Settle() : null, Face.Working ? null : Archive()));
        }
        if (woke is not null) return Kit.Row(7, woke);
        return Kit.Row(7, Draft(),
            Face.Pinned ? Kit.Icon(AppIcon.Pin, 9, "TextMuted").With(i => i.IconVariant = FluentIcons.Common.IconVariant.Filled).Tip(Texts.Row_Pinned).Named(Texts.Row_Pinned) : null,
            Face.MemoryHelp.Length > 0 ? Kit.Icon(AppIcon.Memory, 10, "Amber").Tip(Face.MemoryHelp).Named(Face.MemoryHelp) : null, Status());
    }

    private RoleIcon? Draft() => Face.HasDraft ? Kit.Icon(AppIcon.NewChat, 10, "Amber").Tip(Texts.Row_UnsentDraft).Named(Texts.Row_UnsentDraft) : null;

    private StatusLabel Status() => new StatusLabel { Status = Face.Status, Text = Face.StatusText }.Tip(Face.StatusHelp);

    private static SoftButton Action(AppIcon icon, string tip, Action run)
    {
        var b = SoftButton.OfIcon(icon, tip, run, 22, 11, "TextMuted");
        b.Height = b.MinHeight = 18;
        b.IsTabStop = false;
        return b;
    }

    private SoftButton Settle() => Action(AppIcon.Settle, Texts.Row_Settle, () => _ = context.Chats.SettleAsync([row.Id]));

    private SoftButton Snooze()
    {
        var b = Action(AppIcon.Clock, Texts.Row_Snooze, () => { });
        b.Click += (_, _) => { context.Card.Close(); ChatMenuFlyout.Show(b, context.Menus.Snoozes([row.Id])); };
        return b;
    }

    /// <summary>With the setting that asks, the first click turns it red for 3 seconds and the second archives.</summary>
    private SoftButton Archive()
    {
        var asks = context.Services.Prefs.Bool("pref.confirmArchive");
        var armed = false;
        var b = Action(AppIcon.Archive, Texts.Row_Archive, () => { });
        b.Click += (_, _) =>
        {
            if (!asks || armed) { _ = context.Chats.ArchiveAsync([row.Id]); return; }
            armed = true;
            void Say(string words, string color) { b.Tip(words).Named(words); ((RoleIcon)b.Content).Foreground = Tokens.Brush(color); }
            Say(Texts.Archive_ClickAgain, "Removed");
            var timer = DispatcherQueue.CreateTimer();
            timer.Interval = ArmedFor;
            timer.IsRepeating = false;
            timer.Tick += (_, _) => { armed = false; Say(Texts.Row_Archive, "TextMuted"); };
            timer.Start();
        };
        return b;
    }

    // Drag and drop

    private void DragAndDrop()
    {
        AllowDrop = true;
        DragStarting += (_, e) =>
        {
            e.Data.SetText(row.Id);
            e.Data.Properties[DragFormat] = row.Id;
            e.Data.RequestedOperation = DataPackageOperation.Move;
            context.Card.Close();
            // The places to drop on appear once the drag has begun: a change of the list before cancels it.
            DispatcherQueue.TryEnqueue(() => context.List.Drag(row.Id));
        };
        DropCompleted += (_, _) => context.List.Drag("");
        DragOver += (_, e) =>
        {
            if (e.DataView.Contains(StandardDataFormats.StorageItems)) e.AcceptedOperation = DataPackageOperation.Copy;
            else if (row.Section.Length > 0 && e.DataView.Properties.ContainsKey(DragFormat)) e.AcceptedOperation = DataPackageOperation.Move;
            else return;
            e.DragUIOverride.IsCaptionVisible = false;
            e.Handled = true;
        };
        Drop += async (_, e) =>
        {
            if (e.DataView.Contains(StandardDataFormats.StorageItems))
            {
                e.Handled = true;
                var wait = e.GetDeferral();
                var items = await e.DataView.GetStorageItemsAsync();
                wait.Complete();
                context.FilesDropped(row.Id, [.. items]);
            }
            else if (row.Section.Length > 0 && e.DataView.Properties.TryGetValue(DragFormat, out var id) && id is string thread)
            {
                e.Handled = true;
                await context.Chats.DropAsync(thread, row.Section, row.Id);
            }
        };
    }
}

/// <summary>A text whose end fades away where the room ends (threadTitleFade); with a contrast theme it ends with dots.</summary>
public sealed partial class FadingText : UserControl
{
    private const double Fade = 24;
    private readonly TextBlock text;
    private readonly string brush;

    public FadingText(string words, double size, string brush, Windows.UI.Text.FontWeight weight, int lines = 1)
    {
        this.brush = brush;
        IsTabStop = false;
        VerticalAlignment = VerticalAlignment.Center;
        text = Kit.Text(words, size, brush, weight, wrap: lines > 1);
        text.MaxLines = lines;
        text.TextTrimming = lines > 1 || new Windows.UI.ViewManagement.AccessibilitySettings().HighContrast ? TextTrimming.CharacterEllipsis : TextTrimming.Clip;
        Content = text;
        if (text.TextTrimming == TextTrimming.Clip) text.SizeChanged += (_, _) => Paint();
    }

    private void Paint()
    {
        if (!text.IsTextTrimmed || text.ActualWidth <= Fade * 2)
        {
            text.Foreground = Tokens.Brush(brush);
            return;
        }
        var color = Tokens.Color(brush);
        text.Foreground = new LinearGradientBrush
        {
            StartPoint = new(0, 0), EndPoint = new(1, 0),
            GradientStops =
            {
                new GradientStop { Color = color, Offset = 1 - Fade / text.ActualWidth },
                new GradientStop { Color = Windows.UI.Color.FromArgb(0, color.R, color.G, color.B), Offset = 1 },
            },
        };
    }
}
