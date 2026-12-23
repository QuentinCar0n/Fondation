using System.Diagnostics;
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

    private readonly AppServices services;
    private readonly ThreadPageViewModel page;
    private readonly TimelineView view;
    private readonly ScrollViewer scroller;
    private long opened;

    public TimelinePerf(AppServices services, ThreadPageViewModel page, TimelineView view, ScrollViewer scroller)
    {
        (this.services, this.page, this.view, this.scroller) = (services, page, view, scroller);
        Drawn = [];
    }

    private void Say(string text) => services.Log("perf " + text);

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
        Say($"done: {view.Facts}, memory {Process.GetCurrentProcess().PrivateMemorySize64 >> 20} MB");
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
