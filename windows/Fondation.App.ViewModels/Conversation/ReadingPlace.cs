using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Conversation;

/// <summary>
/// Where the reader was in each thread (ThreadScrollMemory.swift): after a run that ended badly, the thread that opens
/// again shows the same row. A thread opened by hand starts at its end. The rules are the core's.
/// </summary>
public sealed class ReadingPlace
{
    private const string Key = "fondation.threadScroll";
    private static readonly TimeSpan Still = TimeSpan.FromMilliseconds(500);
    private readonly AppModel app;
    private readonly ThreadScrollPositions memory;
    private bool waiting;

    internal ReadingPlace(AppModel app)
    {
        this.app = app;
        memory = ThreadScrollPositions.ForDesktop(app.Prefs.Text(Key));
        app.Launch.Restoring += id => memory.Arm(id, ThreadBannersViewModel.Now);
    }

    private string Base => app.Core.BaseUrl?.GetLeftPart(UriPartial.Authority) ?? "";

    /// <summary>The view stopped here: this row is the first on screen.</summary>
    internal void Note(ConversationRow row, double past, bool atEnd)
    {
        if (app.Shell.ThreadId is not { } id || Base.Length == 0) return;
        var now = ThreadBannersViewModel.Now;
        if (!memory.Note(new ThreadScrollPosition(id, Base, row.Id, row.Item?.Id ?? row.Work?.firstItemId, row.Ordinal, past, atEnd, now), now) || waiting) return;
        waiting = true;
        _ = Task.Delay(Still).ContinueWith(_ => app.Post(() =>
        {
            waiting = false;
            if (memory.Flush() is { } json) app.Prefs.Set(Key, json);
        }), TaskScheduler.Default);
    }

    /// <summary>Once the thread that opens again has its rows: back to the row, loaded first when it is far above.</summary>
    public async Task RestoreAsync(string id)
    {
        if (memory.RestoreTarget(id, Base, ThreadBannersViewModel.Now) is not { } saved) return;
        // One try: the page around the row is read once, and without it the thread stays at its end.
        memory.FinishRestore(id);
        if (!saved.atEnd) await app.Shell.Thread.JumpAsync(saved.itemId ?? saved.rowId, top: true, smooth: false, ordinal: saved.ordinal);
    }
}
