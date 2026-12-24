using CommunityToolkit.Mvvm.ComponentModel;
using Fondation.App.Composer;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Approvals;

/// <summary>
/// The open question of a thread, in the drawer of the composer: one question with its options, or a form of several
/// (PendingQuestionModel, QuestionFormCard). The text of the composer answers it too. When a form is complete, what it
/// sends and which question comes next are the core's rules (<c>logic/approvals/question</c>).
/// </summary>
public sealed partial class PendingQuestion : IPendingQuestion
{
    /// <summary>A choice shows for this long before it leaves.</summary>
    internal static TimeSpan ChoiceDelay { get; set; } = TimeSpan.FromMilliseconds(200);

    private readonly AppModel app;
    private readonly Dictionary<string, UserInputDraft> drafts = [];
    private readonly HashSet<string> picked = [];

    internal PendingQuestion(AppModel app, string threadId, string requestId, ItemDetails details, List<UserInputQuestion> questions)
    {
        (this.app, ThreadId, RequestId, Questions) = (app, threadId, requestId, questions);
        Prompt = details.prompt ?? "";
        Options = details.options ?? [];
        Several = details.multiSelect == true;
        Dismissible = details.dismissible == true;
        Form = Rust.QuestionForm(questions, drafts);
    }

    public string ThreadId { get; }
    public string RequestId { get; }
    public string Prompt { get; }

    /// <summary>The options of a single question; those of a form are in its questions.</summary>
    public IReadOnlyList<string> Options { get; }

    /// <summary>Several options may be checked: nothing leaves before "Submit answer".</summary>
    public bool Several { get; }
    public bool Dismissible { get; }

    internal List<UserInputQuestion> Questions { get; }
    internal QuestionForm Form { get; private set; }
    public bool IsForm => Questions.Count > 0;

    /// <summary>The question of a form that the keys and the text of the composer answer.</summary>
    public int Active { get; private set; }
    public bool Folded { get; private set; }

    /// <summary>An answer is on its way: nothing can be changed.</summary>
    public bool Responding { get; private set; }

    /// <summary>Why the daemon did not take the answer, or "".</summary>
    public string Error { get; private set; } = "";

    /// <summary>A free field of the form has the focus: a digit is a text there.</summary>
    public bool OtherFocused { get; set; }

    public event Action? Changed;

    public bool IsOn(string option) => Several ? picked.Contains(option) : Chosen == option;

    public string? Chosen { get; private set; }

    internal UserInputDraft? DraftOf(string question) => drafts.GetValueOrDefault(question);

    public void Fold()
    {
        Folded = !Folded;
        Changed?.Invoke();
    }

    // A single question

    /// <summary>Checks an option, or chooses it: a choice leaves after a moment, if it is still the choice.</summary>
    public async Task ChooseAsync(string option)
    {
        if (Responding || !Options.Contains(option)) return;
        if (Several)
        {
            if (!picked.Remove(option)) picked.Add(option);
            Changed?.Invoke();
            return;
        }
        Chosen = option;
        Changed?.Invoke();
        await Task.Delay(ChoiceDelay);
        if (Chosen == option && !Responding && !Gone) await SendAsync(option);
    }

    /// <summary>The page shows another question or another thread.</summary>
    internal bool Gone { get; set; }

    /// <summary>What the options answer: the chosen one, or those checked in the order they are offered.</summary>
    private string? OptionAnswer => Several ? Rust.SingleQuestionAnswer([.. Options], true, [.. picked], "") : Chosen;

    private async Task<bool> SendAsync(string answer)
    {
        if (Responding) return false;
        Start();
        var result = await app.Core.DispatchJsonAsync(Rust.AnswerQuestionCommand(ThreadId, RequestId, answer, []));
        if (result.Ok) return true;
        app.Toasts.Show(ToastKind.Error, answer.Length == 0 ? Texts.Question_DismissFailed : Texts.Question_AnswerFailed, Rust.ActionFailureText((ushort)result.Status, result.Body));
        Stop("");
        return false;
    }

    /// <summary>The cross, and "Skip" of a form.</summary>
    public async Task DismissAsync()
    {
        if (Responding) return;
        if (!Dismissible) { await SendAsync(""); return; }
        Start();
        var result = await app.Core.DispatchJsonAsync(Rust.DismissQuestionsCommand(ThreadId, RequestId));
        if (Rust.QuestionAnswerFailure((ushort)result.Status, result.Body) is { } why) Stop(why);
    }

    // A form

    public void Activate(int question)
    {
        if (question == Active || question < 0 || question >= Questions.Count) return;
        Active = question;
        Changed?.Invoke();
    }

    /// <summary>The next question (1) or the one before (-1), around the ends.</summary>
    public void Step(int by) => Activate((Active + by + Questions.Count) % Questions.Count);

    public void Toggle(int question, string value)
    {
        if (Responding) return;
        var q = Questions[question];
        Active = question;
        drafts[q.id] = Rust.ToggleQuestionOption(q, DraftOf(q.id), value);
        if (!q.multiSelect) Advance(question);
        Take();
    }

    /// <summary>The free answer of a question changed.</summary>
    public void Type(int question, string text)
    {
        var q = Questions[question];
        if ((DraftOf(q.id)?.custom ?? q.initialAnswer ?? "") == text) return;
        drafts[q.id] = Rust.SetQuestionText(q, DraftOf(q.id), text);
        Active = question;
        Take();
    }

