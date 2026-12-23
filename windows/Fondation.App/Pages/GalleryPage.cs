#if DEBUG
using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.Pages;

/// <summary>
/// Every shared control in every state, for a look and for the pictures of the tests. Debug builds only:
/// Ctrl+Shift+F12. A new control gets a line here.
/// </summary>
public sealed partial class GalleryPage : UserControl
{
    private static readonly long Day = 86_400_000, Today = 1_800_000_000_000;

    public GalleryPage(AppServices services)
    {
        IsTabStop = false;
        var tabs = new (string Id, string Title, Func<UIElement> Make)[]
        {
            ("colors", "Colors", Colors), ("blocks", "Blocks", Blocks), ("settings", "Settings", () => Settings(services)), ("theme", "Theme", () => Themes(services)),
            ("working", "Working", Working), ("activity", "Activity", Lists), ("data", "Data", Figures),
        };
        var body = new ScrollViewer { HorizontalScrollMode = ScrollMode.Disabled }.Id("fd.gallery.body");
        void Show(string id)
        {
            UIElement made;
            // A control that breaks says so here: UI Automation would swallow it.
            try { made = tabs.First(t => t.Id == id).Make(); }
            catch (Exception e) when (e is not OutOfMemoryException) { services.Log($"gallery {id}: {e}"); made = Kit.Text(e.ToString(), 12, "ToneDanger", wrap: true).Id("fd.gallery.broken"); }
            body.Content = new Grid { Padding = new Thickness(24, 12, 24, 40), Children = { made } };
        }
        Content = Kit.Stack(8, ("Auto", new Segmented([.. tabs.Select(t => (t.Id, t.Title))], "colors", Show, "Gallery", tabs: true).Id("fd.gallery.tabs").Pad(24, 0, 0, 0)), ("*", body));
        Show("colors");
    }

    private static StackPanel Group(string title, params UIElement?[] children) =>
        Kit.Column(10, [Kit.Text(title, 12, "FgMuted", FontWeights.SemiBold).Heading(2), .. children]).Pad(0, 0, 0, 22);

    private static WrapRow Wrap(params UIElement[] children) => new WrapRow(10).Fill(children);

    private static UIElement Colors()
    {
        var grid = new CardGrid(150, 8);
        foreach (var name in TokenTable.Default(true).Keys)
        {
            grid.Children.Add(Kit.Line(6, ("Auto", new Border { Width = 26, Height = 26, CornerRadius = new CornerRadius(5), Background = Tokens.Brush(name), BorderBrush = Tokens.Brush("Hairline"), BorderThickness = new Thickness(1) }),
                ("*", Kit.Text(name, 11, "Text"))));
        }
        var sizes = Kit.Column(4, [.. new[] { 26.0, 20, 17, 15, 14, 13, 12.5, 12, 11, 10 }.Select(s => Kit.Text($"{s} The quick brown fox 0123456789", s))]);
        return Kit.Column(0, Group("Tokens", grid), Group("Type", sizes, Kit.Text("Cascadia Mono 12.5 {}=>", 12.5, mono: true), new Wordmark(28), new Wordmark(14)));
    }

