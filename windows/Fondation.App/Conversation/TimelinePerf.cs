using System.Diagnostics;
using System.Text.Json;
using Fondation.App.Shell;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Fondation.App.Conversation;

/// <summary>
/// Figures of the timeline in <c>app.log</c>, for the tests: <c>FONDATION_TIMELINE_PERF</c> holds the id of a thread, and
/// opening it loads it whole, scrolls it from its end to its top and back, and says how long each frame took. A
/// release build ignores the variable.
/// </summary>
internal sealed class TimelinePerf
{
    public static readonly string? Thread = Environment.GetEnvironmentVariable("FONDATION_TIMELINE_PERF");

    /// <summary>How many times each row was drawn, by id.</summary>
    public static Dictionary<string, int>? Drawn { get; private set; }

    /// <summary>The views of rows made, to count those that are never freed.</summary>
    public static List<WeakReference>? Made { get; private set; }

    private readonly AppServices services;
    private readonly ThreadPageViewModel page;
    private readonly TimelineView view;
    private readonly ScrollViewer scroller;
    private long opened;

    public TimelinePerf(AppServices services, ThreadPageViewModel page, TimelineView view, ScrollViewer scroller)
    {
        (this.services, this.page, this.view, this.scroller) = (services, page, view, scroller);
        Drawn = [];
        Made = [];
    }

    private void Say(string text) => services.Log($"perf {text}, {Process.GetCurrentProcess().PrivateMemorySize64 >> 20} MB");

    public void Opening() => opened = Stopwatch.GetTimestamp();

    /// <summary>The end of the thread is on screen.</summary>
    public void Settled()
    {
        if (opened == 0 || page.ThreadId is not { } id) return;
        Say($"open {id}: {Stopwatch.GetElapsedTime(opened).TotalMilliseconds:0} ms, {view.Facts}");
        opened = 0;
        if (id == Thread) _ = RunAsync();
    }

    private async Task RunAsync()
    {
        await Task.Delay(500);
        var clock = Stopwatch.StartNew();
        var worst = 0.0;
        while (page.HasEarlier)
        {
            var from = Stopwatch.GetTimestamp();
            await page.LoadEarlierAsync();
            await FrameAsync();
            worst = Math.Max(worst, Stopwatch.GetElapsedTime(from).TotalMilliseconds);
        }
        Say($"load all: {clock.ElapsedMilliseconds} ms, worst page {worst:0} ms, {view.Facts}");
        await Task.Delay(500);
        await ScrollAsync("scroll up, 100 a frame", -100, 1500);
        await JumpAsync("top", 0);
        await ScrollAsync("scroll down, 100 a frame", 100, 1500);
        await ScrollAsync("scroll down, 1500 a frame", 1500, 150);
        for (var i = 0; i < 5; i++)
        {
            var row = page.Rows[(i * 997 + 13) % page.Rows.Count];
            var from = Stopwatch.GetTimestamp();
            await page.JumpAsync(row.Id, top: true, smooth: false);
            for (var f = 0; f < 12; f++) await FrameAsync();
            Say($"jump to {row.Id}: first row on screen {view.VisibleRows.FirstOrDefault()}, {Stopwatch.GetElapsedTime(from).TotalMilliseconds:0} ms for 12 frames");
        }
        view.GoToEnd(false);
        for (var f = 0; f < 10; f++) await FrameAsync();
        await WriteAsync();
        static long Memory() => Process.GetCurrentProcess().PrivateMemorySize64 >> 20;
        var before = Memory();
        for (var i = 0; i < 3; i++)
        {
            GC.Collect();
            GC.WaitForPendingFinalizers();
            await FrameAsync();
        }
        await Task.Delay(1000);
        Say($"done: {view.Facts}, memory {before} MB, {Memory()} MB once collected, managed {GC.GetTotalMemory(true) >> 20} MB, views {Made!.Count(m => m.IsAlive)} of {Made!.Count}: {string.Join(", ", Made!.Select(m => m.Target?.GetType().Name).OfType<string>().GroupBy(n => n).Select(g => $"{g.Key} {g.Count()}"))}");
    }

