using Fondation.App.Controls;
using Fondation.App.Git;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;
using Windows.System;

namespace Fondation.App.GitViews;

/// <summary>The tab Guide: a tour of the change in stops, written by an agent (PullRequestGuideTab).</summary>
internal sealed partial class PullGuideView : UserControl, IPullTab
{
    /// <summary>An excerpt is cut after this many lines.</summary>
    private const int MostRows = 60;
    private const uint Amber = 0xF59E0B;

    private readonly AppServices services;
    private readonly PullPage page;
    private readonly PullGuide guide;
    private readonly Part part;

    public PullGuideView(AppServices services, PullPage page)
    {
        (this.services, this.page, guide) = (services, page, page.Guide);
        IsTabStop = true;
        UseSystemFocusVisuals = false;
        part = new Part(() => (guide.State, guide.Stop, page.Code.Diff, page.Code.Error, page.Code.Loading, page.IsOpen), Build);
        Content = part;
        Loaded += (_, _) => _ = guide.OpenAsync();
        Unloaded += (_, _) => guide.Close();
        // J and K go through the tour, but in a field.
        PreviewKeyDown += (_, e) =>
        {
            var by = e.Key switch { VirtualKey.J => 1, VirtualKey.K => -1, _ => 0 };
            if (by == 0 || e.OriginalSource is TextBox || guide.Stops.Count == 0 || ChatViews.RowSurface.Down(VirtualKey.Control) || ChatViews.RowSurface.Down(VirtualKey.Menu)) return;
            guide.Go(guide.Stop + by);
            Focus(FocusState.Programmatic);
            e.Handled = true;
        };
    }

    public void Draw() => part.Refresh();

    private UIElement Build()
    {
        var s = guide.State;
        if (s.guide is not null) return Tour();
        if (s.pending) return new Border { MinHeight = 192, Child = ForgeKit.Ring() };
        return Empty(s);
    }

    private NamedGroup Empty(ReviewGuideState s)
    {
        var failed = guide.Failure.Length > 0;
        var title = s.running ? Texts.Guide_Writing : failed ? Texts.Guide_Failed : Texts.Guide_None;
        var message = s.running ? s.error ?? Texts.Guide_WritingText : failed ? Texts.Guide_FailedText : s.error ?? Texts.Guide_NoneText;
        var column = Kit.Column(8, Kit.Text(title, 14, "AuFg", FontWeights.Medium).Heading(2), Kit.Text(message, 12, "AuMuted", wrap: true).With(t => { t.MaxWidth = 448; t.TextAlignment = TextAlignment.Center; }),
            s.canWrite || s.running ? Write(failed ? Texts.Pull_TryAgain : Texts.Pull_WriteGuide).Pad(0, 4, 0, 0) : null, failed ? Technical(guide.Failure) : null);
        foreach (var c in column.Children.Cast<FrameworkElement>()) c.HorizontalAlignment = HorizontalAlignment.Center;
        column.VerticalAlignment = VerticalAlignment.Center;
        column.Padding = new Thickness(16, 40, 16, 40);
        return new NamedGroup(column).Named(title, "fd.guide.empty");
    }

    private SoftButton Write(string title)
    {
        var running = guide.State.running;
        var words = running ? Texts.Guide_Reading : title;
        var b = ForgeKit.Chrome(words, () => _ = guide.WriteAsync(), AppIcon.NumberList).Id("fd.guide.write");
        if (running) b.Content = Kit.Row(6, ForgeKit.Ring(12), Kit.Text(words, 12, "AuFg", FontWeights.Medium));
        b.IsEnabled = !running;
        return b;
    }