    private static UIElement Blocks() => Kit.Column(0,
        Group("Pill", Wrap([.. Enum.GetValues<Tone>().Select(t => new Pill(t.ToString(), t)), new Pill("With icon", Tone.Success, AppIcon.Check), new Pill("Floating", Tone.Accent, floating: true)])),
        Group("Buttons", Wrap(SoftButton.Action("Default"), SoftButton.Action("Prominent", prominent: true), SoftButton.Action("Delete", destructive: true), SoftButton.Action("Delete", prominent: true, destructive: true),
            SoftButton.Action("Small", height: 24, icon: AppIcon.Add), SoftButton.Action("Large", height: 32, trailing: AppIcon.UpRight), SoftButton.Action("Disabled").With(b => b.IsEnabled = false),
            SoftButton.Action("Disabled", prominent: true).With(b => b.IsEnabled = false), SoftButton.Ghost("Ghost", icon: AppIcon.Reset), SoftButton.Retry(() => { }), SoftButton.OfIcon(AppIcon.Search, "Search"),
            SoftButton.OfIcon(AppIcon.PullRequest, "On", active: true))),
        Group("Capsules", Wrap(new StatusCapsule(StatusCapsule.Kind.Progress, "Desk is reconnecting…", "0:12", ("Retry", () => { })), new StatusCapsule(StatusCapsule.Kind.Failure, "Desk is offline"),
            new StatusCapsule(StatusCapsule.Kind.Success, "Back online"))),
        Group("Errors", new InlineError("Claude is busy", "The provider's servers are overloaded. Try again in a minute.", "{\"type\":\"overloaded_error\"}", () => { }), new InlineError("Could not read the file")),
        Group("Banners", [.. SampleBanners().Select(b => new ShellBanner(b, _ => { }, () => { }))]),
        Group("Notices", Wrap(new NoticeChip("Model changed to Opus"), new NoticeChip("Warning", "The context is almost full. Compact the chat or start a new one.", true))),
        Group("Keys, effort", Wrap(new KeyCaps(["Ctrl", "Shift", "K"]), new KeyCaps(["Enter"]), new EffortBars(1), new EffortBars(3), new EffortBars(5))),
        Group("Files and logos", Wrap([.. new[] { "a.md", "a.rs", "a.swift", "a.ts", "a.tsx", "a.js", "a.json", "a.png", "a.txt", "a.yml", "a.html", "a.sh", "a.svg", "a.csv", ".gitignore", "a.zip", "a.py", "a.go", "a.xyz", "Dockerfile" }
            .Select(f => (UIElement)Kit.Row(4, VectorIcon.OfFile(f), Kit.Text(f, 12))), new VectorIcon(Vectors.OpenAi), new VectorIcon(Vectors.Claude, fill: Tokens.Brush("Claude")), new VectorIcon(Vectors.GitHub), new VectorIcon(Vectors.Android), new VectorIcon(Vectors.VsCode)])),
        Group("Icons", Wrap([.. Enum.GetValues<AppIcon>().Where(i => i != AppIcon.None).Select(i => Kit.Icon(i, 18).Tip(i.ToString()))])),
        Group("Empty", new EmptyState("No changes", "Edit a file, or ask an agent to.", AppIcon.Diff, action: ("Refresh", () => { })), new Border { Width = 420, Child = Glass.Composer(Kit.Text("Frosted surface", 15).Pad(16, 14, 16, 14)) }));

    private static IEnumerable<ThreadBanner> SampleBanners()
    {
        BannerFacts Facts(string kind) => new(Today, "t", kind, "r", null, null, false, "Claude", null, null, null, null, false, null, "", false, [], [], null, false);
        yield return Rust.VersionBanner("Desk", "0.3.0", 3);
        foreach (var f in new[]
        {
            Facts("idle") with { snoozedUntilMs = Today + 5_400_000 }, Facts("idle") with { settledAtMs = Today - 300_000 }, Facts("running") with { stopRequestedMs = Today - 12_000 },
            Facts("paused_usage_limit") with { resetAtMs = Today + 3_600_000, resetText = "at 3:04 PM", accounts = [new("a", "Work")] },
            Facts("failed") with { runMessage = "API Error: 529 the servers are overloaded, and this long explanation goes on for more than two lines so that it has to be folded behind Show more in the banner." },
            Facts("running") with { children = [new("c", "Write the tests", false, true)] },
        }) yield return Rust.ThreadBanners(f)[0];
    }

