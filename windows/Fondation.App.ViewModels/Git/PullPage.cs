using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Git;

/// <summary>A comment on a line, kept until the review is sent.</summary>
internal sealed record PendingComment(ReviewLine Line, string Body);

/// <summary>
/// The page of a pull request: what it shows, what is being written, and every write with its question
/// (PullRequestDetailPage). The diff is in <see cref="Code"/>, the tour in <see cref="Guide"/>. Lives on the UI thread.
/// </summary>
internal sealed class PullPage
{
    private static readonly TimeSpan Pace = TimeSpan.FromSeconds(60);
    private readonly AppModel app;
    private int threadComments = 20;
    private string? pullRefs, issueRefs;
    private bool refsAsked;

    public PullPage(AppModel app, ForgeModel forge, RepoModel repo, ActivityPullRequest row)
    {
        (this.app, Forge, Repo, Row) = (app, forge, repo, row);
        Code = new PullCode(app, this);
        Guide = new PullGuide(app, forge, row.projectId, row.number);
        ComposerText = "";
    }

    public ForgeModel Forge { get; }
    public RepoModel Repo { get; }

    /// <summary>As the list had it: drawn until the detail is there.</summary>
    public ActivityPullRequest Row { get; }
    public ulong Number => Row.number;
    public string Project => Row.projectId;
    public PullCode Code { get; }
    public PullGuide Guide { get; }

    public DeskPull? Detail { get; private set; }
    public string? MetaJson { get; private set; }
    public IReadOnlyList<PullThread> Threads { get; private set; } = [];
    public DeskStack? Stack { get; private set; }

    /// <summary>"loading", "failed", or "".</summary>
    public string StackState { get; private set; } = "";
    public string Error { get; private set; } = "";
    public bool Loading { get; private set; }
    public bool Busy { get; private set; }
    public ForgeBanner? Banner { get; private set; }

    /// <summary>summary, code, timeline, guide.</summary>
    public string Tab { get; private set; } = "summary";

    /// <summary>What changed: the views draw their part again.</summary>
    public event Action? Changed;

    /// <summary>A question over the window.</summary>
    public event Action<ForgeAsk>? Asked;

    /// <summary>A write was done: the list reads itself again.</summary>
    public event Action? Written;

    /// <summary>The page is left: a thread opens in its place.</summary>
    public event Action? Left;

    public string Title => Detail?.pull.title ?? Row.title;
    public string Url => Detail?.pull.url ?? Row.url;
    public string Head => Detail?.pull.headRef ?? Row.headRef;
    public string Base => Detail?.pull.baseRef ?? Row.baseRef;
    public string Author => Detail?.pull.author ?? Row.author;
    public bool IsOpen => Detail?.isOpen ?? Row.state.Equals("OPEN", StringComparison.OrdinalIgnoreCase);
    public bool IsDraft => Detail?.pull.isDraft ?? Row.isDraft;
    public PullStatus Status => Detail?.status ?? Rust.PullStatus(Row.state, Row.isDraft).status;
    public bool GuidesOn => Forge.GuidesOn;

    /// <summary>The base is the branch of another one: "Stacked on x".</summary>
    public string BaseTip => Stack?.layers.Exists(l => l.headRef == Base) == true ? Texts.Pull_StackedOn.Fill(("base", Base)) : Base;

    public void Show(string tab)
    {
        Tab = tab;
        // A guide quotes the whole pull request, not the commit that was being read.
        if (tab == "guide" && Code.Commit is not null) Code.Choose(null);
        if (tab is "code" or "guide") _ = Code.LoadAsync(false);
        Tell();
    }

    public void Say(ForgeBanner? banner)
    {
        Banner = banner;
        Tell();
    }

    public void Tell() => Changed?.Invoke();

