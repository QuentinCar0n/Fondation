using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Pages;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace Fondation.App.Conversation;

/// <summary>
/// The conversation: the timeline over the whole height, and over its end what stands above the composer and
/// the composer, in the same column. The page of a new chat takes the place of the timeline. The areas fill
/// the places of <see cref="Slot"/>.
/// </summary>
internal sealed partial class ConversationView : UserControl
{
    private readonly AppServices services;
    private readonly TimelineView timeline;
    private readonly StackPanel bottom;
    private readonly Border fade;
    private readonly FrameworkElement fresh;
    private readonly Grid over, top;
    private readonly Minimap minimap;
    private readonly SoftButton toEnd;

    public ConversationView(AppServices services)
    {
        this.services = services;
        IsTabStop = false;
        var (shell, registry, c) = (services.Shell, services.Registry, services.Conversation);
        timeline = new TimelineView(services, shell.Thread);
        fresh = registry.IsFilled(Slot.NewChat) ? new Grid().Fill(registry.Make(Slot.NewChat)) : new NewChatPage();
        top = new Grid { VerticalAlignment = VerticalAlignment.Top, Children = { new FindBar(services) } }.Fill(registry.Make(Slot.ThreadTop));
        over = new Grid { Children = { new ProviderBanner(services) } }.Fill(registry.Make(Slot.ThreadOverlay));
        minimap = new Minimap(services, timeline) { HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(26, 0, 0, 0), Width = 380 };
        toEnd = ScrollToEnd();
        fade = new Border { Height = 34, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, -34, 0, 0), IsHitTestVisible = false };
        bottom = Kit.Column(6, [new SelectionBar(services), new ReadAloudBar(services), new GoalBanner(services), new MissingFolderCard(services), .. registry.Make(Slot.AboveComposer), registry.Make(Slot.Composer).LastOrDefault()]);
        bottom.VerticalAlignment = VerticalAlignment.Bottom;
        bottom.HorizontalAlignment = HorizontalAlignment.Left;
        bottom.Padding = new Thickness(0, 0, 0, 20);
        // Behind the composer the rows fade into the page, and nothing shows under it.
        var ground = new Grid { VerticalAlignment = VerticalAlignment.Bottom, HorizontalAlignment = HorizontalAlignment.Stretch, Children = { new Border { Background = Tokens.Brush("Canvas", 0.9) }, fade }, IsHitTestVisible = false };
        Content = new Grid { Children = { timeline, fresh, ground, minimap, bottom, toEnd, over, top } };