    /// <summary>Return in a free field: on to the next question that waits.</summary>
    public void Confirm(int question)
    {
        Advance(question);
        Changed?.Invoke();
    }

    private void Advance(int from)
    {
        if (Rust.NextQuestion(Questions, drafts, (uint)from) is { } next) Active = (int)next;
    }

    private void Take()
    {
        Form = Rust.QuestionForm(Questions, drafts);
        Changed?.Invoke();
    }

    public async Task SubmitFormAsync()
    {
        if (Responding || Rust.AnswerQuestionsCommand(ThreadId, RequestId, Questions, drafts) is not { } command) return;
        Start();
        var result = await app.Core.DispatchJsonAsync(command);
        if (Rust.QuestionAnswerFailure((ushort)result.Status, result.Body) is { } why) Stop(why);
    }

    /// <summary>A digit, 1 to 9: the option of that number. False: there is none, the key goes on.</summary>
    public bool Digit(int number, bool repeated = false)
    {
        if (Folded || Responding || (IsForm && OtherFocused)) return false;
        var count = IsForm ? Questions[Active].options.Count : Options.Count;
        if (number < 1 || number > count) return false;
        if (repeated) return true;
        if (IsForm) Toggle(Active, Form.questions[Active].options[number - 1].value);
        else _ = ChooseAsync(Options[number - 1]);
        return true;
    }

    // The field of the composer

    string IPendingQuestion.Placeholder
    {
        get
        {
            if (!IsForm) return Options.Count == 0 ? Texts.Question_Type : Texts.Question_TypeOwn;
            var q = Questions[Active];
            if (Questions.Count == 1 && q.header.Length == 0) return q.options.Count == 0 ? Texts.Question_Type : Texts.Question_TypeOwn;
            return (q.options.Count == 0 ? Texts.Question_TypeFor : Texts.Question_TypeAnotherFor).Fill(("name", q.header.Length == 0 ? Texts.Question_This : q.header));
        }
    }

    bool IPendingQuestion.CanSubmit(string text) => !Responding && (text.Trim().Length > 0 || (IsForm ? Form.canSubmit : OptionAnswer is not null));

    async Task<bool> IPendingQuestion.SubmitAsync(string text)
    {
        var typed = text.Trim();
        if (Responding) return false;
        if (!IsForm) return (typed.Length > 0 ? typed : OptionAnswer) is { Length: > 0 } answer && await SendAsync(answer);
        var q = Questions[Active];
        var taken = typed.Length > 0 && Form.questions[Active].allowsCustom;
        if (taken)
        {
            drafts[q.id] = Rust.SetQuestionText(q, DraftOf(q.id), typed);
            Form = Rust.QuestionForm(Questions, drafts);
        }
        if (Form.canSubmit) await SubmitFormAsync();
        else
        {
            // Not answered yet itself, the active question stays.
            Advance(Active);
            Changed?.Invoke();
        }
        return taken;
    }

    private void Start()
    {
        (Responding, Error) = (true, "");
        Changed?.Invoke();
    }

    private void Stop(string why)
    {
        (Responding, Error) = (false, why);
        Changed?.Invoke();
    }
}

/// <summary>Finds the question that waits in the open thread and gives it to the composer.</summary>
public sealed class QuestionWatch
{
    private readonly AppModel app;
    private readonly ComposerViewModel? composer;

    private readonly ThreadPageViewModel page;

    /// <param name="page">Another page than the open thread: a side chat.</param>
    public QuestionWatch(AppModel app, ComposerViewModel? composer, ThreadPageViewModel? page = null)
    {
        (this.app, this.composer, this.page) = (app, composer, page ?? app.Shell.Thread);
        this.page.Updated += Look;
        app.Facts.Changed += Look;
        Look();
    }

    public PendingQuestion? Current { get; private set; }

    public event Action? Changed;

    /// <summary>The last question without an answer, while its run waits for it: one of a run that stopped is not shown.</summary>
    private void Look()
    {
        if (page.ThreadId is not { } id || page.Thread is not { status: "awaiting_input" } thread
            || app.Core.Timeline(id).LastOrDefault(i => i.Type == "user_input_request" && i.Details is { answer: null, requestId: not null }) is not { Details: { } details } item || item.RunId != (thread.runId ?? ""))
        {
            Give(null);
            return;
        }
        if (Current?.RequestId == details.requestId && Current?.ThreadId == id) return;
        Give(new PendingQuestion(app, id, details.requestId!, details, Questions(details)));
    }

    private static List<UserInputQuestion> Questions(ItemDetails d) =>
        [.. (d.questions ?? []).Select(q => new UserInputQuestion(q.id, q.header, q.question, [.. q.options.Select(o => new UserInputOption(o.label, o.description, o.value, o.preview))],
            q.multiSelect, (int?)q.minSelections, q.allowCustomAnswer, q.initialAnswer, q.required))];

    private void Give(PendingQuestion? next)
    {
        if (next is null && Current is null) return;
        if (Current is { } before)
        {
            before.Gone = true;
            before.Changed -= Tell;
        }
        Current = next;
        if (next is not null) next.Changed += Tell;
        if (composer is not null) composer.Question = next;
        Changed?.Invoke();
    }

    /// <summary>The button and the placeholder of the composer follow what is chosen.</summary>
    private void Tell() => composer?.QuestionChanged();
}