    public async Task LoadAsync()
    {
        if (Loading) return;
        Loading = true;
        Tell();
        var answer = await Forge.DetailAsync(Project, Number, false);
        if (answer.Ok)
        {
            try
            {
                Detail = await Task.Run(() => Rust.DeskPull(answer.Body));
                Error = "";
            }
            catch (LogicException e) { Error = e.Message; }
        }
        else Error = ForgeModel.Failure(answer);
        Loading = false;
        Tell();
        if (Error.Length > 0 || Detail is null) return;
        // One after the other, as the host counts what is asked of it.
        var meta = await app.Core.RunAsync(Rust.MobileForgePlan(Project, new MobileForgeCall.CommentMeta(Number)));
        if (meta.Status == 200) MetaJson = meta.Body;
        await LoadThreadsAsync();
        await LoadStackAsync();
    }

    public async Task LoadThreadsAsync()
    {
        var answer = await app.Core.RunAsync(Rust.MobileForgePlan(Project, new MobileForgeCall.ReviewThreads(Number, (uint)threadComments)));
        try { Threads = answer.Status == 200 ? Rust.PullThreads(answer.Body, Shell.ThreadBannersViewModel.Now) : []; }
        catch (LogicException) { Threads = []; }
        Tell();
    }

    public Task LoadMoreCommentsAsync()
    {
        threadComments = 100;
        return LoadThreadsAsync();
    }

    public async Task LoadStackAsync()
    {
        StackState = "loading";
        var answer = await Forge.ListAsync(ActivityListKind.PullRequests, "open", 100);
        try
        {
            StackState = answer.Ok ? "" : "failed";
            if (answer.Ok) Stack = Rust.DeskStack(answer.Body, Project, Number);
        }
        catch (LogicException) { StackState = "failed"; }
        Tell();
    }

    /// <summary>While a review is under way the head may move: read again every minute.</summary>
    public async Task WatchAsync(CancellationToken stop)
    {
        try
        {
            while (true)
            {
                await Task.Delay(Pace, stop);
                if (ReviewHead is not null && !Busy) await LoadAsync();
            }
        }
        catch (OperationCanceledException) { }
    }

    // Writes

    /// <summary>Does it, says it, and reads everything again.</summary>
    public async Task<bool> RunAsync(ForgeAction action, string done, Action? then = null)
    {
        if (Busy) return false;
        Busy = true;
        Tell();
        var why = await Forge.ActAsync(Project, Number, action);
        Busy = false;
        if (why is not null)
        {
            Say(new(why, true));
            return false;
        }
        then?.Invoke();
        Say(new(done, false));
        Written?.Invoke();
        await LoadAsync();
        if (Code.Loaded) await Code.LoadAsync(true);
        return true;
    }

    private (string, object) N => ("number", Number);

    private void Ask(string title, string message, string confirm, Func<string, Task> run, bool destructive = false, string placeholder = "") =>
        Asked?.Invoke(new(title, message, confirm, run, destructive, placeholder));

    private void Ask(string title, string message, string confirm, ForgeAction action, string done, bool destructive = false, Action? then = null) =>
        Ask(title, message, confirm, _ => RunAsync(action, done, then), destructive);

    public void AskMerge(string? method = null)
    {
        if (method is not null) Forge.MergeMethod = method;
        var way = method ?? Forge.MergeMethod;
        Ask(Texts.Pull_MergeTitle.Fill(N), Texts.Pull_MergeText.Fill(("method", Rust.MergeMethodLabel(way)), ("base", Base)), Texts.Pull_MergeNow,
            new ForgeAction.PrMerge(way, false, Detail?.pull.headOid), Texts.Pull_Merged);
    }

    public void AskApprove() => Ask(Texts.Pull_ApproveTitle.Fill(N), Texts.Pull_ApproveText, Texts.Pull_Approve,
        text => RunAsync(new ForgeAction.PrReview("approve", text.Trim(), [], null), Texts.Pull_ApprovedDone.Fill(N)), placeholder: Texts.Pull_OptionalMessage);

    public void AskReady(bool ready)
    {
        if (ready) Ask(Texts.Pull_ReadyTitle.Fill(N), Texts.Pull_ReadyText, Texts.Pull_Ready, new ForgeAction.PrReady(), Texts.Pull_ReadyDone);
        else Ask(Texts.Pull_DraftTitle.Fill(N), Texts.Pull_DraftText, Texts.Pull_ToDraft, new ForgeAction.PrConvertToDraft(), Texts.Pull_DraftDone);
    }