    private static UIElement Settings(AppServices services)
    {
        IReadOnlyList<PickerOption> long_ = [new("a", "Every message"), new("b", "Only when I am mentioned"), new("c", "Never at all")];
        return Kit.Column(0,
            Fields.ScopeBar("", [("p", "web-shop")], "This PC", _ => { }),
            new SettingsSection("A section", "Its subtitle, in one or two lines.", AppIcon.Settings, SoftButton.Action("Edit", height: 24))
            {
                new SettingsRow("Switch on", "A sentence that says what it does.", Fields.Switch(true, _ => { })),
                new SettingsRow("Switch off", "", Fields.Switch(false, _ => { }), badge: "Beta").WithReset("Reset", () => true, () => { }, _ => { }),
                new SettingsRow("Segmented", "", Fields.Picker("a", [new("a", "Low"), new("b", "Medium"), new("c", "High")], _ => { })),
                new SettingsRow("Menu", "", Fields.Picker("b", long_, _ => { })),
                new SettingsRow("Text", "", Fields.Text("", "Placeholder")),
                new SettingsRow("Stepper", "", Fields.Stepper(4, 1, 9, _ => { }, "count", "days")),
                new SettingsRow("Number", "", Fields.Number(1280, 240, 3840, _ => { }, "Width")),
                new SettingsRow("Slider", "", Fields.Slider(60, 0, 100, _ => { }, "Volume")),
                new SettingsRow("Time", "", Fields.Time(9 * 60 + 5, _ => { })),
                new SettingsRow("Confirm", "", SoftButton.Action("Clear…", destructive: true).Confirm("Clear it?", "This cannot be undone.", () => { }, "Clear", true)),
                new SettingsStackRow("A list", "Separate with commas.", Fields.List("[\"alpha\",\"beta\"]", "Name", _ => { })),
                new SettingsStackRow("A text", "", Fields.Area("", "Write here", label: "A text")),
                new SettingsStackRow("Folded", "Last run 0 removed, 0 kept", Fields.Muted("What is inside."), collapsible: true),
                new SettingsStackRow("Open", "", Fields.Muted("C:\\Users\\me\\projects", true), collapsible: true, open: true),
                SettingsStackRow.Advanced(new SettingsRow("Hidden row")),
            },
            new SettingsSection("Flush", flush: true) { new SettingsRow("One"), new SettingsRow("Two") },
            new SettingsSection("Mark of the search") { Highlight.Text("Default model for new threads", "mod", 14).Pad(12, 8, 12, 8) });
    }

    private static UIElement Themes(AppServices services) => Kit.Column(0,
        new ThemePicker(services.Prefs, () => { }), Group("Accents", AccentCard.All(services.Prefs, _ => { })), Group("Editor", new ThemeEditor(services.Prefs, null, () => { })));

    private static UIElement Working()
    {
        long? Since(double t) => 72 + (long)t;
        return Kit.Column(0,
            Group("Rows", [.. new[] { "fondation", "claude", "codex", "conductor", "minimal" }.Select(s => new WorkingRow(s, 5, Since, () => 1234))]),
            Group("Activity", new ActivityRow("Running a command", "cargo test --workspace", Since), new ActivityRow("Thinking", "", Since)),
            Group("Marks", Wrap(new FondationMark(48), new FondationMark(48, working: true), new FondationMark(20, "Accent", true), new SpinningDots(), new StepIndicator(StepState.Pending), new StepIndicator(StepState.Active),
                new StepIndicator(StepState.Active, still: true), new StepIndicator(StepState.Done))),
            Group("Worked for", new WorkedForRow(WorkedForRow.Label(false, 185_000), () => [Kit.Text("Edited a.cs", 13, "TextMuted"), Kit.Text("Ran cargo test", 13, "TextMuted")], true),
                new WorkedForRow(WorkedForRow.Label(true, 4_200, codex: true), () => [])));
    }

    private static UIElement Lists()
    {
        IReadOnlyList<ActivityMenuItem> menu = [new("a", "Updated") { Checked = true }, ActivityMenuItem.Choice("Author", [("me", "Me", AppIcon.Person), ("any", "Anybody", AppIcon.People)], "me", _ => { }), new("s", Texts.List_SaveView) { Icon = AppIcon.Add, SeparatorBefore = true }, new("d", "Delete") { Confirm = "Delete now" }];
        return Kit.Column(0,
            Group("Controls", Activity.WithGlass(Activity.Search("Search issues", _ => { }, autofocus: false)).With(g => g.MaxWidth = 420).With(g => g.HorizontalAlignment = HorizontalAlignment.Left),
                Wrap(Activity.Button("Refresh", icon: AppIcon.Refresh), Activity.MenuButton(AppIcon.Sort, "Sort", () => menu), Activity.MenuButton(AppIcon.Filter, "Filter", () => menu, true), Activity.IconButton(AppIcon.Close, "Close", () => { }),
                    new SmallSwitch(true, _ => { }, "On"), new SmallSwitch(false, _ => { }, "Off"), new Segmented([("c", "Cost"), ("t", "Tokens"), ("l", "Limits")], "t", _ => { }, tabs: true))),
            Group("Empty", Activity.Empty("No pull requests", "Pull requests of this project show here.", Activity.PullRequestDrawing(), ("Refresh", () => { }), ("Clear filters", () => { })), Activity.Empty("No issues", "Nothing is open.", Activity.StackedIcon(AppIcon.Issue))),
            Group("Foot of a list", Activity.ListFooter(ListPhase.Loading, "issues", () => { }), Activity.ListFooter(ListPhase.End, "issues", () => { }), Activity.ListFooter(ListPhase.Failed, "issues", () => { })),
            Group("Card", Activity.Card(Kit.Text("Usage card", 14, "AuFg")).With(c => c.MaxWidth = 320)));
    }

