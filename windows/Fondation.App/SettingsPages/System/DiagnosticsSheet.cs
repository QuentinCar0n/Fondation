using System.Globalization;
using System.Text.Json;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Platform;
using Fondation.App.Settings;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using uniffi.fondation_client_core;

namespace Fondation.App.SettingsPages;

/// <summary>"View diagnostics" (DiagnosticsSheet, SettingsDiagnostics.swift): the figures of the machine, then six panels.</summary>
internal sealed class DiagnosticsSheet(AppServices services)
{
    private readonly ContentPresenter figures = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch }, panel = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Top };

    public FrameworkElement Frame(Action close)
    {
        _ = LoadAsync();
        var tabs = new Segmented([("processes", Texts.Diag_Processes), ("monitor", Texts.Diag_Monitor), ("history", Texts.Diag_History), ("traces", Texts.Diag_Traces), ("otel", Texts.Diag_Otel), ("crashes", Texts.Diag_Crashes)],
            "processes", Show, Texts.Diag_Section).Id("fd.diagnostics.tabs");
        Show("processes");
        return Sheets.Frame(860, Texts.Diag_Title, "", Kit.Column(14, figures, Kit.Rule("SettingsHairline"), tabs, panel),
            SoftButton.Action(Texts.Diag_Reclaim, () => _ = ReclaimAsync()).Id("fd.diagnostics.reclaim"), SoftButton.Action(Texts.Diag_OpenLogs, OpenLogs), SoftButton.Action(Texts.About_Done, close, prominent: true).Id("fd.settings.sheet.done")).With(f => f.MaxHeight = 760);
    }

    private void Show(string tab) => panel.Content = tab != "crashes" && services.Core.Connection != CoreConnection.Online ? Kit.Text(Texts.Diag_Offline, 12, "SettingsMuted") : tab switch
    {
        "monitor" => new ResourceMonitorPanel(services), "history" => new ResourceHistoryPanel(services), "traces" => new TracesPanel(services), "otel" => new OtelPanel(services), "crashes" => new CrashesPanel(services),
        _ => (UIElement)new ProcessesPanel(services),
    };

    private void OpenLogs()
    {
        var folder = Path.Combine(services.Session.Supervisor.DataDirectory, "logs");
        services.OpenFile(Directory.Exists(folder) ? folder : services.Session.Supervisor.DataDirectory);
    }

    private async Task ReclaimAsync()
    {
        await services.Core.PostAsync("/api/diagnostics/reclaim");
        await LoadAsync();
    }

    private async Task LoadAsync()
    {
        figures.Content ??= new ProgressRing { Width = 18, Height = 18, MinWidth = 0, MinHeight = 0 };
        if ((await services.Core.GetAsync("/api/diagnostics")).Json is not { ValueKind: JsonValueKind.Object } o) return;
        long N(string key) => o.TryGetProperty(key, out var v) && v.TryGetInt64(out var n) ? n : 0;
        var column = new StackPanel { Spacing = 4 };
        void Line(string title, string value) => column.Children.Add(Kit.Line(8, ("120", Kit.Text(title, 12.5, "SettingsMuted")), ("*", Kit.Text(value, 12.5, "SettingsStrong").With(t => t.IsTextSelectionEnabled = true))));
        Line(Texts.Diag_Environment, o.TryGetProperty("environment_id", out var id) ? id.GetString() ?? "" : "");
        Line(Texts.Diag_Memory, Texts.Diag_MemoryValue.Fill(("n", Show1(N("rss_kb") / 1024.0))));
        Line(Texts.Diag_Database, Texts.Diag_DatabaseValue.Fill(("n", Show1(N("db_size_bytes") / 1024.0)), ("events", N("total_events"))));
        Line(Texts.Diag_Threads, Texts.Diag_ThreadsValue.Fill(("active", N("active_threads")), ("settled", N("settled_threads"))));
        Line(Texts.Diag_Terminals, N("open_terminals").ToString());
        Line(Texts.Diag_Schedules, N("active_schedules").ToString());
        Line(Texts.Diag_Uptime, Texts.Diag_UptimeValue.Fill(("n", N("uptime_secs") / 60)));
        figures.Content = column;
    }

    // ---- Shared by the panels ----

    internal static string Show1(double v) => v.ToString("0.0", CultureInfo.InvariantCulture);
    internal static string Percent(double v) => Show1(v) + "%";
    internal static string Memory(double kb) => kb >= 1024 * 1024 ? $"{Show1(kb / 1024 / 1024)} GB" : $"{kb / 1024:0} MB";
    internal static string NameOf(string command)
    {
        command = command.Trim();
        // A path with spaces is in quotes.
        var first = command.StartsWith('"') && command.IndexOf('"', 1) is > 0 and var end ? command[1..end] : command.Split(' ')[0];
        return first.Split('/', '\\')[^1] is { Length: > 0 } name ? name : command;
    }

    internal static TextBlock Title(string text) => Kit.Text(text, 14, "SettingsStrong", FontWeights.SemiBold).Heading(2);
    internal static TextBlock Muted(string text, double size = 12) => Kit.Text(text, size, "SettingsMuted", wrap: true);
    internal static Border Box(UIElement content, double most = double.PositiveInfinity) => Kit.Box(double.IsInfinity(most) ? content : new ScrollViewer { Content = content, MaxHeight = most, HorizontalScrollMode = ScrollMode.Disabled }, "SettingsFill", radius: 8);
    internal static StackPanel Stat(string title, string value) => Kit.Column(2, Kit.Text(title, 11, "SettingsMuted"), Kit.Text(value, 13, "SettingsStrong", FontWeights.Medium, mono: true));

    /// <summary>Cells of one line: a width of 0 takes the rest.</summary>
    internal static Grid Line(double height, params (double Width, UIElement? Child)[] cells) => Kit.Line(8, [.. cells.Select(c => (c.Width == 0 ? "*" : c.Width.ToString(CultureInfo.InvariantCulture), (UIElement?)(c.Child ?? new Border())))])
        .With(g => { g.MinHeight = height; g.Padding = new Thickness(10, 0, 10, 0); });

    internal static TextBlock Cell(string text, string brush = "SettingsMuted", bool mono = true, double size = 12) => Kit.Text(text, size, brush, mono: mono).Tip(text);
    internal static TextBlock Right(string text, string brush = "SettingsMuted", double size = 12) => Kit.Text(text, size, brush, mono: true).With(t => t.HorizontalAlignment = HorizontalAlignment.Right);
    internal static TextBlock Head(string text, bool right = false) => Kit.Text(text, 11, "SettingsMuted", FontWeights.Medium).With(t => { if (right) t.HorizontalAlignment = HorizontalAlignment.Right; });
}