    public void AskClose(bool withComment = false)
    {
        var comment = withComment && Comment.Length > 0 ? Comment : null;
        Ask(Texts.Pull_CloseTitle.Fill(N), Texts.Pull_CloseText + (comment is null ? "" : Texts.Pull_CommentFirst), Texts.Pull_CloseButton,
            new ForgeAction.PrClose(comment), Texts.Pull_Closed.Fill(N), true, () => ComposerText = "");
    }

    public void AskReopen() => Ask(Texts.Pull_ReopenTitle.Fill(N), Texts.Pull_ReopenText, Texts.Pull_Reopen, new ForgeAction.PrReopen(), Texts.Pull_ReopenedDone);

    public void AskReopenWithComment()
    {
        var body = Comment;
        Ask(Texts.Pull_ReopenCommentTitle.Fill(N), Texts.Pull_ReopenCommentText, Texts.Pull_Reopen, async _ =>
        {
            if (await RunAsync(new ForgeAction.PrComment(body), Texts.Pull_CommentPosted, () => ComposerText = "")) await RunAsync(new ForgeAction.PrReopen(), Texts.Pull_Reopened.Fill(N));
        });
    }

    public void AskDeleteBranch() => Ask(Texts.Pull_DeleteBranchTitle.Fill(("branch", Head)),
        Texts.Pull_DeleteBranchText.Fill(("branch", Head), ("repository", Detail?.repository ?? Texts.Pull_TheRepository)), Texts.Pull_DeleteBranch,
        new ForgeAction.PrDeleteBranch(Head), Texts.Pull_BranchDeleted.Fill(("branch", Head)), true);

    public void AskAutoMerge(bool on)
    {
        var method = Forge.MergeMethod;
        if (on) Ask(Texts.Pull_AutoOnTitle.Fill(N), Texts.Pull_AutoOnText.Fill(N, ("method", Rust.MergeMethodLabel(method))), Texts.Pull_AutoOn, new ForgeAction.PrAutoMerge(method, true), Texts.Pull_AutoOnDone);
        else Ask(Texts.Pull_AutoOffTitle.Fill(N), Texts.Pull_AutoOffText.Fill(N), Texts.Pull_AutoOff, new ForgeAction.PrAutoMerge(method, false), Texts.Pull_AutoOffDone);
    }

    public void AskUpdate(bool rebase)
    {
        var action = new ForgeAction.PrUpdateBranch(rebase, Detail?.pull.headOid);
        if (rebase) Ask(Texts.Pull_RebaseTitle.Fill(N), Texts.Pull_RebaseText.Fill(("base", Base)), Texts.Pull_Rebase, action, Texts.Pull_Updated);
        else Ask(Texts.Pull_UpdateTitle.Fill(N, ("base", Base)), Texts.Pull_UpdateText.Fill(("base", Base)), Texts.Pull_Update, action, Texts.Pull_Updated);
    }

    public void AskApproveWorkflows()
    {
        var runs = Detail?.approvalRuns ?? [];
        Ask(Texts.Pull_WorkflowsTitle, (runs.Count == 1 ? Texts.Pull_WorkflowsOne : Texts.Pull_WorkflowsMany).Fill(("count", runs.Count)), Texts.Pull_WorkflowsRun, async _ =>
        {
            foreach (var run in runs) if (!await RunAsync(new ForgeAction.PrApproveWorkflow(run), Texts.Pull_WorkflowsDone)) return;
        });
    }

    public Task AllowEditsAsync(bool on) => RunAsync(new ForgeAction.PrMaintainerEdits(on), on ? Texts.Pull_MaintainersOn : Texts.Pull_MaintainersOff);

    public Task RevertAsync() => RunAsync(new ForgeAction.PrRevert(), Texts.Pull_Reverted);

    public async Task<bool> SaveTitleAsync(string title)
    {
        title = title.Trim();
        if (title.Length == 0) return false;
        return title == Title || await RunAsync(new ForgeAction.PrEditTitle(title), Texts.Pull_TitleDone);
    }