    private static UIElement Figures()
    {
        double[] days = [6.2, 7.1, 5.4, 8.0, 7.6, 6.9, 7.8, 7.2, 5.9, 8.3, 7.4, 6.6, 7.9, 7.5];
        ChartTrendPoint[] points = [.. days.Select((v, i) => new ChartTrendPoint(Today + i * Day, v, v - 0.8, v + 0.6))];
        IReadOnlyList<ChartValuePart> Whole(double v) => Rust.ChartValueParts(v, 0, "steps", Data.Locale);
        IReadOnlyList<ChartValuePart> Hours(double v) => Rust.ChartMinutesParts(v);
        var cards = new CardGrid(300, Data.GridSpacing);
        cards.Fill([
            Data.Card(new TrendChart("Sleep", points, Hue.Indigo, goal: 8, value: v => v.ToString("0.0")), "Sleep", AppIcon.Snooze, Hue.Indigo, "Latest, 7:02", () => { }),
            Data.Card(new TrendChart("Pulse", points, Hue.Red, bars: false, value: v => v.ToString("0.0")), "Pulse", AppIcon.Health, Hue.Red),
            Data.Card(Kit.Row(20, new RingGauge([new("Move", 82, 100, Hue.Red), new("Stand", 9, 12, Hue.Teal), new("Exercise", 34, 30, Hue.Green)]), RingGauge.Labeled(new("Week", 68, 100, Hue.Purple), "68%", "week")), "Rings", AppIcon.Usage, Hue.Purple),
            Data.Card(Kit.Column(14, Data.Tile("Steps", 8412, Whole, Data.TileSize.Hero, Data.Delta(8412, 7500, true)), Kit.Line(12, ("*", Data.Inset(Data.Tile("Asleep", 452, Hours))), ("*", Data.Inset(Data.Tile("Awake", null, Hours, Data.TileSize.Compact)))),
                Data.Delta(100, 100), Data.Delta(80, 100, true, tint: Hue.Red)), "Figures", AppIcon.Usage, Hue.Orange),
            Data.Highlight("Sleep", AppIcon.Snooze, Hue.Indigo, "You slept 40 min more than usual this week.", Data.Comparison(Hue.Indigo, 452, "7 h 32 min", "This week", 412, "6 h 52 min", "Usual")),
            Data.Highlight("Cost", AppIcon.Usage, Hue.Mint, "Half of last week.", new Sparkline(days, Hue.Mint)), Data.Card(new Sparkline(days, Hue.Blue, bars: true), "Bars", hue: Hue.Blue),
            Data.Card(Kit.Column(0, Data.Event("7:02 AM", "Morning brief sent", "3 threads need you", Hue.Green, AppIcon.Check, first: true), Data.Event("9:30 AM", "Run failed", hue: Hue.Red), Data.Event("2:05 PM", "Watched the deploy", last: true)), "Today", AppIcon.Clock, Hue.Teal),
            Data.Card(Data.Skeleton()), Data.Card(Data.Empty("No data yet", "It comes with the first run.", AppIcon.Usage, Hue.Blue, ("Refresh", () => { }))), Data.Error("Could not reach the server.", () => { }),
        ]);
        return Kit.Column(14, Data.Section("Highlights", "Last 14 days", ("Show All", () => { })), Kit.Box(cards, "DataPage", radius: 12, padding: new Thickness(16)));
    }
}
#endif