    /// <summary>The raw words of a failure, behind a button.</summary>
    private static StackPanel Technical(string detail)
    {
        var box = Kit.Box(Kit.Text(detail, 11, "AuMuted", wrap: true, mono: true).With(t => t.IsTextSelectionEnabled = true), "AuControl", "AuControlBorder", 8, new Thickness(10)).With(b => b.MaxWidth = 512).Shown(false);
        var button = SoftButton.Ghost(Texts.Guide_Technical, () => box.Shown(box.Visibility == Visibility.Collapsed), text: "AuMuted");
        button.HorizontalAlignment = HorizontalAlignment.Left;
        return Kit.Column(6, button, box);
    }

    private Border? Banner()
    {
        var s = guide.State;
        var failure = guide.Failure;
        if (!s.running && !s.stale && failure.Length == 0) return null;
        var ink = s.running ? Tokens.Brush("AuBlue") : Tokens.Fixed(Amber);
        var words = s.running ? Texts.Guide_Rewriting : failure.Length > 0 ? Texts.Guide_RewriteFailed : Texts.Guide_Stale;
        var line = Kit.Line(10, ("Auto", (UIElement)(s.running ? ForgeKit.Ring(14) : ForgeKit.Mark(AppIcon.Warning, 14, ink))), ("*", Kit.Column(6, Kit.Text(words, 13, "AuFg", wrap: true), failure.Length > 0 ? Technical(failure) : null)),
            ("Auto", !s.running && s.canWrite ? Write(Texts.Guide_Rewrite) : null));
        return Tinted(line, s.running ? 0x2D61E8u : Amber);
    }

    private static Border Tinted(UIElement content, uint rgb) => new()
    {
        CornerRadius = new CornerRadius(10), Padding = new Thickness(12), Child = content, Background = Tokens.Fixed(rgb, 0.08), BorderBrush = Tokens.Fixed(rgb, 0.3), BorderThickness = new Thickness(1),
    };

    // The tour

    private ScrollViewer Tour()
    {
        var right = Kit.Column(16, Banner(), page.Code.Error.Length > 0 ? ForgeKit.Small(Texts.Guide_NoDiff.Fill(("error", page.Code.Error)), wrap: true) : null, guide.Stops.Count == 0 ? Kit.Text(Texts.Guide_NoFiles, 13, "AuMuted") : Stop(guide.Stop));
        return new ScrollViewer { IsTabStop = false, Content = Kit.Line(24, ("256", List()), ("*", right)).With(g => { g.Padding = new Thickness(16); g.MaxWidth = 1600; }) }.Id("fd.guide");
    }

    private NamedGroup List()
    {
        var rows = Kit.Column(2);
        for (var i = 0; i < guide.Stops.Count; i++)
        {
            var (n, stop, on) = (i, guide.Stops[i], i == guide.Stop);
            var seen = guide.IsSeen(i) && !on;
            var mark = new Border
            {
                Width = 20, Height = 20, CornerRadius = new CornerRadius(10), BorderBrush = Tokens.Brush("AuControlBorder"), BorderThickness = new Thickness(1), VerticalAlignment = VerticalAlignment.Top,
                Child = seen ? Kit.Icon(AppIcon.Check, 10, "AuMuted").Named(Texts.Guide_StopRead.Fill(("number", i + 1))) : Kit.Text($"{i + 1}", 11, "AuFg", FontWeights.Medium).Digits().With(t => t.HorizontalAlignment = HorizontalAlignment.Center),
            };
            var look = stop.attention is null ? null : new Border { CornerRadius = new CornerRadius(8), Padding = new Thickness(5, 1, 5, 1), Background = Tokens.Fixed(Amber, 0.15), Child = Kit.Text(Texts.Guide_LookClosely, 11, weight: FontWeights.Medium).Ink(Tokens.Fixed(Tokens.Dark ? Amber : 0xB45309)) };
            var b = SoftButton.OfRow(Kit.Line(8, ("Auto", mark), ("*", Kit.Column(2, Kit.Text(stop.title, 13, "AuFg", wrap: true), Kit.Row(6, look, ForgeKit.Small(stop.subline))))).With(g => g.Padding = new Thickness(8, 6, 8, 6)), () => guide.Go(n), 32, 6);
            rows.Children.Add(b.Colors(on ? "FgActiveTab" : null, "AuFgHover").Named(Texts.Guide_StopLabel.Fill(("number", i + 1), ("title", stop.title)), $"fd.guide.stop.{i + 1}").State(on ? "selected" : ""));
        }
        return new NamedGroup(Kit.Column(16, ForgeKit.Small(Texts.Guide_Read.Fill(("seen", guide.SeenCount), ("total", guide.Stops.Count))).Digits(), rows)).Named(Texts.Guide_Tour, "fd.guide.list");
    }