    /// <summary>A reply that is written at the end of the whole thread, 25 times a second: which rows are drawn again.</summary>
    private async Task WriteAsync()
    {
        const string item = "itm_perf", run = "run_perf";
        var thread = page.ThreadId!;
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        page.Model.SetThread(JsonSerializer.Serialize(new { id = thread, project_id = "p", title = "", provider_instance_id = "replay", run_state = new { kind = "running", run_id = run, started_at_ms = now } }));
        page.Model.Upsert(JsonSerializer.Serialize(new { id = item, thread_id = thread, run_id = run, ordinal = 1_000_000, created_at_ms = now, updated_at_ms = now, kind = new { type = "assistant_message", text = "", streaming = true } }));
        page.Refresh(thread);
        await Task.Delay(300);
        Drawn!.Clear();
        var text = string.Concat(Enumerable.Range(0, 40).Select(i => $"Paragraph {i} of a long reply that is written word by word, with **bold** and `code` in it, and enough words for two lines.\n\n- one\n- two\n\n```ts\nconst a{i} = {i};\n```\n\n"));
        const int step = 24;
        ulong length = 0;
        var frames = new List<double>();
        var last = 0L;
        void Frame(object? _, object __)
        {
            if (last != 0) frames.Add(Stopwatch.GetElapsedTime(last).TotalMilliseconds);
            last = Stopwatch.GetTimestamp();
        }
        CompositionTarget.Rendering += Frame;
        var clock = Stopwatch.StartNew();
        for (var at = 0; at < text.Length; at += step)
        {
            var more = text.Substring(at, Math.Min(step, text.Length - at));
            page.Model.AppendText(item, length, more, now + clock.ElapsedMilliseconds);
            length += (ulong)more.Length;
            page.Refresh(thread);
            await Task.Delay(40);
        }
        CompositionTarget.Rendering -= Frame;
        frames.Sort();
        Say($"reply of {text.Length} characters in {clock.ElapsedMilliseconds} ms: its row drawn {Drawn.GetValueOrDefault(item)} times, the others {Drawn.Where(d => d.Key != item).Sum(d => d.Value)} times; "
            + $"frames median {frames[frames.Count / 2]:0.0} ms, p95 {frames[(int)(frames.Count * 0.95)]:0.0} ms, worst {frames[^1]:0.0} ms, {view.Facts}");
    }

    private async Task JumpAsync(string what, double to)
    {
        var from = Stopwatch.GetTimestamp();
        view.Hand();
        scroller.ChangeView(null, to, null, true);
        for (var f = 0; f < 5; f++) await FrameAsync();
        Say($"{what}: {Stopwatch.GetElapsedTime(from).TotalMilliseconds:0} ms for 5 frames, {view.Facts}");
    }

    /// <summary>Moves by the same step at each frame, and measures the frames.</summary>
    private async Task ScrollAsync(string what, double step, int frames)
    {
        var times = new List<double>(frames);
        var last = Stopwatch.GetTimestamp();
        for (var i = 0; i < frames; i++)
        {
            view.Hand();
            scroller.ChangeView(null, scroller.VerticalOffset + step, null, true);
            await FrameAsync();
            times.Add(Stopwatch.GetElapsedTime(last).TotalMilliseconds);
            last = Stopwatch.GetTimestamp();
        }
        times.Sort();
        Say($"{what}: {frames} frames, median {times[frames / 2]:0.0} ms, p95 {times[(int)(frames * 0.95)]:0.0} ms, p99 {times[(int)(frames * 0.99)]:0.0} ms, worst {times[^1]:0.0} ms, over 50 ms {times.Count(t => t > 50)}, {view.Facts}");
    }

    private static Task FrameAsync()
    {
        var next = new TaskCompletionSource();
        void Tick(object? _, object __)
        {
            CompositionTarget.Rendering -= Tick;
            next.TrySetResult();
        }
        CompositionTarget.Rendering += Tick;
        return next.Task;
    }
}