/// <summary>A panel that reads the machine again at a rhythm, only while it is on screen.</summary>
public abstract partial class LivePanel : UserControl
{
    protected LivePanel(TimeSpan? rhythm = null)
    {
        IsTabStop = false;
        DispatcherTimer? timer = null;
        if (rhythm is { } r)
        {
            timer = new DispatcherTimer { Interval = r };
            timer.Tick += (_, _) => _ = ReadAsync();
        }
        this.While(() => { _ = ReadAsync(); timer?.Start(); }, () => timer?.Stop());
    }

    protected abstract Task ReadAsync();
}

/// <summary>The processes under the daemon, as a tree, and how to end one.</summary>
public sealed partial class ProcessesPanel : LivePanel
{
    private readonly AppServices services;
    private readonly HashSet<uint> closed = [];
    private MachineProcesses? now;
    private bool read;
    private string error = "";

    public ProcessesPanel(AppServices services)
    {
        this.services = services;
        Draw();
    }

    protected override async Task ReadAsync()
    {
        if (services.Core.Native is not { } client) return;
        now = await client.MachineProcesses() ?? now;
        read = true;
        Draw();
    }

    private void Draw()
    {
        var all = now?.processes ?? [];
        var column = Kit.Column(10, Kit.Line(8, ("*", DiagnosticsSheet.Title(Texts.Diag_Live)), ("Auto", SoftButton.Action(Texts.Diag_Refresh, () => _ = ReadAsync(), height: 24, icon: AppIcon.Refresh).Named(Texts.Diag_RefreshProcesses, "fd.diagnostics.processes.refresh"))),
            Kit.Row(18, DiagnosticsSheet.Stat(Texts.Diag_ServerPid, now?.serverPid.ToString() ?? "-"), DiagnosticsSheet.Stat(Texts.Diag_Children, all.Count.ToString()),
                DiagnosticsSheet.Stat(Texts.Diag_Cpu, DiagnosticsSheet.Percent(all.Sum(p => p.cpu))), DiagnosticsSheet.Stat(Texts.Diag_Resident, DiagnosticsSheet.Memory(all.Sum(p => (double)p.rssKb)))));
        if (error.Length > 0) column.Children.Add(Kit.Text(error, 12, "ErrorText", wrap: true));
        if (all.Count == 0) column.Children.Add(DiagnosticsSheet.Muted(read ? Texts.Diag_ProcessesNone : Texts.Diag_ProcessesLoading));
        else
        {
            var rows = new StackPanel();
            var ids = all.Select(p => p.pid).ToHashSet();
            var children = all.ToLookup(p => ids.Contains(p.ppid) && p.ppid != p.pid ? p.ppid : 0);
            void Add(uint parent, int depth)
            {
                // Two processes that name each other as parent would go round for ever.
                if (depth > 40) return;
                foreach (var p in children[parent].OrderBy(p => p.pid))
                {
                    var name = DiagnosticsSheet.NameOf(p.command);
                    var has = children[p.pid].Any();
                    var open = !closed.Contains(p.pid);
                    var chevron = !has ? null : SoftButton.OfIcon(open ? AppIcon.Expand : AppIcon.Next, (open ? Texts.Diag_Collapse : Texts.Diag_Expand).Fill(("name", name)), () => { if (!closed.Remove(p.pid)) closed.Add(p.pid); Draw(); }, 18, 12, "SettingsMuted");
                    rows.Children.Add(DiagnosticsSheet.Line(26, (0, Kit.Row(4, chevron ?? (UIElement)new Border { Width = 18 }, Kit.Text(name, 12, "SettingsStrong", mono: true).Tip(p.command).Named(Texts.Diag_Child.Fill(("name", name)))).Pad(14 * depth, 0, 0, 0)),
                        (64, DiagnosticsSheet.Right(p.pid.ToString())), (56, DiagnosticsSheet.Right(DiagnosticsSheet.Percent(p.cpu))), (76, DiagnosticsSheet.Right(DiagnosticsSheet.Memory(p.rssKb))),
                        (52, SoftButton.Action(Texts.Diag_Kill, () => _ = KillAsync(p, name), height: 22).Named(Texts.Diag_KillName.Fill(("name", name)), "fd.diagnostics.kill." + p.pid))));
                    if (has && open) Add(p.pid, depth + 1);
                }
            }
            Add(0, 0);
            column.Children.Add(DiagnosticsSheet.Box(Kit.Column(0, DiagnosticsSheet.Line(24, (0, DiagnosticsSheet.Head(Texts.Diag_Process)), (64, DiagnosticsSheet.Head(Texts.Diag_Pid, true)), (56, DiagnosticsSheet.Head(Texts.Diag_CpuColumn, true)), (76, DiagnosticsSheet.Head(Texts.Diag_Memory, true)), (52, null)),
                Kit.Rule("SettingsRowDivider"), new ScrollViewer { Content = rows, MaxHeight = 320 })));
        }
        Content = column;
    }