    private StackPanel Stop(int index)
    {
        var stop = guide.Stops[index];
        var last = index == guide.Stops.Count - 1;
        SoftButton Step(AppIcon icon, string tip, int by, bool enabled) => SoftButton.OfIcon(icon, tip, () => guide.Go(guide.Stop + by), 24, 12, "AuFg").Colors("AuControl", "AuFgHover", "AuControlBorder").With(b => { b.IsEnabled = enabled; b.Opacity = enabled ? 1 : 0.5; });
        var head = Kit.Line(8, ("*", ForgeKit.Small(Texts.Guide_StopOf.Fill(("number", index + 1), ("total", guide.Stops.Count))).Digits()), ("Auto", Step(AppIcon.Previous, Texts.Guide_Previous, -1, index > 0).Id("fd.guide.previous")),
            ("Auto", Step(AppIcon.Next, Texts.Guide_NextStop, 1, !last).Id("fd.guide.next")), ("Auto", new KeyCaps(["J"]).Decorative()), ("Auto", new KeyCaps(["K"]).Decorative()));
        var title = Kit.Column(8, Kit.Text(stop.title, 18, "AuFg", FontWeights.SemiBold, wrap: true).Heading(2).Id("fd.guide.title"), stop.summary.Trim().Length > 0 ? ForgeKit.Text(services, stop.summary) : null).With(c => { c.MaxWidth = 960; c.HorizontalAlignment = HorizontalAlignment.Left; });
        var attention = stop.attention is not { } a ? null : Tinted(Kit.Line(10, ("Auto", ForgeKit.Mark(AppIcon.Eye, 15, Tokens.Fixed(Amber)).With(i => i.VerticalAlignment = VerticalAlignment.Top)), ("*", Kit.Column(4, Kit.Text(a.label, 13, "AuFg", FontWeights.Medium), ForgeKit.Text(services, a.note)))), Amber);
        var rows = page.Code.Diff is { } diff ? Rust.ReviewGuideRows(stop, diff.Document()) : null;
        var excerpts = stop.excerpts.Count == 0 ? null : Kit.Column(16, [.. stop.excerpts.Select((e, i) => Excerpt(stop, index, e, rows?[i] ?? []))]);
        var notes = stop.notes.Count == 0 ? null : Kit.Column(12, [Kit.Text(Texts.Guide_Notes, 12, "AuMuted", FontWeights.Medium).Heading(3), .. stop.notes.Select(n => Kit.Line(10, ("Auto", Marker(n.marker, 22).With(m => m.VerticalAlignment = VerticalAlignment.Top)),
            ("*", Kit.Column(4, Kit.Text(n.title, 13, "AuFg", FontWeights.Medium, wrap: true), Kit.Text($"{n.path[(n.path.LastIndexOf('/') + 1)..]}:{n.line}", 11, "AuMuted", mono: true), ForgeKit.Text(services, n.body)))))]);
        void Ask(string question) => page.AskAboutStop(index + 1, stop.title, question);
        var questions = stop.questions.Count == 0 ? null : Kit.Column(6, [Kit.Text(Texts.Guide_Questions, 12, "AuMuted", FontWeights.Medium).Heading(3), .. stop.questions.Select(q => SoftButton.OfRow(ForgeKit.Text(services, q).Pad(6, 4, 6, 4), () => Ask(q), 24, 6).Tip(Texts.Guide_Ask).Named(q))]);
        var free = SoftButton.Ghost(Texts.Guide_AskStop, () => Ask(""), AppIcon.AskAgent, text: "AuMuted").Id("fd.guide.ask");
        free.HorizontalAlignment = HorizontalAlignment.Left;
        SoftButton? go = null;
        if (!last) go = Dark(Texts.Guide_Next.Fill(("title", guide.Stops[index + 1].title)), AppIcon.GoForward, () => guide.Go(index + 1), true);
        else if (page.IsOpen) go = Dark(Texts.Guide_Finish, AppIcon.Check, page.FinishReview, false);
        var foot = go is null ? null : Kit.Column(16, Kit.Rule("AuHairline"), go.With(b => b.HorizontalAlignment = HorizontalAlignment.Right).Id("fd.guide.go"));
        return Kit.Column(20, head, title, attention, excerpts, notes, Others(stop), questions, free, foot);
    }