        bottom.SizeChanged += (_, _) =>
        {
            ground.Height = Math.Max(0, bottom.ActualHeight - 20);
            Inset();
        };
        SizeChanged += (_, _) => Lay();
        services.Prefs.Changed += key => { if (key == ColumnWidths.Key) services.Post(Lay); };
        c.Changed += () => { if (shown != c.DetailsShown) Lay(); };
        timeline.AwayChanged += () => { Show(toEnd, timeline.Away && shell.HasThread); c.Away = timeline.Away; };
        shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ShellViewModel.HasThread)) Swap(); };
        void Swap()
        {
            var before = ComposerTop(!shell.HasThread);
            foreach (var e in new UIElement[] { timeline, over, top, minimap, ground }) e.Shown(shell.HasThread);
            fresh.Shown(!shell.HasThread);
            toEnd.Shown(timeline.Away && shell.HasThread);
            if (shell.HasThread) Motion.FadeIn(timeline);
            // After the composer that takes over has shown itself, and before the next frame.
            if (before is { } y && !Motion.Reduced) DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.High, () => Travel(y));
        }
        void Paint()
        {
            var ink = Tokens.Color("Canvas");
            fade.Background = new LinearGradientBrush
            {
                StartPoint = new(0, 0), EndPoint = new(0, 1),
                GradientStops = { new() { Offset = 0, Color = Windows.UI.Color.FromArgb(0, ink.R, ink.G, ink.B) }, new() { Offset = 1, Color = Windows.UI.Color.FromArgb(230, ink.R, ink.G, ink.B) } },
            };
        }
        this.While(() => { Tokens.Changed += Paint; Paint(); }, () => Tokens.Changed -= Paint);
        Swap();
    }

    private bool shown;

    /// <summary>The composer of the home, or the one of a thread.</summary>
    private Composer.ComposerView? ComposerOf(bool thread)
    {
        return Find(thread ? bottom : fresh);
        static Composer.ComposerView? Find(DependencyObject at)
        {
            if (at is Composer.ComposerView found) return found;
            for (var i = 0; i < VisualTreeHelper.GetChildrenCount(at); i++) if (Find(VisualTreeHelper.GetChild(at, i)) is { } inside) return inside;
            return null;
        }
    }

    private double? ComposerTop(bool thread) => IsLoaded && ComposerOf(thread) is { ActualHeight: > 0 } c ? c.TransformToVisual(this).TransformPoint(default).Y : null;

    /// <summary>One composer for the eyes: the one that takes over leaves from the place of the other (ComposerTravel).</summary>
    private void Travel(double from)
    {
        var thread = services.Shell.HasThread;
        UpdateLayout();
        if (ComposerOf(thread) is not { } composer) return;
        composer.RenderTransform = null;
        if (ComposerTop(thread) is not { } to || Math.Abs(from - to) < 1) return;
        var place = new TranslateTransform { Y = from - to };
        composer.RenderTransform = place;
        Motion.To(place, "Y", 0, Motion.Travel, from - to);
    }

    private void Lay()
    {
        if (ActualWidth < 1) return;
        shown = services.Conversation.DetailsShown;
        var (left, width) = ColumnWidths.Of(ActualWidth, services.Prefs.Text(ColumnWidths.Key), shown);
        timeline.ColumnLeft = left;
        timeline.ColumnWidth = width;
        bottom.Margin = new Thickness(left, 0, 0, 0);
        bottom.Width = width;
        fresh.MaxWidth = width;
        minimap.Fits = left >= 48;
        // In the middle of the column, not of the window.
        toEnd.Margin = new Thickness(2 * left + width - ActualWidth, 0, 0, bottom.ActualHeight + 12);
        Inset();
    }

    private void Inset()
    {
        timeline.BottomInset = bottom.ActualHeight;
        minimap.BottomInset = bottom.ActualHeight;
        toEnd.Margin = toEnd.Margin with { Bottom = bottom.ActualHeight + 12 };
    }

    /// <summary>The pill over the end of the thread, while the reader is above it.</summary>
    private SoftButton ScrollToEnd()
    {
        var pill = new SoftButton
        {
            Height = 24, CornerRadius = new CornerRadius(12), Padding = new Thickness(10, 0, 10, 0), Background = Glass.Brush(), BorderBrush = Tokens.Brush("Fg", 0.1), BorderThickness = new Thickness(1),
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Bottom, Visibility = Visibility.Collapsed,
            Content = Kit.Row(5, Kit.Icon(AppIcon.Down, 11, "Fg"), Kit.Text(Texts.Timeline_ScrollToEnd, 12, "Fg", FontWeights.Medium)),
        }.Named(Texts.Timeline_ScrollToEnd, "fd.thread.toEnd").Does(() => timeline.GoToEnd(true));
        Motion.Shadow(pill, 12);
        return pill;
    }

    private static void Show(SoftButton pill, bool on)
    {
        pill.Shown(on);
        if (on) Motion.FadeIn(pill);
    }
}

