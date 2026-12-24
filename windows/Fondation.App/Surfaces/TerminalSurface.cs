using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Rows = Fondation.App.Conversation.Rows;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using uniffi.fondation_client_core;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;

namespace Fondation.App.Surfaces;

/// <summary>
/// The terminals of the project (LiveTerminalView): one fills the surface, two to four stand side by side or one above
/// the other, with their list at the right.
/// </summary>
internal sealed partial class TerminalSurface : UserControl
{
    private readonly AppServices services;
    private readonly TerminalsModel model;
    private readonly Dictionary<string, TerminalPane> panes = [];
    private readonly Grid host = new();
    private readonly Border side = new();
    private string laid = "";

    public TerminalSurface(AppServices services, TerminalsModel model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        Content = host;
        this.Id("fd.terminal.surface");
        List<IDisposable> commands = [];
        this.While(() =>
        {
            model.Changed += Draw;
            model.FocusAsked += TakeFocus;
            var c = services.Commands;
            commands.Add(c.Flag("terminalFocus", () => panes.Values.Any(p => p.HasKeyboard)));
            foreach (var id in new[] { "terminal.new", "terminal.split", "terminal.splitVertical", "terminal.close", "terminal.next", "terminal.previous" }) commands.Add(c.Handle(id, () => { Run(Rust.TerminalCommand(id)); return true; }));
            model.Show();
            Draw();
            TakeFocus();
        }, () =>
        {
            model.Changed -= Draw;
            model.FocusAsked -= TakeFocus;
            foreach (var c in commands) c.Dispose();
            commands.Clear();
        });
    }

    private void Run(TerminalCommand command)
    {
        if (command == TerminalCommand.Close) _ = CloseAsync();
        else model.Apply(command);
    }

    private async Task CloseAsync(string? id = null)
    {
        if (id is not null) model.Activate(id);
        if (model.Active is null) return;
        var q = Rust.TerminalCloseQuestion();
        if (model.AsksBeforeClosing && !await Dialogs.AskAsync(XamlRoot, q.title, q.message, q.confirm, destructive: true, cancel: q.cancel)) { TakeFocus(); return; }
        model.Apply(TerminalCommand.Close);
    }

    private void TakeFocus() => DispatcherQueue.TryEnqueue(() => { if (model.Active is { } a && panes.TryGetValue(a.Id, out var pane)) pane.TakeFocus(); });

    private void Draw()
    {
        var group = model.Group;
        // The panes stay where they are, with their keyboard, while only the active one changes.
        var now = $"{group.stacked && group.ids.Count > 1} {string.Join(' ', group.ids)}";
        if (now == laid && group.ids.Count > 0)
        {
            if (group.ids.Count == 1) return;
            foreach (var id in group.ids) panes[id].Frame(group.active == id);
            side.Child = List(group, model.View);
            return;
        }
        laid = now;
        foreach (var gone in panes.Keys.Except(group.ids).ToList()) panes.Remove(gone);
        foreach (var p in panes.Values.Cast<FrameworkElement>().Append(side)) (p.Parent as Panel)?.Children.Remove(p);
        host.Children.Clear();
        host.RowDefinitions.Clear();
        host.ColumnDefinitions.Clear();
        if (group.ids.Count == 0) { host.Children.Add(Empty()); return; }
        foreach (var id in group.ids) if (!panes.ContainsKey(id) && model.Of(id) is { } session) panes[id] = new TerminalPane(services, model, session, Menu);
        if (group.ids.Count == 1)
        {
            var one = panes[group.ids[0]];
            one.Frame(null);
            host.Children.Add(one);
            host.Children.Add(Kit.Box(Cluster(), "Canvas", "Border", 6).With(b => { b.HorizontalAlignment = HorizontalAlignment.Right; b.VerticalAlignment = VerticalAlignment.Top; b.Margin = new Thickness(8); }));
            return;
        }
        side.Child = List(group, model.View);
        var layout = new Grid();
        for (var i = 0; i < group.ids.Count; i++)
        {
            var pane = panes[group.ids[i]];
            pane.Frame(group.active == group.ids[i]);
            if (group.stacked) { layout.RowDefinitions.Add(new()); Grid.SetRow(pane, i); Grid.SetColumn(pane, 0); }
            else { layout.ColumnDefinitions.Add(new()); Grid.SetColumn(pane, i); Grid.SetRow(pane, 0); }
            layout.Children.Add(pane);
        }
        host.Children.Add(Kit.Line(6, ("*", layout), ("144", side)).With(g => g.Padding = new Thickness(6)));
    }