    private static SoftButton Dark(string title, AppIcon icon, Action click, bool after)
    {
        var mark = Kit.Icon(icon, 13, "Canvas");
        var words = Kit.Text(title, 13, "Canvas", FontWeights.Medium);
        return new SoftButton { MinHeight = 30, CornerRadius = new CornerRadius(8), Padding = new Thickness(12, 0, 12, 0), Content = after ? Kit.Row(6, words, mark) : Kit.Row(6, mark, words) }.Colors("AuFg", "AuFgHover").Does(click).Named(title);
    }

    private static Border Marker(string text, double size) => new()
    {
        MinWidth = size, Height = size, CornerRadius = new CornerRadius(size > 20 ? 6 : 4), Background = Tokens.Brush("AuBlue", 0.16), Padding = new Thickness(3, 0, 3, 0), VerticalAlignment = VerticalAlignment.Center,
        Child = Kit.Text(text, size > 20 ? 11 : 10, "AuFg", FontWeights.SemiBold).With(t => t.HorizontalAlignment = HorizontalAlignment.Center),
    };

    private FrameworkElement? Others(ReviewGuideStop stop)
    {
        var shown = stop.excerpts.Select(e => e.path).ToHashSet();
        var others = stop.files.Where(f => !shown.Contains(f.path)).ToList();
        if (others.Count == 0) return null;
        var sizes = page.Code.Diff?.Files().DistinctBy(f => f.path).ToDictionary(f => f.path) ?? [];
        var rows = Kit.Column(0);
        foreach (var f in others)
        {
            if (rows.Children.Count > 0) rows.Children.Add(Kit.Rule("AuHairline"));
            rows.Children.Add(SoftButton.OfRow(Kit.Line(8, ("Auto", Kit.Icon(AppIcon.File, 13, "AuMuted")), ("Auto", PullPageView.PathText(f.path, 12)), ("*", ForgeKit.Small(f.note ?? "")),
                ("Auto", sizes.TryGetValue(f.path, out var s) ? ForgeKit.Lines(s.added, s.removed) : null)).With(g => g.Padding = new Thickness(12, 8, 12, 8)), () => page.Code.ShowFile(f.path), 32, 0).Named(f.path));
        }
        return Kit.Column(6, Kit.Text(stop.excerpts.Count == 0 ? Texts.Guide_Files : Texts.Guide_AlsoFiles, 12, "AuMuted", FontWeights.Medium).Heading(3), Kit.Box(rows, border: "AuHairline"));
    }