    private async Task KillAsync(MachineProcess p, string name)
    {
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot, Title = Texts.Diag_KillTitle.Fill(("name", name)), Content = Kit.Text(Texts.Diag_KillMessage.Fill(("pid", p.pid), ("command", p.command)), 13, "FgMuted", wrap: true), PrimaryButtonText = "SIGINT", SecondaryButtonText = "SIGKILL",
            CloseButtonText = Texts.Diag_Cancel, DefaultButton = ContentDialogButton.Close, RequestedTheme = ActualTheme,
        };
        var answer = await dialog.ShowAsync();
        if (answer == ContentDialogResult.None) return;
        var signal = answer == ContentDialogResult.Primary ? "SIGINT" : "SIGKILL";
        if (signal == "SIGKILL" && !await Dialogs.AskAsync(XamlRoot, Texts.Diag_KillTitle.Fill(("name", name)), Texts.Diag_KillSure.Fill(("pid", p.pid)), signal, true)) return;
        if (services.Core.Native is not { } client) return;
        error = await client.SignalProcess(p.pid, signal) ?? "";
        await ReadAsync();
    }
}

/// <summary>What the processes used over the last minutes.</summary>
public sealed partial class ResourceHistoryPanel : LivePanel
{
    private readonly AppServices services;
    private uint window = 900;
    private ResourceHistory? now;