/// <summary>Find in thread, over the timeline.</summary>
internal sealed partial class FindBar : UserControl
{
    public FindBar(AppServices services)
    {
        IsTabStop = false;
        VerticalAlignment = VerticalAlignment.Top;
        var find = services.Conversation.Find;
        var box = new TextBox
        {
            PlaceholderText = Texts.Find_Placeholder, BorderThickness = new Thickness(0), Background = Tokens.Clear, FontSize = 13, MinHeight = 0, Height = 28, TextWrapping = TextWrapping.Wrap, Padding = new Thickness(0, 4, 0, 0),
        }.Named(Texts.Find_Placeholder, "fd.find.field");
        box.Resources["TextControlBackgroundFocused"] = Tokens.Clear;
        box.Resources["TextControlBackgroundPointerOver"] = Tokens.Clear;
        box.Resources["TextControlBorderThemeThicknessFocused"] = new Thickness(0);
        var counter = Kit.Text(find.Counter, 12, "TextMuted").Digits().Id("fd.find.counter");
        AutomationProperties.SetLiveSetting(counter, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        SoftButton Button(AppIcon icon, string words, Action run) => SoftButton.OfIcon(icon, words, run, 24, 12, "TextMuted");
        Content = Kit.Box(Kit.Line(8, ("Auto", Kit.Icon(AppIcon.Search, 14, "TextMuted")), ("*", box), ("Auto", counter), ("Auto", Button(AppIcon.Collapse, Texts.Find_Previous, () => find.Next(-1))),
            ("Auto", Button(AppIcon.Expand, Texts.Find_Next, () => find.Next())), ("Auto", Button(AppIcon.Close, Texts.Find_Close, find.Close))), "CardBg", "CardBorder", 8, new Thickness(12, 0, 6, 0))
            .With(b => { b.Height = 34; b.Margin = new Thickness(48, 6, 48, 0); });
        box.TextChanged += (_, _) => { if (box.Text != find.Query) find.Search(box.Text); };
        box.KeyDown += (_, e) =>
        {
            if (e.Key is not (VirtualKey.Enter or VirtualKey.Escape)) return;
            e.Handled = true;
            if (e.Key == VirtualKey.Escape) find.Close();
            else find.Next(Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down) ? -1 : 1);
        };
        find.PropertyChanged += (_, _) =>
        {
            counter.Text = find.Counter;
            if (!find.Open) box.Text = "";
            this.Shown(find.Open);
        };
        find.Focus += () => DispatcherQueue.TryEnqueue(() => { box.Focus(FocusState.Programmatic); box.SelectAll(); });
        services.Shell.Thread.Updated += find.Refresh;
        services.Shell.ThreadChanged += (_, _) => { if (find.Open) find.Close(); };
        this.Shown(find.Open);
    }
}

/// <summary>What can be done with the selected text: Cite, Ask in side chat, Read from here. In the advanced interface.</summary>
internal sealed partial class SelectionBar : UserControl
{
    private const int MostToCite = 4000;

    public SelectionBar(AppServices services)
    {
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Center;
        var c = services.Conversation;
        SoftButton Button(AppIcon icon, string title, string tip, Action run) => new SoftButton
        {
            Padding = new Thickness(9, 5, 9, 5), Content = Kit.Row(5, Kit.Icon(icon, 12, "Fg"), Kit.Text(title, 12.5, "Fg", FontWeights.Medium)),
        }.Tip(tip).Named(title).Does(() => { run(); c.ClearSelection(); });
        void Draw()
        {
            var text = c.Selection;
            var there = text.Length > 0 && services.Shell.HasThread && services.Prefs.Text("fondation.ui.mode") == "advanced" && (c.Composer is not null || c.Reader is not null);
            this.Shown(there);
            if (!there) { Content = null; return; }
            var item = c.SelectionItem;
            var cite = text.Length > MostToCite ? Button(AppIcon.Quote, Texts.Selection_Shorten, Texts.Selection_TooLong, () => { }) : Button(AppIcon.Quote, Texts.Selection_Cite, Texts.Selection_CiteTip, () => c.Composer?.Quote(text, item));
            cite.IsEnabled = text.Length <= MostToCite;
            Content = Kit.Box(Kit.Row(2, c.Composer is null ? null : cite,
                c.Composer is null ? null : Button(AppIcon.SideChat, Texts.Selection_SideChat, Texts.Selection_SideChat, () => c.Composer?.Append("/side " + string.Join('\n', text.Split('\n').Select(l => "> " + l)) + "\n\n")),
                c.Reader is null ? null : Button(AppIcon.Speaker, Texts.Selection_Read, Texts.Selection_Read, () => c.Reader.Read(text))), "CardBg", "CardBorder", 10, new Thickness(3))
                .With(b => Motion.Shadow(b, 12)).Named(Texts.Selection_Actions, "fd.selection.bar");
        }
        c.Changed += Draw;
        Draw();
    }
}

/// <summary>While a text is read aloud (ReadAloudBar.swift).</summary>
internal sealed partial class ReadAloudBar : UserControl
{
    private static readonly double[] Speeds = [0.5, 0.75, 1, 1.25, 1.5, 2];

