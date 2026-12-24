using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Automations;

/// <summary>
/// The page Workflows of the Labs: the runs, the questions that wait, the files (WorkflowsPage). What a run, a question or
/// a pause says comes from the core. Lives on the UI thread.
/// </summary>
public sealed class WorkflowsModel(AppModel app)
{
    public const string EnabledKey = "pref.labs.workflows", ViewKey = "activity.workflows.view", OrderKey = "activity.workflows.order", ScopeKey = "activity.workflows.scope",
        HideSkippedKey = "activity.workflows.hideSkipped";

    public event Action? Changed;

    /// <summary>A question "r" asked the reason of: the view gives it the keyboard.</summary>
    public event Action<string>? ReasonAsked;

    public bool Enabled => app.Prefs.Bool(EnabledKey);

    /// <summary>runs, questions, definitions.</summary>
    public string View
    {
        get => app.Prefs.Text(ViewKey) is ("questions" or "definitions") and var v ? v : "runs";
        set { app.Prefs.Set(ViewKey, value); Tell(); }
    }

    public bool OldestFirst
    {
        get => app.Prefs.Text(OrderKey) == "oldest";
        set { app.Prefs.Set(OrderKey, value ? "oldest" : "newest"); Tell(); }
    }

    /// <summary>"Needs you".</summary>
    public bool WaitingOnly
    {
        get => app.Prefs.Text(ScopeKey) == "queue";
        set { app.Prefs.Set(ScopeKey, value ? "queue" : "all"); Tell(); }
    }

    public bool HideSkipped
    {
        get => app.Prefs.Bool(HideSkippedKey);
        set { app.Prefs.Set(HideSkippedKey, value); Tell(); }
    }

    /// <summary>What is typed in the filter of each view, the chosen workflow and the chosen kind.</summary>
    public string RunText { get; set { field = value; Tell(); } } = "";
    public string QuestionText { get; set { field = value; Tell(); } } = "";
    public string Workflow { get; set { field = value; Tell(); } } = "";
    public string Kind { get; set { field = value; Tell(); } } = "";

    internal WorkflowFiles? Files { get; private set; }
    internal List<WorkflowRun> Runs { get; private set; } = [];

    /// <summary>The first answer came.</summary>
    public bool RunsLoaded { get; private set; }

    /// <summary>The files could not be read: the machine does not answer.</summary>
    public bool Failed { get; private set; }

    /// <summary>The run whose story is open in its card; the run that is alone on the page.</summary>
    public string? OpenRun { get; private set; }
    public string? FocusedRun { get; private set; }

    /// <summary>The run was opened from its question: "Back to question".</summary>
    public bool FromQuestion { get; private set; }

    /// <summary>The question whose linked item is open.</summary>
    public string? LinkedItem { get; private set; }

    /// <summary>The thread that led here is of no run that is listed.</summary>
    public bool LinkProblem { get; private set; }

    /// <summary>One reason for each run, sent with whichever answer is picked.</summary>
    public Dictionary<string, string> Reasons { get; } = [];

    internal WorkflowMenus Menus => Rust.WorkflowMenus(Runs);
    internal IReadOnlyList<WorkflowRun> ShownRuns => Rust.WorkflowRunList(Runs, new WorkflowFilter(RunText, Workflow, "", false, WaitingOnly, OldestFirst));
    internal WorkflowQuestions Questions => Rust.WorkflowQuestions(Runs, new WorkflowFilter(QuestionText, Workflow, Kind, HideSkipped, false, OldestFirst));

    private void Tell() => Changed?.Invoke();

    /// <summary>Reads both, then the runs every second while the page is there.</summary>
    public async Task FollowAsync(CancellationToken stop)
    {
        try
        {
            if (Enabled) await LoadAsync();
            while (!stop.IsCancellationRequested)
            {
                await Task.Delay(1_000, stop);
                if (Enabled) await (RunsLoaded ? LoadRunsAsync() : LoadAsync());
            }
        }
        catch (OperationCanceledException) { }
    }

    public async Task LoadAsync()
    {
        var answer = await app.Core.RunAsync(Rust.WorkflowPlan(new WorkflowCall.Files()));
        Files = answer.Ok ? Rust.WorkflowFiles(answer.Body) : null;
        Failed = Files is null;
        await LoadRunsAsync(true);
    }

    private async Task LoadRunsAsync(bool tell = false)
    {
        var answer = await app.Core.RunAsync(Rust.WorkflowPlan(new WorkflowCall.Runs()));
        var list = answer.Ok ? Rust.WorkflowRuns(answer.Body) : null;
        var same = list is not null && runsBody == answer.Body;
        if (list is not null) (Runs, runsBody) = (list, answer.Body);
        RunsLoaded = true;
        if (TakeLink() || !same || tell) Tell();
    }

    private string? runsBody;

    // The chip "Workflow run" of a thread

    private string? asked;