    private StackPanel Empty()
    {
        var key = services.Keys.Hint("terminal.new") is { Length: > 0 } k ? k : "Ctrl+Shift+N";
        var add = new SoftButton { MinHeight = 24, CornerRadius = new CornerRadius(6), Padding = new Thickness(8, 0, 8, 0), HorizontalAlignment = HorizontalAlignment.Center, Content = Kit.Text($"{Texts.Terminal_New} ({key})", 12, "TextStrong", FontWeights.Medium) }
            .Colors(null, "Fg04", "Border").Does(() => Run(TerminalCommand.New)).Named(Texts.Terminal_New, "fd.terminal.new");
        return Kit.Column(12, Kit.Text(Texts.Terminal_None, 13, "TextMuted", wrap: true).With(t => t.HorizontalAlignment = HorizontalAlignment.Center), add).With(c => { c.VerticalAlignment = VerticalAlignment.Center; c.Id("fd.terminal.none"); });
    }

    /// <summary>Split in two ways, new, close.</summary>
    private StackPanel Cluster()
    {
        var view = model.View;
        static Border Rule() => new() { Width = 1, Height = 16, Background = Tokens.Brush("Border") };
        SoftButton Button(string symbol, string name, string command, string id, bool enabled)
        {
            var tip = enabled ? services.Keys.WithHint(name, command) : name;
            var b = new SoftButton { Width = 24, Height = 22, Content = Rows.Symbol(symbol, 14, "Text"), IsEnabled = enabled, Opacity = enabled ? 1 : 0.64 }.Colors(null, "Fg06");
            return b.Does(() => Run(Rust.TerminalCommand(command))).Tip(tip).Named(name, id);
        }
        return Kit.Row(0, Button("rectangle.split.2x1", view.splitHelp, "terminal.split", "fd.terminal.split", view.canSplit), Rule(),
            Button("rectangle.split.1x2", Texts.Terminal_SplitVertically, "terminal.splitVertical", "fd.terminal.splitVertical", view.canSplit), Rule(),
            Button("plus", Texts.Terminal_New, "terminal.new", "fd.terminal.add", true), Rule(), Button("trash", Texts.Terminal_Close, "terminal.close", "fd.terminal.close", model.Active is not null));
    }

    private Border List(TerminalGroup group, TerminalGroupView view)
    {
        var rows = Kit.Column(2);
        for (var i = 0; i < group.ids.Count; i++)
        {
            var (id, on) = (group.ids[i], group.active == group.ids[i]);
            var row = SoftButton.OfRow(Kit.Row(6, Kit.Icon(AppIcon.Terminal, 12, on ? "TextStrong" : "TextMuted"), Kit.Text(view.names[i], 12, on ? "TextStrong" : "TextMuted")).With(r => r.Padding = new Thickness(6, 0, 6, 0)), () => { model.Activate(id); TakeFocus(); }, 24, 6)
                .Named(view.names[i], "fd.terminal.row").State(on ? Texts.Question_Selected : "");
            if (on) row.Chosen(true).Background = Tokens.Brush("Pill");
            var menu = new MenuFlyout
            {
                Items =
                {
                    Item(Texts.Terminal_Previous, () => Run(TerminalCommand.Previous)), Item(Texts.Terminal_Next, () => Run(TerminalCommand.Next)), new MenuFlyoutSeparator(), Item(Texts.Terminal_Close, () => _ = CloseAsync(id)),
                },
            };
            row.ContextFlyout = menu;
            rows.Children.Add(row);
        }
        return new Border
        {
            Background = Tokens.Brush("Fg", 0.03), BorderBrush = Tokens.Brush("Border", 0.7), BorderThickness = new Thickness(1),
            Child = Kit.Column(0, Cluster().With(c => { c.HorizontalAlignment = HorizontalAlignment.Right; c.Height = 22; }), Kit.Rule("Border"),
                Kit.Row(6, Rows.Symbol(group.stacked ? "rectangle.split.1x2" : "rectangle.split.2x1", 12, "TextMuted"), Kit.Text(view.layout, 11, "TextMuted").Id("fd.terminal.layout")).Pad(10, 6, 10, 0), rows.Pad(4, 4, 4, 4)),
        };
    }