    public ResourceHistoryPanel(AppServices services) : base(TimeSpan.FromSeconds(5))
    {
        this.services = services;
        Draw();
    }

    protected override async Task ReadAsync()
    {
        if (services.Core.Native is not { } client) return;
        var asked = window;
        if (await client.ResourceHistory(asked) is not { } read || asked != window) return;
        now = read;
        Draw();
    }

    private void Draw()
    {
        var period = Rows.Wide(Fields.Picker(window.ToString(), [new("300", Texts.Diag_Five), new("900", Texts.Diag_Fifteen), new("3600", Texts.Diag_Hour)], v => { window = uint.Parse(v); now = null; Draw(); _ = ReadAsync(); }, Texts.Diag_Period, false), 160);
        var column = Kit.Column(10, Kit.Line(8, ("*", DiagnosticsSheet.Title(Texts.Diag_History)), ("Auto", period), ("Auto", SoftButton.Action(Texts.Diag_Refresh, () => _ = ReadAsync(), height: 24, icon: AppIcon.Refresh).Named(Texts.Diag_RefreshHistory))), DiagnosticsSheet.Muted(Texts.Diag_HistoryNote));
        Content = column;
        if (now is not { samples.Count: > 0 } h) { column.Children.Add(DiagnosticsSheet.Muted(Texts.Diag_HistoryNone)); return; }
        var seconds = h.samples.Sum(s => s.cpu) / 100 * h.intervalSecs;
        column.Children.Add(Kit.Row(18, DiagnosticsSheet.Stat(Texts.Diag_CpuTime, seconds < 60 ? $"{DiagnosticsSheet.Show1(seconds)} s" : $"{DiagnosticsSheet.Show1(seconds / 60)} min"), DiagnosticsSheet.Stat(Texts.Diag_Samples, h.samples.Count.ToString()),
            DiagnosticsSheet.Stat(Texts.Diag_Interval, h.intervalSecs > 0 ? $"{h.intervalSecs} s" : Texts.Diag_OnDemand)));
        column.Children.Add(Chart(Texts.Diag_CpuColumn, [.. h.samples.Select(s => s.cpu)], DiagnosticsSheet.Percent));
        column.Children.Add(Bars(h.samples));
        column.Children.Add(Chart(Texts.Diag_Memory, [.. h.samples.Select(s => (double)s.rssKb)], DiagnosticsSheet.Memory));
        if (h.intervalSecs > 0) column.Children.Add(DiagnosticsSheet.Muted(Texts.Diag_Sampling.Fill(("n", h.intervalSecs)), 11));
    }