    public ReadAloudBar(AppServices services)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        this.Shown(false);
        if (services.Conversation.Reader is not { } reader) return;
        var words = Kit.Text("", 12.5, "Text", FontWeights.Medium);
        var speed = new SoftButton { Padding = new Thickness(6, 2, 6, 2), Content = Kit.Text("", 11.5, "TextMuted", mono: true) }.Named(Texts.Read_Speed).Tip(Texts.Read_Speed);
        static string Times(double s) => s.ToString("0.##", System.Globalization.CultureInfo.InvariantCulture) + "x";
        speed.Does(() =>
        {
            var menu = new MenuFlyout();
            foreach (var s in Speeds)
            {
                var item = new RadioMenuFlyoutItem { Text = Times(s), IsChecked = Math.Abs(s - reader.Speed) < 0.01, GroupName = "speed" };
                item.Click += (_, _) => reader.Speed = s;
                menu.Items.Add(item);
            }
            menu.ShowAt(speed);
        });
        var pause = SoftButton.OfIcon(AppIcon.Pause, Texts.Read_Pause, () => { if (reader.Paused) reader.Resume(); else reader.Pause(); }, 24, 13);
        var jump = Rows.Link(Texts.Read_Jump, () =>
        {
            // The last message with this very text.
            if (services.Shell.Thread.Rows.LastOrDefault(r => r.Item?.Text == reader.Current)?.Item is { } item) _ = services.Shell.Thread.JumpAsync(item.Id);
        }, "Link", 11.5);
        Content = Kit.Box(Kit.Line(10, ("Auto", Kit.Icon(AppIcon.Speaker, 13)), ("Auto", words), ("*", jump.With(j => j.HorizontalAlignment = HorizontalAlignment.Left)), ("Auto", speed), ("Auto", pause),
            ("Auto", SoftButton.OfIcon(AppIcon.StopCircle, Texts.Read_Stop, reader.Stop, 24, 13))), "CardBg", "CardBorder", 10, new Thickness(12, 6, 8, 6)).Id("fd.read.bar");
        void Draw()
        {
            this.Shown(reader.Current is not null && services.Shell.HasThread);
            words.Text = reader.Paused ? Texts.Read_Paused : Texts.Read_Reading;
            ((TextBlock)speed.Content).Text = Times(reader.Speed);
            var next = reader.Paused ? Texts.Read_Resume : Texts.Read_Pause;
            pause.Tip(next).Named(next);
            ((RoleIcon)pause.Content).Role = reader.Paused ? AppIcon.Play : AppIcon.Pause;
        }
        reader.Changed += Draw;
        Draw();
    }
}

/// <summary>The goal of the thread, above the composer.</summary>
internal sealed partial class GoalBanner : UserControl
{
    public GoalBanner(AppServices services)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var head = services.Conversation.Head;
        ThreadGoal? drawn = null;
        void Draw()
        {
            if (head.Goal == drawn && Content is not null) return;
            drawn = head.Goal;
            this.Shown(drawn is not null);
            if (drawn is not { } g) return;
            SoftButton Button(string title, bool resume) => new SoftButton
            {
                MinHeight = 24, CornerRadius = new CornerRadius(6), Padding = new Thickness(8, 0, 8, 0), Content = Kit.Text(title, 12, "Fg", FontWeights.Medium),
            }.Colors("Fg06", "Fg08").Named(title).Does(() => _ = head.GoalAsync(resume));
            Content = Kit.Box(new Border
            {
                CornerRadius = new CornerRadius(10), Background = Tokens.Brush("Working", 0.08), BorderBrush = Tokens.Brush("Working", 0.25), BorderThickness = new Thickness(1), Padding = new Thickness(12, 8, 8, 8),
                Child = Kit.Line(8, ("16", Kit.Icon(AppIcon.Target, 13, "Working").With(i => i.VerticalAlignment = VerticalAlignment.Top).Pad(0, 3, 0, 0)),
                    ("*", Kit.Column(2, Kit.Text(g.Title, 13, "TextStrong", FontWeights.Medium), Kit.Text(g.Objective, 12, "FgMuted", wrap: true).With(t => { t.MaxLines = 2; t.TextTrimming = TextTrimming.CharacterEllipsis; }))),
                    ("Auto", Kit.Row(6, g.CanResume ? Button(Texts.Goal_Resume, true) : null, g.CanClear ? Button(Texts.Goal_Clear, false) : null))),
            }, "Canvas", radius: 10).Tip(Texts.Goal_ObjectiveIs.Fill(("objective", g.Objective))).Named(Texts.Goal_Objective, "fd.thread.goal");
        }
        head.Changed += Draw;
        Draw();
    }
}