    internal static MenuFlyoutItem Item(string text, Action run, bool enabled = true)
    {
        var i = new MenuFlyoutItem { Text = text, IsEnabled = enabled };
        i.Click += (_, _) => run();
        return i;
    }

    /// <summary>The menu of a pane, after what is of the pane itself.</summary>
    private void Menu(MenuFlyout menu)
    {
        if (model.Group.ids.Count < 2) return;
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(Item(Texts.Terminal_Previous, () => Run(TerminalCommand.Previous)));
        menu.Items.Add(Item(Texts.Terminal_Next, () => Run(TerminalCommand.Next)));
    }
}

/// <summary>
/// The screen of a terminal: rows of plain text from the daemon, a cursor while it has the keyboard, links, a search.
/// Every key but those of the app goes to the program.
/// </summary>
internal sealed partial class TerminalPane : UserControl
{
    private readonly AppServices services;
    private readonly TerminalsModel model;
    private readonly TerminalSession session;
    private readonly Action<MenuFlyout> more;
    private readonly RichTextBlock text = new() { TextWrapping = TextWrapping.NoWrap, IsTextSelectionEnabled = true, Padding = new Thickness(4), ContextFlyout = null, SelectionFlyout = null };
    private readonly ScrollViewer scroll;
    private readonly Border frame;
    private readonly Catcher keys = new();
    private readonly TextBox find;
    private readonly TextBlock count = Kit.Text("", 11, "TextMuted").Id("fd.terminal.find.count");
    private readonly Grid bar;
    private readonly List<Paragraph> lines = [];
    // Behind the rows: those that match, those that are selected. Over them: the cursor.
    private readonly Canvas marks = new() { IsHitTestVisible = false };
    private readonly TextBlock under = new();
    private readonly Border cursor;
    private List<TerminalRow> drawn = [];
    private (double Width, double Height) cell;
    private bool selectedAll;