    public Task<bool> SaveBodyAsync(string body) => RunAsync(new ForgeAction.PrEditBody(body), Texts.Pull_BodyDone);

    public async Task ChangeLabelsAsync(IReadOnlyCollection<string> next)
    {
        var change = Rust.ForgeChange([.. Detail?.pull.labels.Select(l => l.name) ?? []], [.. next]);
        if (change.add.Count + change.remove.Count > 0) await RunAsync(new ForgeAction.PrEditMeta(change.add, change.remove, []), Texts.Pull_LabelsDone);
    }

    public Task RequestReviewAsync(string login) => RunAsync(new ForgeAction.PrEditMeta([], [], [login]), Texts.Pull_ReviewRequested.Fill(("login", login)));

    public async Task TakeBackAsync(string login)
    {
        Busy = true;
        Tell();
        var why = await Forge.ActAsync(Project, Number, new ForgeAction.PrRemoveReviewers([login]));
        Busy = false;
        Say(why is null ? new(Texts.Pull_TakenBack.Fill(("login", login)), false) : new(Texts.Pull_TakeBackFailed.Fill(("login", login)), true));
        if (why is null) await LoadAsync();
    }

    // Pickers

    private IReadOnlyList<ForgeLabel>? labels;
    private IReadOnlyList<string>? people;

    /// <summary>The labels of the repository; empty when they cannot be read.</summary>
    public async Task<IReadOnlyList<ForgeLabel>> LabelsAsync()
    {
        if (labels is not null) return labels;
        var answer = await app.Core.RunAsync(Rust.ForgeLabelsPlan(Project));
        return labels = answer.Json is { } json ? ForgeReads.Labels(json) : [];
    }

    /// <summary>Those the host lets review; empty when they cannot be read.</summary>
    public async Task<IReadOnlyList<string>> PeopleAsync() => people ??= await ForgeReads.PeopleAsync(Forge, Project);

    /// <summary>The people of the page, without the author of the pull request.</summary>
    public IReadOnlyList<string> Candidates(IReadOnlyList<string> assignable) =>
        Rust.ReviewCandidates([.. Detail?.pull.comments.Select(c => c.author) ?? [], .. Detail?.pull.reviewers.Select(r => r.login) ?? []], [.. assignable], Author);

    // Comments

    public bool ShowBots { get; set { field = value; Tell(); } } = true;
    public bool ShowResolved { get; set { field = value; Tell(); } }
    public bool NewestFirst { get; set { field = value; Tell(); } }

    public IReadOnlyList<DeskComment> Comments => Detail is { } d ? Rust.DeskComments(d.pull.comments, MetaJson, ShowBots, ShowResolved, NewestFirst) : [];

    public bool TimelineNewest
    {
        get => app.Prefs.Bool("activity.pr.timelineNewest");
        set { app.Prefs.Set("activity.pr.timelineNewest", value); Tell(); }
    }

    public IReadOnlyList<DeskTimelineRow> Timeline => Detail is { } d ? Rust.DeskTimeline(d.pull.timeline, MetaJson, TimelineNewest) : [];

    public async Task ReactAsync(ulong comment, string reaction)
    {
        var why = await Forge.CallAsync(Rust.MobileForgePlan(Project, new MobileForgeCall.ReactToComment(comment, reaction)), Texts.Pull_ReactFailed);
        Say(why is null ? new(Texts.Pull_Reacted, false) : new(Texts.Pull_ReactFailedWhy.Fill(("error", why)), true));
    }

    public async Task<bool> SaveCommentAsync(ulong comment, string body)
    {
        var why = await Forge.CallAsync(Rust.MobileForgePlan(Project, new MobileForgeCall.EditComment(comment, body)), Texts.Pull_CommentNotSaved);
        Say(why is null ? new(Texts.Pull_CommentDone, false) : new(Texts.Pull_CommentNotSavedWhy.Fill(("error", why)), true));
        if (why is null) await LoadAsync();
        return why is null;
    }

    public void Quote(string author, string body)
    {
        Forge.AddToChat(Rust.QuoteForgeComment(Number, author, body));
        Say(new(Texts.Pull_AddedToChat, false));
    }