    private static StackPanel Chart(string title, double[] values, Func<double, string> text)
    {
        var peak = values.Max();
        var plot = new Grid { Height = 56, Padding = new Thickness(6) };
        var line = new Microsoft.UI.Xaml.Shapes.Polyline { Stroke = Tokens.Brush("SettingsSwitchOn"), StrokeThickness = 1.5, StrokeLineJoin = PenLineJoin.Round };
        plot.Children.Add(line);
        // One sample, or nothing used: there is no line to draw.
        if (values.Length > 1 && peak > 0) plot.SizeChanged += (_, e) =>
        {
            double w = e.NewSize.Width - 12, h = e.NewSize.Height - 12;
            var points = new PointCollection();
            for (var i = 0; i < values.Length; i++) points.Add(new(w * i / (values.Length - 1), h - h * values[i] / peak));
            line.Points = points;
        };
        return Kit.Column(6, Kit.Line(8, ("*", Kit.Text(title, 12, "SettingsStrong", FontWeights.Medium)), ("Auto", Kit.Text(Texts.Diag_AveragePeak.Fill(("average", text(values.Average())), ("peak", text(peak))), 11, "SettingsMuted", mono: true))),
            Kit.Box(plot, "SettingsFill", radius: 8).Named(Texts.Diag_Timeline.Fill(("title", title))));
    }

    /// <summary>Average and peak for each half minute, minute or five minutes.</summary>
    private StackPanel Bars(List<ResourceSample> samples)
    {
        var size = window <= 300 ? 30_000 : window <= 900 ? 60_000 : 300_000;
        var groups = samples.GroupBy(s => s.tMs / size).OrderBy(g => g.Key).Select(g => (Average: g.Average(s => s.cpu), Peak: g.Max(s => s.cpu))).ToList();
        var top = Math.Max(1, groups.Max(g => g.Peak));
        var line = new Grid { Height = 56, ColumnSpacing = 3 };
        foreach (var (average, peak) in groups)
        {
            line.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            Border Bar(double v, double opacity) => new() { Height = Math.Max(2, 56 * v / top), VerticalAlignment = VerticalAlignment.Bottom, CornerRadius = new CornerRadius(2), Background = Tokens.Brush("SettingsStrong", opacity) };
            var said = (Average: DiagnosticsSheet.Percent(average), Peak: DiagnosticsSheet.Percent(peak));
            var bar = new Grid { Background = Tokens.Clear, Children = { Bar(peak, 0.15), Bar(average, 0.6) } }.Tip(Texts.Diag_BarTip.Fill(("average", said.Average), ("peak", said.Peak))).Named(Texts.Diag_BarName.Fill(("average", said.Average), ("peak", said.Peak)));
            Grid.SetColumn(bar, line.ColumnDefinitions.Count - 1);
            line.Children.Add(bar);
        }
        return Kit.Column(6, Kit.Line(8, ("*", Kit.Text(Texts.Diag_CpuAverage, 11, "SettingsMuted")), ("Auto", Kit.Text(Texts.Diag_Peak, 11, "SettingsMuted"))), line);
    }
}

/// <summary>The trace of the daemon: what failed and what was slow (TraceDiagnosticsPanel).</summary>
public sealed partial class TracesPanel : LivePanel
{
    private readonly AppServices services;
    private readonly HashSet<int> whole = [];
    private TraceDiagnostics? now;
    private Observability? place;
    private bool read;
    private string error = "";

    public TracesPanel(AppServices services)
    {
        this.services = services;
        Draw();
    }

    protected override async Task ReadAsync()
    {
        if (services.Core.Native is not { } client) return;
        (now, place) = (await client.TraceDiagnostics() ?? now, await client.Observability() ?? place);
        read = true;
        Draw();
    }