    /// <summary>Opens the page on the run that started this thread.</summary>
    public void OpenThreadRun(string threadId)
    {
        asked = threadId;
        app.Commands.Run("workflows");
        if (RunsLoaded) _ = LoadRunsAsync(true);
    }

    private bool TakeLink()
    {
        if (asked is not { } thread) return false;
        asked = null;
        app.Prefs.Set(ViewKey, "runs");
        FocusedRun = Rust.WorkflowRunOfThread(Runs, thread);
        if (FocusedRun is not null) OpenRun = FocusedRun;
        LinkProblem = FocusedRun is null;
        return true;
    }

    // Runs

    public void ToggleRun(string id) { OpenRun = OpenRun == id ? null : id; Tell(); }
    public void Focus(string? id) { FocusedRun = id; if (id is not null) OpenRun = id; Tell(); }

    public void ReadRun(string id)
    {
        (OpenRun, FocusedRun, FromQuestion) = (id, null, true);
        View = "runs";
    }

    public void BackToQuestion()
    {
        FromQuestion = false;
        View = "questions";
    }

    public void OpenLinked(string? key) { LinkedItem = key; Tell(); }

    internal async Task ActAsync(WorkflowCall call)
    {
        var answer = await app.Core.RunAsync(Rust.WorkflowPlan(call));
        if (Rust.WorkflowCallText(call, (ushort)answer.Status, answer.Body) is { } said)
        {
            Status = said;
            // The Mac writes it in the editor only, where nobody looks at a run.
            if (call is not WorkflowCall.Start) app.Toasts.Show(Shell.ToastKind.Error, Texts.Workflow_ActionFailed, said);
        }
        await LoadRunsAsync(true);
    }

    internal Task AnswerAsync(WorkflowRun run, string choice) => ActAsync(new WorkflowCall.Answer(run.id, choice, Reasons.GetValueOrDefault(run.id)));

    /// <summary>
    /// A key of the questions: 1 to 9 answers the first one that waits, r goes to its reason, o reads its run, l opens
    /// what it is about. False: not one of them.
    /// </summary>
    public bool Key(char key, bool repeated)
    {
        if (View != "questions" || Questions.waiting.FirstOrDefault() is not { } first) return false;
        switch (key)
        {
            case 'r': ReasonAsked?.Invoke(first.run.id); return true;
            case 'o': ReadRun(first.run.id); return true;
            case 'l' when first.hasLinkedItem: OpenLinked(first.key); return true;
            case >= '1' and <= '9' when key - '1' < first.question.choices.Count:
                if (!repeated) _ = AnswerAsync(first.run, first.question.choices[key - '1']);
                return true;
            default: return false;
        }
    }

    // Definitions

    public string? Picked { get; private set; }
    public string FileName { get; set; } = "";
    public string Draft { get; set; } = "";

    /// <summary>What the last call of the editor said.</summary>
    public string Status { get; private set; } = "";

    internal WorkflowFile? Current => Files?.files.FirstOrDefault(f => f.file == Picked);
    public bool Dirty => Rust.WorkflowDraftChanged(Current, FileName, Draft);
    public string RunsText => Picked is null ? "" : Rust.WorkflowRunsText(Runs, Picked);

    /// <summary>Null: "New file". The view asks before a draft is lost.</summary>
    public void Pick(string? file)
    {
        Picked = file;
        (FileName, Draft, Status) = (file ?? "", file is null ? Rust.WorkflowTemplate() : Current?.content ?? "", "");
        Tell();
    }

    public void OpenFile(string file)
    {
        app.Prefs.Set(ViewKey, "definitions");
        Pick(file);
    }

    public void DropChanges()
    {
        (Draft, Status) = (Current?.content ?? "", "");
        Tell();
    }

    public async Task SaveAsync()
    {
        if (FileName.Trim().Length == 0) return;
        var call = new WorkflowCall.Save(FileName.Trim(), Draft);
        var answer = await app.Core.RunAsync(Rust.WorkflowPlan(call));
        Status = Rust.WorkflowCallText(call, (ushort)answer.Status, answer.Body) ?? "";
        if (answer.Ok) Picked = FileName = Rust.WorkflowFileName(FileName);
        await LoadAsync();
    }

    public async Task StartAsync()
    {
        if (Picked is { } file) await ActAsync(new WorkflowCall.Start(file));
    }

    public async Task DeleteAsync()
    {
        if (Picked is not { } file) return;
        var call = new WorkflowCall.Delete(file);
        var answer = await app.Core.RunAsync(Rust.WorkflowPlan(call));
        var said = Rust.WorkflowCallText(call, (ushort)answer.Status, answer.Body) ?? "";
        if (answer.Ok) (Picked, FileName, Draft) = (null, "", "");
        await LoadAsync();
        // The engine reads its folder a little later: the file may still be listed.
        Status = answer.Ok && Files?.files.Any(f => f.file == file) == true ? Texts.Workflow_DeletedLate : said;
        Tell();
    }
}