    private StackPanel Excerpt(ReviewGuideStop stop, int index, ReviewGuideExcerpt e, IReadOnlyList<ReviewGuideRow> rows)
    {
        void Open() => page.Code.ShowFile(e.path);
        var head = SoftButton.OfRow(Kit.Line(8, ("*", PullPageView.PathText(e.path, 12, "AuMuted")), ("Auto", Kit.Text($"{e.start}\u2013{e.end}", 11, "AuMuted").Digits()), ("Auto", Kit.Icon(AppIcon.UpRight, 11, "AuMuted"))).With(g => g.Padding = new Thickness(12, 0, 12, 0)), Open, 32, 0)
            .Named(Texts.Guide_OpenAt.Fill(("path", e.path), ("line", e.start)));
        (string, object?)[] values = [("path", e.path), ("start", e.start), ("end", e.end)];
        FrameworkElement body = rows.Count > 0 ? Rows(e, rows)
            : page.Code.Diff is null && page.Code.Error.Length == 0 ? ForgeKit.Small(Texts.Guide_LoadingFile.Fill(("path", e.path))).Pad(12, 12, 12, 12)
            : Kit.Line(8, ("*", ForgeKit.Small(Texts.Guide_NotInDiff.Fill(values), wrap: true)), ("Auto", ForgeKit.Chrome(Texts.Guide_OpenInCode, Open))).With(g => g.Padding = new Thickness(12));
        var ask = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
        void Closed() => ask.Content = SoftButton.Ghost(Texts.Guide_Ask, Asking, AppIcon.AskAgent, 11.5, "AuMuted").With(b => b.HorizontalAlignment = HorizontalAlignment.Left);
        void Asking()
        {
            var box = Fields.Text("", Texts.Guide_AskPlaceholder, double.NaN);
            void Send() { if (box.Text.Trim() is { Length: > 0 } q) { Closed(); page.AskAboutStop(index + 1, stop.title, Texts.Guide_AskAbout.Fill([.. values, ("question", q)])); } }
            var send = SoftButton.Action(Texts.Guide_Ask, Send, true);
            send.IsEnabled = false;
            box.TextChanged += (_, _) => send.IsEnabled = box.Text.Trim().Length > 0;
            box.KeyDown += (_, k) => { if (k.Key == VirtualKey.Enter) { Send(); k.Handled = true; } };
            box.Loaded += (_, _) => box.Focus(FocusState.Programmatic);
            ask.Content = Kit.Line(6, ("*", box), ("Auto", SoftButton.Action(Texts.Setting_Cancel, Closed)), ("Auto", send));
        }
        Closed();
        return Kit.Column(8, e.caption.Trim().Length > 0 ? ForgeKit.Text(services, e.caption) : null, Kit.Box(Kit.Column(0, head, Kit.Rule("AuHairline"), body), "AuCard", "AuHairline"), ask);
    }

    private static StackPanel Rows(ReviewGuideExcerpt e, IReadOnlyList<ReviewGuideRow> rows)
    {
        var markers = e.markers.ToDictionary(m => m.line, m => m.markers);
        TextBlock Word(string text, string brush = "AuMuted") => Kit.Text(text, 12, brush, mono: true);
        var column = Kit.Column(0);
        foreach (var r in rows.Take(MostRows))
        {
            var here = (e.side == "new" ? r.newLine : r.oldLine) is { } n && markers.TryGetValue(n, out var m) ? m : [];
            var line = Kit.Line(0, ("36", Word($"{r.oldLine}").With(t => t.TextAlignment = TextAlignment.Right)), ("36", Word($"{r.newLine}").With(t => t.TextAlignment = TextAlignment.Right)), ("18", Word(Rust.DiffSign(r.kind)).With(t => t.TextAlignment = TextAlignment.Center)),
                ("*", Word(r.text.Replace("\t", "    "), "AuFg")), ("Auto", here.Count == 0 ? null : Kit.Row(6, [.. here.Select(x => Marker(x, 16))]).Pad(8, 0, 6, 0)));
            line.MinHeight = 20;
            if (r.kind != DiffLineType.Context) line.Background = DiffInk.Tint(r.kind == DiffLineType.Added, 0.12);
            column.Children.Add(line);
        }
        if (rows.Count > MostRows) column.Children.Add(Kit.Text(Texts.Guide_Showing.Fill(("max", MostRows), ("count", rows.Count)), 11, "AuMuted").Pad(12, 4, 12, 4));
        return column.Pad(0, 4, 0, 4);
    }
}