    public TerminalPane(AppServices services, TerminalsModel model, TerminalSession session, Action<MenuFlyout> more)
    {
        (this.services, this.model, this.session, this.more) = (services, model, session, more);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        cursor = new Border { Child = under, IsHitTestVisible = false, Visibility = Visibility.Collapsed };
        scroll = new ScrollViewer { Content = new Grid { Children = { marks, text, new Canvas { IsHitTestVisible = false, Children = { cursor } } } }, HorizontalScrollMode = ScrollMode.Disabled, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, IsTabStop = false };
        find = new TextBox { PlaceholderText = Texts.Terminal_Find, FontSize = 12, BorderThickness = new Thickness(0), Background = Tokens.Clear, MinHeight = 0, Height = 26, Padding = new Thickness(0, 4, 0, 0) }.Named(Texts.Terminal_Find, "fd.terminal.find");
        find.Bare();
        find.TextChanged += (_, _) => Search(true);
        find.KeyDown += (_, e) => { if (e.Key == VirtualKey.Escape) { e.Handled = true; Find(false); } };
        bar = Kit.Line(6, ("Auto", Kit.Icon(AppIcon.Search, 12, "TextMuted")), ("*", find), ("Auto", count), ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Find_Close, () => Find(false), 22, 10, "TextMuted")))
            .With(g => { g.Height = 28; g.Padding = new Thickness(8, 0, 4, 0); g.Background = Tokens.Brush("Pill", 0.6); }).Shown(false);
        AutomationProperties.SetLiveSetting(count, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        keys.Named(Texts.Terminal_Input, "fd.terminal.input");
        frame = new Border { Background = Tokens.Brush("Canvas"), Child = Kit.Stack(0, ("Auto", bar), ("*", new Grid { Children = { keys, scroll } })) };
        Content = frame;

        scroll.SizeChanged += (_, _) => Fit();
        scroll.AddHandler(PointerPressedEvent, new PointerEventHandler((_, e) =>
        {
            model.Activate(session.Id);
            selectedAll = false;
            if (!e.GetCurrentPoint(this).Properties.IsRightButtonPressed) DispatcherQueue.TryEnqueue(TakeFocus);
        }), true);
        ContextRequested += (_, e) => { e.Handled = true; Menu().ShowAt(this, new Microsoft.UI.Xaml.Controls.Primitives.FlyoutShowOptions { Position = e.TryGetPosition(this, out var p) ? p : null }); };
        keys.PreviewKeyDown += Pressed;
        keys.CharacterReceived += Typed;
        keys.GotFocus += (_, _) => { model.Activate(session.Id); Draw(); };
        keys.LostFocus += (_, _) => Draw();
        void Look() { Font(); Fit(); Draw(); }
        this.While(() => { session.Changed += Draw; services.Theme.FontsChanged += Look; Tokens.Changed += Repaint; Look(); }, () => { session.Changed -= Draw; services.Theme.FontsChanged -= Look; Tokens.Changed -= Repaint; });
        Font();
    }

    public bool HasKeyboard => keys.FocusState != FocusState.Unfocused;

    public void TakeFocus() => keys.Focus(FocusState.Programmatic);

    /// <summary>The border of a pane among others; null: alone.</summary>
    public void Frame(bool? active)
    {
        frame.BorderThickness = new Thickness(active is null ? 0 : 1);
        frame.BorderBrush = Tokens.Brush("Border", active == true ? 1 : 0.7);
    }

    private void Font()
    {
        text.FontFamily = services.Theme.Terminal;
        text.FontSize = services.Theme.TerminalSize;
        text.Foreground = Tokens.Brush("Text");
        var probe = new TextBlock { Text = "MMMMMMMMMM", FontFamily = text.FontFamily, FontSize = text.FontSize };
        probe.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
        cell = (probe.DesiredSize.Width / 10, Math.Ceiling(probe.DesiredSize.Height));
        text.LineHeight = cell.Height;
        text.LineStackingStrategy = LineStackingStrategy.BlockLineHeight;
    }

    private void Fit()
    {
        if (Rust.TerminalGrid(scroll.ActualWidth, scroll.ActualHeight, cell.Width, cell.Height) is { } grid) _ = model.ResizeAsync(session, grid);
    }

    private void Repaint()
    {
        drawn = [];
        Draw();
    }

    /// <summary>Only the rows that changed are made again.</summary>
    private void Draw()
    {
        var view = session.Screen.View(HasKeyboard);
        var grew = view.lines.Count != lines.Count;
        while (lines.Count > view.lines.Count) { text.Blocks.RemoveAt(lines.Count - 1); lines.RemoveAt(lines.Count - 1); }
        while (lines.Count < view.lines.Count) { var p = new Paragraph(); lines.Add(p); text.Blocks.Add(p); }
        cursor.Shown(false);
        for (var i = 0; i < view.lines.Count; i++)
        {
            var row = view.lines[i];
            if (i >= drawn.Count || !Same(drawn[i], row)) Fill(lines[i], row);
            if (row.cursorStart is { } start) Cursor(i, row.text, (int)start, (int)row.cursorLength);
        }
        drawn = view.lines;
        AutomationProperties.SetName(text, string.Join('\n', view.lines.Select(l => l.text.TrimEnd())).TrimEnd());
        Search(false);
        if (grew && bar.Visibility == Visibility.Collapsed) DispatcherQueue.TryEnqueue(ToEnd);
    }

    /// <summary>A full block with the character under it, where the text before it ends.</summary>
    private void Cursor(int row, string line, int start, int length)
    {
        cursor.Background = Tokens.Brush("Text");
        (under.FontFamily, under.FontSize, under.Foreground) = (text.FontFamily, text.FontSize, Tokens.Brush("Canvas"));
        // Its place is measured: some characters are two cells wide.
        under.Text = line[..start] + "|";
        under.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
        var left = under.DesiredSize.Width - cell.Width;
        under.Text = line.Substring(start, length);
        (cursor.MinWidth, cursor.Height) = (cell.Width, cell.Height);
        Canvas.SetLeft(cursor, text.Padding.Left + left);
        Canvas.SetTop(cursor, text.Padding.Top + row * cell.Height);
        cursor.Shown(true);
    }

    private static bool Same(TerminalRow a, TerminalRow b) => a.text == b.text && a.links.SequenceEqual(b.links);

    private void Fill(Paragraph line, TerminalRow row)
    {
        line.Inlines.Clear();
        var at = 0;
        foreach (var l in row.links)
        {
            if (l.start > at) line.Inlines.Add(new Run { Text = row.text[at..(int)l.start] });
            var link = new Hyperlink { UnderlineStyle = UnderlineStyle.Single, Foreground = Tokens.Brush("Text"), Inlines = { new Run { Text = row.text.Substring((int)l.start, (int)l.length) } } };
            link.Click += (_, _) => Open(l.url);
            line.Inlines.Add(link);
            at = (int)(l.start + l.length);
        }
        if (at < row.text.Length) line.Inlines.Add(new Run { Text = row.text[at..] });
    }

    private void Open(string url)
    {
        if (Rust.TerminalLinkOpensInApp(url, services.Prefs.Text(TerminalsModel.LinksKey), Rows.CtrlHeld)) services.Conversation.OpenInBrowser(url);
        else services.OpenLink(url);
    }

    private void ToEnd() => scroll.ChangeView(null, scroll.ScrollableHeight, null, true);

    // The search

    private void Find(bool open)
    {
        bar.Shown(open);
        if (open) { find.Focus(FocusState.Programmatic); return; }
        find.Text = "";
        TakeFocus();
    }

    private void Search(bool jump)
    {
        marks.Children.Clear();
        void Mark(int row, Microsoft.UI.Xaml.Media.Brush fill)
        {
            var box = new Border { Background = fill, Width = Math.Max(0, scroll.ActualWidth), Height = cell.Height };
            Canvas.SetTop(box, text.Padding.Top + row * cell.Height);
            marks.Children.Add(box);
        }
        var needle = find.Text.Trim();
        var (rows, first) = (0, -1);
        for (var i = 0; i < drawn.Count; i++)
        {
            if (selectedAll) Mark(i, Tokens.Brush("Selection"));
            if (needle.Length > 0 && drawn[i].text.Contains(needle, StringComparison.CurrentCultureIgnoreCase))
            {
                rows++;
                if (first < 0) first = i;
                Mark(i, new Microsoft.UI.Xaml.Media.SolidColorBrush(Windows.UI.Color.FromArgb(56, 255, 214, 10)));
            }
        }
        count.Text = needle.Length == 0 ? "" : rows == 0 ? Texts.Terminal_NoResults : Texts.Terminal_Matches.Fill(("n", rows));
        if (jump && first >= 0) scroll.ChangeView(null, Math.Max(0, first * cell.Height - scroll.ActualHeight / 2), null, false);
    }

    // The keys

    private static bool Held(VirtualKey key) => ChatViews.RowSurface.Down(key);

    /// <summary>The commands of the app were taken before; the rest is for the program.</summary>
    private void Pressed(object sender, KeyRoutedEventArgs e)
    {
        if (e.Handled) return;
        bool ctrl = Held(VirtualKey.Control), shift = Held(VirtualKey.Shift), alt = Held(VirtualKey.Menu);
        // The clipboard, as in the terminal of Windows: Ctrl+C alone is the interruption.
        if (ctrl && shift && !alt && e.Key == VirtualKey.C) { Copy(); e.Handled = true; return; }
        if (ctrl && shift && !alt && e.Key == VirtualKey.V) { _ = PasteAsync(); e.Handled = true; return; }
        if (ctrl && shift && !alt && e.Key == VirtualKey.F) { Find(true); e.Handled = true; return; }
        var key = e.Key switch
        {
            VirtualKey.Enter => TerminalKey.Return, VirtualKey.Back => TerminalKey.Delete, VirtualKey.Tab => TerminalKey.Tab, VirtualKey.Escape => TerminalKey.Escape,
            VirtualKey.Up => TerminalKey.Up, VirtualKey.Down => TerminalKey.Down, VirtualKey.Right => TerminalKey.Right, VirtualKey.Left => TerminalKey.Left, _ => TerminalKey.Other,
        };
        var letter = e.Key is >= VirtualKey.A and <= VirtualKey.Z ? ((char)e.Key).ToString() : "";
        // What types a character comes as one, with the layout and the dead keys applied. AltGr is Ctrl and Alt together.
        if (key == TerminalKey.Other && !(ctrl && !alt && !shift && letter.Length > 0)) return;
        if (Rust.TerminalKeyInput(key, letter, false, ctrl) is not { } input) return;
        e.Handled = true;
        Send(input);
    }

    private void Typed(UIElement sender, CharacterReceivedRoutedEventArgs e)
    {
        e.Handled = true;
        // Control characters came as keys.
        if (!char.IsControl(e.Character)) Send(e.Character.ToString());
    }

    private void Send(string input)
    {
        if (selectedAll) { selectedAll = false; Search(false); }
        session.Write(input);
    }

    private MenuFlyout Menu()
    {
        var rows = session.Screen.Lines() ?? [];
        var chat = Rust.TerminalChatText(rows);
        var menu = new MenuFlyout
        {
            Items =
            {
                TerminalSurface.Item(Texts.Terminal_Copy, Copy), TerminalSurface.Item(Texts.Terminal_Paste, () => _ = PasteAsync()), TerminalSurface.Item(Texts.Terminal_SelectAll, () => { model.Activate(session.Id); selectedAll = true; Search(false); }),
                TerminalSurface.Item(Texts.Terminal_Jump, ToEnd), new MenuFlyoutSeparator(), TerminalSurface.Item(Texts.Terminal_AddToChat, () => services.Conversation.Composer?.Append(chat ?? ""), chat is not null && services.Conversation.Composer is not null),
                TerminalSurface.Item(Texts.Terminal_Find, () => { model.Activate(session.Id); Find(true); }), new MenuFlyoutSeparator(), TerminalSurface.Item(Texts.Terminal_Clear, () => { selectedAll = false; _ = model.ClearAsync(session); }),
            },
        };
        more(menu);
        return menu;
    }

    /// <summary>What is selected, else the whole screen without its blanks.</summary>
    private void Copy()
    {
        var words = text.SelectedText;
        services.Copy(words.Length > 0 && !selectedAll ? words.Replace("\r\n", "\n").Replace('\r', '\n') : Rust.TerminalCopyText(session.Screen.Lines() ?? []), "");
    }

    private async Task PasteAsync()
    {
        var data = Clipboard.GetContent();
        if (!data.Contains(StandardDataFormats.Text)) return;
        try { Send((await data.GetTextAsync()).Replace("\r\n", "\r").Replace('\n', '\r')); }
        catch (System.Runtime.InteropServices.COMException) { }
        TakeFocus();
    }

    /// <summary>
    /// What has the keyboard: a control without any key of its own, under the text, that gets the characters as the
    /// layout makes them.
    /// </summary>
    private sealed partial class Catcher : ContentControl
    {
        public Catcher()
        {
            IsTabStop = true;
            UseSystemFocusVisuals = false;
            HorizontalAlignment = HorizontalAlignment.Stretch;
            VerticalAlignment = VerticalAlignment.Stretch;
            HorizontalContentAlignment = HorizontalAlignment.Stretch;
            VerticalContentAlignment = VerticalAlignment.Stretch;
            // Without a content it has no size for a screen reader.
            Content = new Border { Background = Tokens.Clear };
        }

        protected override Microsoft.UI.Xaml.Automation.Peers.AutomationPeer OnCreateAutomationPeer() => new Peer(this);

        private sealed partial class Peer(Catcher owner) : Microsoft.UI.Xaml.Automation.Peers.FrameworkElementAutomationPeer(owner)
        {
            protected override Microsoft.UI.Xaml.Automation.Peers.AutomationControlType GetAutomationControlTypeCore() => Microsoft.UI.Xaml.Automation.Peers.AutomationControlType.Document;
            protected override bool IsKeyboardFocusableCore() => true;
        }
    }
}