    // Review threads

    /// <summary>Null when it worked, else why not: it shows in the card.</summary>
    public async Task<string?> ReplyAsync(PullThread thread, string text)
    {
        var why = await Forge.CallAsync(Rust.MobileForgePlan(Project, new MobileForgeCall.ReviewThreadAction(thread.id, "reply", text)), Texts.Review_ReplyFailed);
        if (why is not null) return why;
        Say(new(Texts.Review_Replied, false));
        await LoadThreadsAsync();
        return null;
    }

    public async Task ToggleResolvedAsync(PullThread thread)
    {
        var why = await Forge.CallAsync(Rust.MobileForgePlan(Project, new MobileForgeCall.ReviewThreadAction(thread.id, thread.resolved ? "unresolve" : "resolve", "")), Texts.Review_UpdateFailed);
        Say(why is null ? new(thread.resolved ? Texts.Review_Reopened : Texts.Review_Resolved, false) : new(Texts.Review_UpdateFailedWhy.Fill(("error", why)), true));
        if (why is null) await LoadThreadsAsync();
    }

    public async Task<string?> EditThreadCommentAsync(ulong comment, string body)
    {
        var why = await Forge.CallAsync(Rust.MobileForgePlan(Project, new MobileForgeCall.EditReviewComment(comment, body)), Texts.Pull_CommentNotSaved);
        if (why is not null) return why;
        Say(new(Texts.Pull_CommentDone, false));
        await LoadThreadsAsync();
        return null;
    }

    /// <summary>The account of the machine: its own comments can be changed.</summary>
    public string Viewer => MetaJson is { } json && new CoreAnswer(200, json).Json is { } meta && meta.TryGetProperty("viewer", out var v) ? v.GetString() ?? "" : "";

    // The composer: a comment, or a review

    public bool ComposerOpen { get; set { field = value; Tell(); } } = true;
    public string ComposerText { get; set; }
    public string Comment => ComposerText.Trim();

    /// <summary>A comment (false) or a review.</summary>
    public bool Reviewing
    {
        get;
        set
        {
            field = value;
            if (value) ReviewHead ??= Detail?.pull.headOid;
            Tell();
        }
    }

    /// <summary>comment, approve, request_changes.</summary>
    public string Verdict { get; set { field = value; Tell(); } } = "comment";

    public List<PendingComment> Pending { get; } = [];

    /// <summary>The line a comment is being written on.</summary>
    public ReviewLine? DraftLine { get; private set; }

    /// <summary>The head the review started on.</summary>
    public string? ReviewHead { get; private set; }

    /// <summary>"New commits were pushed", or "".</summary>
    public string StaleReview => ReviewHead is { } mine && Detail?.pull.headOid is { } now && mine != now ? Texts.Pull_StaleReview.Fill(("sha", Rust.ShortSha(mine))) : "";

    public void ReviewLatest()
    {
        ReviewHead = Detail?.pull.headOid;
        Tell();
    }

    /// <summary>"Finish review" shows: something waits to be sent.</summary>
    public bool CanFinish => IsOpen && Reviewing && (Pending.Count > 0 || Comment.Length > 0);

    public bool CanSubmit => !Busy && (Verdict == "approve" || Comment.Length > 0 || Pending.Count > 0);

    public void FinishReview()
    {
        ComposerOpen = true;
        Reviewing = true;
        Show("summary");
    }

    public void StartDraft(string path, DiffCell line)
    {
        DraftLine = Rust.ReviewLine(path, line);
        Tell();
    }

    public void CancelDraft()
    {
        DraftLine = null;
        Tell();
    }

    public void AddDraft(string body)
    {
        if (DraftLine is not { } line || body.Trim().Length == 0) return;
        Pending.Add(new(line, body.Trim()));
        DraftLine = null;
        Reviewing = true;
    }

    public void Discard(PendingComment? one = null)
    {
        if (one is null) Pending.Clear(); else Pending.Remove(one);
        Tell();
    }