    private void OpenFolder()
    {
        error = "";
        try
        {
            if (place?.logsDirectoryPath is not { Length: > 0 } folder || !Path.IsPathFullyQualified(folder)) error = Texts.Trace_NoFolder;
            else
            {
                Directory.CreateDirectory(folder);
                if (!services.OpenFile(folder)) error = Texts.Trace_NoFolder;
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { error = Texts.Trace_NoFolder; }
        Draw();
    }

    private static string Lasts(double? ms) => ms is not { } v ? "" : v < 1000 ? $"{v:0} ms" : $"{(v / 1000).ToString("0.00", CultureInfo.InvariantCulture)} s";
    private string When(string? iso) => DateTimeOffset.TryParse(iso, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var at) ? at.ToLocalTime().ToString(services.Prefs.Text("pref.timeFormat") == "24h" ? "HH:mm:ss" : "h:mm:ss tt", CultureInfo.InvariantCulture) : "";

    private SoftButton Trace(string id)
    {
        var text = Kit.Text(id[..Math.Min(8, id.Length)], 11, "SettingsMuted", mono: true);
        var b = new SoftButton { MinHeight = 20, Width = 90, Padding = new Thickness(0), CornerRadius = new CornerRadius(4), HorizontalContentAlignment = HorizontalAlignment.Right, Content = text }.Colors(null, "SettingsFillHover").Tip(Texts.Trace_CopyTip).Named(Texts.Trace_Copy);
        return b.Does(() => { if (services.Copy(id, "")) { text.Text = Texts.Share_Copied; b.Named(Texts.Trace_Copied); } });
    }

    private static StackPanel Table<T>(string title, string none, IReadOnlyList<T> rows, string[] heads, Func<T, UIElement[]> cells)
    {
        double Width(int i) => i == 0 || (heads.Length == 5 && heads[1] == Texts.Trace_Cause && i == 1) ? 0 : 90;
        var body = new StackPanel();
        foreach (var r in rows) body.Children.Add(DiagnosticsSheet.Line(26, [.. cells(r).Select((c, i) => (Width(i), (UIElement?)c))]));
        return Kit.Column(6, Kit.Text(title, 12, "SettingsStrong", FontWeights.Medium), rows.Count == 0 ? DiagnosticsSheet.Muted(none)
            : DiagnosticsSheet.Box(Kit.Column(0, DiagnosticsSheet.Line(24, [.. heads.Select((h, i) => (Width(i), (UIElement?)DiagnosticsSheet.Head(h, Width(i) > 0)))]), Kit.Rule("SettingsRowDivider"), body)));
    }

    private void Draw()
    {
        var column = Kit.Column(14, Kit.Line(8, ("*", DiagnosticsSheet.Title(Texts.Trace_Title)), ("Auto", SoftButton.Action(Texts.Trace_OpenLogs, OpenFolder, height: 24, icon: AppIcon.Folder)),
            ("Auto", SoftButton.Action(Texts.Diag_Refresh, () => _ = ReadAsync(), height: 24, icon: AppIcon.Refresh).Named(Texts.Trace_Refresh))));
        Content = column;
        if (error.Length > 0) column.Children.Add(Kit.Text(error, 12, "ErrorText"));
        if (now is not { } t) { column.Children.Add(DiagnosticsSheet.Muted(read ? Texts.Trace_Unreadable : Texts.Trace_Loading)); return; }
        if (t.error is { } wrong) column.Children.Add(Kit.Text(wrong.message, 12, "ErrorText", wrap: true));
        column.Children.Add(Kit.Row(18, DiagnosticsSheet.Stat(Texts.Trace_Spans, t.recordCount.ToString()), DiagnosticsSheet.Stat(Texts.Trace_Failures, t.failureCount.ToString()),
            DiagnosticsSheet.Stat(Texts.Trace_Slow, t.slowSpanCount.ToString()).Tip(Texts.Trace_SlowTip.Fill(("threshold", Lasts(t.slowSpanThresholdMs)))), t.parseErrorCount > 0 ? DiagnosticsSheet.Stat(Texts.Trace_ParseErrors, t.parseErrorCount.ToString()) : null));
        if (t.parseErrorCount > 0) column.Children.Add(Kit.Text(Texts.Trace_ParseNote, 12, "Amber", wrap: true));
        TextBlock Name(string s) => DiagnosticsSheet.Cell(s, "SettingsStrong");
        TextBlock Word(string s) => DiagnosticsSheet.Cell(s, mono: false);
        TextBlock End(string s) => DiagnosticsSheet.Right(s);
        column.Children.Add(Table(Texts.Trace_Latest, Texts.Trace_LatestNone, t.latestFailures, [Texts.Trace_Span, Texts.Trace_Cause, Texts.Trace_Duration, Texts.Trace_Ended, Texts.Trace_Trace], f => [Name(f.name), Word(f.cause), End(Lasts(f.durationMs)), End(When(f.endedAt)), Trace(f.traceId)]));
        column.Children.Add(Table(Texts.Trace_Common, Texts.Trace_CommonNone, t.commonFailures, [Texts.Trace_Span, Texts.Trace_Cause, Texts.Trace_Count, Texts.Trace_LastSeen, Texts.Trace_Trace], f => [Name(f.name), Word(f.cause), End((f.count ?? 0).ToString()), End(When(f.lastSeenAt)), Trace(f.traceId)]));
        column.Children.Add(Table(Texts.Trace_Slowest, Texts.Trace_SlowestNone, t.slowestSpans, [Texts.Trace_Span, Texts.Trace_Duration, Texts.Trace_Ended, Texts.Trace_Trace], s => [Name(s.name), End(Lasts(s.durationMs)), End(When(s.endedAt)), Trace(s.traceId)]));
        column.Children.Add(Logs(t.latestWarningAndErrorLogs));
        column.Children.Add(Table(Texts.Trace_Top, Texts.Trace_SlowestNone, t.topSpansByCount, [Texts.Trace_Span, Texts.Trace_Count, Texts.Trace_Failures, Texts.Trace_Avg, Texts.Trace_Max], s => [Name(s.name), End(s.count.ToString()), End(s.failureCount.ToString()), End(Lasts(s.averageDurationMs)), End(Lasts(s.maxDurationMs))]));
    }

    private StackPanel Logs(List<TraceLogEvent> logs)
    {
        var body = new StackPanel();
        for (var n = 0; n < logs.Count; n++)
        {
            var (i, l) = (n, logs[n]);
            var full = whole.Contains(i);
            var words = Kit.Text(l.message, 12, "SettingsMuted", wrap: full).With(t => t.IsTextSelectionEnabled = true);
            var message = Kit.Column(2, words, l.message.Length > 60 && !full ? SoftButton.Ghost(Texts.Trace_Full, () => { whole.Add(i); Draw(); }, size: 11).With(b => b.HorizontalAlignment = HorizontalAlignment.Left) : null);
            body.Children.Add(DiagnosticsSheet.Line(26, (50, Kit.Text(l.level, 11, l.level.Equals("ERROR", StringComparison.OrdinalIgnoreCase) ? "ErrorText" : "Amber", FontWeights.Medium, mono: true)), (170, DiagnosticsSheet.Cell(l.spanName, "SettingsStrong")), (0, message), (90, l.traceId.Length > 0 ? Trace(l.traceId) : null)));
        }
        return Kit.Column(6, Kit.Text(Texts.Trace_Logs, 12, "SettingsStrong", FontWeights.Medium), logs.Count == 0 ? DiagnosticsSheet.Muted(Texts.Trace_LogsNone)
            : DiagnosticsSheet.Box(Kit.Column(0, DiagnosticsSheet.Line(24, (50, DiagnosticsSheet.Head(Texts.Trace_Level)), (170, DiagnosticsSheet.Head(Texts.Trace_Span)), (0, DiagnosticsSheet.Head(Texts.Trace_Message)), (90, null)), Kit.Rule("SettingsRowDivider"), body)));
    }
}

/// <summary>Where the daemon sends its traces, metrics and logs (OtelPanel).</summary>
public sealed partial class OtelPanel : LivePanel
{
    private readonly AppServices services;
    private readonly Dictionary<string, string> typed = [], results = [];
    private Observability? now;
    private (string Text, bool Good) said = ("", true);
    private bool saving;

    public OtelPanel(AppServices services)
    {
        this.services = services;
        Draw();
    }

    protected override async Task ReadAsync()
    {
        if (services.Core.Native is not { } client) return;
        now = await client.Observability() ?? now;
        Fill();
        Draw();
    }

    private void Fill()
    {
        if (now is null) return;
        (typed["traces"], typed["metrics"], typed["logs"]) = (now.settings.otlpTracesUrl, now.settings.otlpMetricsUrl, now.settings.otlpLogsUrl);
    }

    private bool Changed => now is { } o && (typed["traces"], typed["metrics"], typed["logs"]) != (o.settings.otlpTracesUrl, o.settings.otlpMetricsUrl, o.settings.otlpLogsUrl);

    private void Draw()
    {
        var column = Kit.Column(12, DiagnosticsSheet.Title(Texts.Otel_Title), DiagnosticsSheet.Muted(Texts.Otel_Detail));
        Content = column;
        if (now is not { } o) { column.Children.Add(new ProgressRing { Width = 16, Height = 16, MinWidth = 0, MinHeight = 0 }); return; }
        var discard = SoftButton.Action(Texts.Otel_Discard, () => { Fill(); said = ("", true); Draw(); });
        var save = SoftButton.Action(saving ? Texts.Otel_Saving : Texts.Otel_Save, () => _ = SaveAsync(), prominent: true).Id("fd.diagnostics.otel.save");
        void Look() => discard.IsEnabled = save.IsEnabled = Changed && !saving;
        foreach (var (signal, label, running) in new[] { ("traces", Texts.Otel_Traces, o.traces), ("metrics", Texts.Otel_Metrics, o.metrics), ("logs", Texts.Otel_Logs, o.logs) })
        {
            var fixedOne = running.variable is { Length: > 0 };
            var result = Kit.Text(results.GetValueOrDefault(signal, Texts.Otel_NotChecked), 12, "SettingsMuted", wrap: true);
            var box = Fields.Text(typed[signal], "http://127.0.0.1:4318/v1/" + signal, double.NaN, mono: true, label: label).Id("fd.diagnostics.otel." + signal);
            box.IsEnabled = !fixedOne;
            var test = SoftButton.Action(Texts.Otel_Test, height: 24).Named(Texts.Otel_TestName.Fill(("label", label)), "fd.diagnostics.otel.test." + signal);
            test.IsEnabled = typed[signal].Trim().Length > 0;
            box.TextChanged += (_, _) => { typed[signal] = box.Text; test.IsEnabled = box.Text.Trim().Length > 0; Look(); };
            test.Does(async () =>
            {
                test.IsEnabled = false;
                result.Text = Texts.Otel_Checking;
                results[signal] = result.Text = await services.Core.Native!.CheckOtlp(signal, typed[signal].Trim()) switch
                {
                    OtlpCheck.Accepted a => Texts.Otel_Connected.Fill(("n", (int)Math.Round(a.latencyMs))), OtlpCheck.Rejected r => Texts.Otel_Rejected.Fill(("status", r.status)),
                    OtlpCheck.Invalid i => i.detail, OtlpCheck.Unreachable { timedOut: true } => Texts.Otel_TimedOut, _ => Texts.Otel_Unreachable,
                };
                test.IsEnabled = true;
            });
            column.Children.Add(Kit.Column(4, Kit.Line(8, ("130", Kit.Text(label, 13, "SettingsStrong")), ("*", box), ("Auto", test), ("150", result)),
                Kit.Row(8, fixedOne ? Kit.Box(Kit.Text(Texts.Otel_ByEnvironment, 11, "SettingsMuted"), "SettingsFill", radius: 9, padding: new Thickness(7, 1, 7, 1)).Tip(running.variable!) : null,
                    DiagnosticsSheet.Cell(Texts.Otel_Running.Fill(("url", running.enabled && running.url is { Length: > 0 } url ? url : Texts.Otel_Disabled)), size: 11)).Pad(138, 0, 0, 0)));
        }
        column.Children.Add(Kit.Line(8, ("*", Kit.Text(said.Text, 12, said.Good ? "SettingsMuted" : "ErrorText", wrap: true)), ("Auto", discard), ("Auto", save)));
        Look();
    }

    private async Task SaveAsync()
    {
        saving = true;
        Draw();
        var error = await services.Core.Native!.SaveOtlpSettings(new OtlpSettings(typed["traces"].Trim(), typed["metrics"].Trim(), typed["logs"].Trim()));
        saving = false;
        said = error is null ? (Texts.Otel_Saved, true) : (error, false);
        if (error is null) await ReadAsync(); else Draw();
    }
}