    public Task SubmitCommentAsync() => Comment.Length == 0 ? Task.CompletedTask : RunAsync(new ForgeAction.PrComment(Comment), Texts.Pull_CommentPosted, () => ComposerText = "");

    public async Task SubmitReviewAsync()
    {
        if (!CanSubmit) return;
        var sent = Pending.ToList();
        var action = new ForgeAction.PrReview(Verdict, Comment, [.. sent.Select(p => new ForgeLineComment(p.Line.path, p.Line.line, p.Line.side, p.Body))],
            sent.Count == 0 ? null : ReviewHead ?? Detail?.pull.headOid);
        void Clear()
        {
            ComposerText = "";
            Pending.RemoveAll(sent.Contains);
            ReviewHead = null;
        }
        if (Verdict == "comment") { await RunAsync(action, Texts.Pull_ReviewSubmitted, Clear); return; }
        Ask((Verdict == "approve" ? Texts.Pull_ApproveTitle : Texts.Pull_RequestTitle).Fill(N), Texts.Pull_ReviewText, Texts.Pull_SubmitReview,
            _ => RunAsync(action, Texts.Pull_ReviewSubmitted, Clear));
    }

    /// <summary>What completes the last word of the composer. The first <c>#</c> reads the numbers of the project.</summary>
    public IReadOnlyList<DeskSuggestion> Suggestions()
    {
        if (ComposerText.Contains('#') && !refsAsked)
        {
            refsAsked = true;
            _ = ReadRefsAsync();
        }
        var people = Detail is { } d ? d.pull.comments.Select(c => c.author).Concat(d.pull.reviewers.Select(r => r.login)).Append(d.pull.author) : [];
        return Rust.DeskSuggestions(ComposerText, [.. people], Project, pullRefs, issueRefs);
    }

    private async Task ReadRefsAsync()
    {
        var pulls = await Forge.ListAsync(ActivityListKind.PullRequests, "all", 50);
        var issues = await Forge.ListAsync(ActivityListKind.Issues, "all", 50);
        (pullRefs, issueRefs) = (pulls.Ok ? pulls.Body : null, issues.Ok ? issues.Body : null);
        Tell();
    }

    // The stack

    public string StackNote => StackState switch
    {
        "loading" => Texts.Stack_Checking,
        "failed" => Texts.Stack_Failed,
        _ when Stack is not { layers.Count: > 1 } => Texts.Stack_Gone,
        _ => Texts.Stack_Of.Fill(("count", Stack!.layers.Count)),
    };

    public string StackBase => Stack?.layers.FirstOrDefault()?.baseRef ?? "main";

    /// <summary>The layers from the bottom to this one.</summary>
    public IReadOnlyList<DeskStackLayer> StackThrough => Stack is { } s ? [.. s.layers.Take((int)s.position)] : [];

    public Task AskStackMergeAsync() => AskStackAsync(Texts.Stack_Merge, Texts.Stack_Merge, Texts.Stack_MergeText.Fill(("count", StackThrough.Count), ("base", StackBase)), StackThrough, true,
        head => new ForgeAction.PrMerge(Forge.MergeMethod, false, head));

    public Task AskStackAutoAsync() => AskStackAsync(Texts.Stack_Auto, Texts.Stack_Auto, Texts.Stack_AutoText.Fill(N, ("base", StackBase), ("method", Rust.MergeMethodLabel(Forge.MergeMethod))), StackThrough, false,
        _ => new ForgeAction.PrAutoMerge(Forge.MergeMethod, true));

    public Task AskStackRebaseAsync() => AskStackAsync(Texts.Stack_RebaseTitle.Fill(("count", Stack?.layers.Count ?? 0)), Texts.Stack_Rebase, Texts.Stack_RebaseText, Stack?.layers ?? [], true,
        head => new ForgeAction.PrUpdateBranch(true, head));

    public Task AskStackCancelAsync() => AskStackAsync(Texts.Stack_Cancel, Texts.Stack_Cancel, Texts.Stack_CancelText, Stack?.layers ?? [], false, _ => new ForgeAction.PrAutoMerge(Forge.MergeMethod, false));

    /// <summary>The heads are read when the question opens: a layer that moves in between is refused.</summary>
    private async Task AskStackAsync(string title, string name, string message, IReadOnlyList<DeskStackLayer> layers, bool heads, Func<string?, ForgeAction> action)
    {
        var known = new Dictionary<ulong, string>();
        if (heads)
        {
            foreach (var l in layers)
            {
                var read = await Forge.DetailAsync(Project, l.number, false);
                try { if (read.Ok && Rust.ForgePullRequest(read.Body).pullRequest.headOid is { } head) known[l.number] = head; }
                catch (LogicException) { }
            }
        }
        Ask(title.TrimEnd('?') + "?", message, name, async _ =>
        {
            Busy = true;
            Tell();
            string? failure = null;
            foreach (var l in layers)
            {
                if (await Forge.ActAsync(Project, l.number, action(known.GetValueOrDefault(l.number))) is not { } why) continue;
                failure = $"#{l.number}: {why}";
                break;
            }
            Busy = false;
            Say(failure is null ? new(Texts.Stack_Done.Fill(("title", name)), false) : new(failure, true));
            if (failure is null) await LoadAsync();
        });
    }

    // Threads of the app

    private DeskPullRef Ref => new(Number, Title, Url, Head, Base);

    private async Task StartAsync(DeskAsk ask, string? done = null)
    {
        var thread = Rust.DeskAsk(ask, Ref);
        var why = await Forge.StartThreadAsync(Project, thread.title, thread.message);
        // The Mac says nothing when most of these fail.
        if (why is not null) Say(new(why, true));
        else if (done is not null) Say(new(done, false));
    }

    public void AskQuestion() => Leave(new DeskAsk.Question());

    public void AskAboutStop(int stop, string title, string question) => Leave(new DeskAsk.GuideStop((uint)stop, title, question));

    private void Leave(DeskAsk ask)
    {
        Left?.Invoke();
        Forge.Draft(Project, Rust.DeskAsk(ask, Ref).message);
    }

    public Task ExplainAsync() => StartAsync(new DeskAsk.Explain());
    public Task ResolveConflictsAsync() => StartAsync(new DeskAsk.Conflicts(), Texts.Pull_ConflictsHanded);
    public Task FixAsync(string place, string text) => StartAsync(new DeskAsk.Fix(place, text));

    public void AskWorktree() => Ask(Texts.Pull_WorktreeTitle.Fill(N), Texts.Pull_WorktreeText.Fill(("head", Row.headRef), ("project", Row.projectName)), Texts.Pull_CheckOut, async _ =>
    {
        var why = await Forge.StartThreadAsync(Project, $"#{Number} {Title}", "", Row.headRef);
        if (why is not null) { Say(new(Texts.PickPull_CheckoutFailed.Fill(("error", why)), true)); return; }
        Left?.Invoke();
        if (Forge.LastThread is { } id) app.Shell.Open(id);
    });

    public void AskCheckout() => Ask(Texts.Pull_HereTitle.Fill(N), Texts.Pull_HereText.Fill(N, ("project", Row.projectName)), Texts.Pull_CheckOut,
        async _ => { if (await RunAsync(new ForgeAction.PrCheckout(), Texts.Pull_CheckedOut.Fill(N))) await Repo.RefreshAsync(); });

    public void CopyCheckout() => Copy(Detail?.pull.checkoutCommand ?? $"gh pr checkout {Number}", Texts.Pull_CommandCopied, Texts.Pull_CommandNotCopied);
    public void CopyNumber() => Copy($"#{Number}", Texts.Pull_NumberCopied, Texts.Pull_NumberNotCopied);
    public void CopyBranch() => Copy(Head, Texts.Pull_BranchCopied, "");
    public void CopyLink() => app.Copy(Url, "");
    public void Open() => app.OpenLink(Url);
    public void OpenRepository() => app.OpenLink(Detail?.repositoryUrl ?? Url.Split("/pull/")[0]);
    public void OpenLink(string url) => app.OpenLink(url);

    private void Copy(string text, string done, string failed) => Say(app.Copy(text, "") ? new(done, false) : failed.Length > 0 ? new(failed, true) : null);
}
