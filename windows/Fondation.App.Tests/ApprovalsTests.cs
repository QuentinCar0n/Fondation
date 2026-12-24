using System.Runtime.CompilerServices;
using System.Text.Json;
using Fondation.App.Approvals;
using Fondation.App.Composer;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;
using Xunit;
using TimelineEntry = Fondation.App.Core.TimelineEntry;

namespace Fondation.App.Tests;

/// <summary>The requests of a thread on a fake daemon: what each answer sends, and what stays when it is refused.</summary>
public sealed class ApprovalsTests : IDisposable
{
    private readonly TestApp app = new();
    private readonly TempFolder temp = new();
    private readonly ComposerViewModel composer;
    private readonly ApprovalsModel model;

    public ApprovalsTests()
    {
        PendingQuestion.ChoiceDelay = TimeSpan.FromMilliseconds(5);
        app.Core.Routes["GET /api/providers"] = _ => new(200, "[]");
        composer = new ComposerViewModel(app.Model, new ProviderBook(app.Core, a => a()), a => a(), temp.Path);
        model = new ApprovalsModel(app.Model, composer);
        Give("running");
        app.Core.Go(CoreConnection.Online);
        app.Model.Shell.Open("a");
        app.Core.Requests.Clear();
    }

    public void Dispose()
    {
        app.Dispose();
        temp.Dispose();
    }

    private void Give(string status, string run = "r1")
    {
        var view = new ThreadView("a", "p1", "Thread a", status, 1000) with { runId = run };
        app.Give(new ThreadInfo("a", "p1", "Thread a", status, 1000) { Full = view });
    }

    private static ItemDetails Details(Func<ItemDetails, ItemDetails> with) => with((ItemDetails)RuntimeHelpers.GetUninitializedObject(typeof(ItemDetails)));

    private PendingQuestion Ask(Func<ItemDetails, ItemDetails> with, string id = "q1")
    {
        app.Core.Give("a", new TimelineEntry("i_" + id, 3, TimelineRole.Question, "", false) { RunId = "r1", Details = Details(d => with(d) with { requestId = id }) });
        Give("awaiting_input");
        return model.Questions.Current!;
    }

    private static ItemQuestion Q(string id, string header, string[] options, bool several = false, uint? least = null, bool? required = null) =>
        new(id, header, $"About {id}?", [.. options.Select(o => new ItemQuestionOption(o, null, null, null))], several, least, null, null, required);

    private JsonElement Command() => JsonDocument.Parse(app.Core.Requests.Last(r => r.StartsWith("POST /api/dispatch ", StringComparison.Ordinal))["POST /api/dispatch ".Length..]).RootElement.GetProperty("command");
    private int Sent => app.Core.Requests.Count(r => r.StartsWith("POST /api/dispatch", StringComparison.Ordinal));
    private void Refuse(int status, string body) => app.Core.Routes["POST /api/dispatch"] = _ => new(status, body);
    private Toast Toast => Assert.Single(app.Model.Toasts.Toasts);

    [Theory]
    [InlineData(nameof(ApprovalVerb.Allow), "\"approve_once\"")]
    [InlineData(nameof(ApprovalVerb.AllowSession), "\"approve_session\"")]
    [InlineData(nameof(ApprovalVerb.NotNow), """{"deny":{"feedback":null}}""")]
    [InlineData(nameof(ApprovalVerb.DeclineWithNote), """{"deny":{"feedback":"use the test data"}}""")]
    public async Task An_approval_sends_the_decision_of_its_verb(string name, string decision)
    {
        var verb = Enum.Parse<ApprovalVerb>(name);
        Assert.True(await model.Requests.ApproveAsync("a", "req", verb, "  use the test data "));
        if (verb == ApprovalVerb.NotNow) await model.Requests.ApproveAsync("a", "req", verb);
        var c = Command();
        Assert.Equal(("respond_approval", "a", "req"), (c.GetProperty("type").GetString(), c.GetProperty("thread_id").GetString(), c.GetProperty("request_id").GetString()));
        Assert.Equal(decision, c.GetProperty("decision").GetRawText());
    }

    [Fact]
    public async Task A_report_leaves_only_with_an_answer()
    {
        Assert.True(await model.Requests.AnswerFeedbackAsync("a", "fbr", false, true));
        var c = Command();
        Assert.Equal(("respond_feedback", "fbr", "decline"), (c.GetProperty("type").GetString(), c.GetProperty("request_id").GetString(), c.GetProperty("response").GetString()));
        Assert.True(await model.Requests.AnswerFeedbackAsync("a", "fbr", true, false));
        Assert.NotEqual("decline", Command().GetProperty("response").GetString());
    }

    [Fact]
    public async Task A_refused_answer_says_so()
    {
        Refuse(409, "the request is closed");
        Assert.False(await model.Requests.ApproveAsync("a", "req", ApprovalVerb.Allow));
        Assert.Equal("Couldn't approve the request", Toast.Title);
        Assert.Contains("the request is closed", Toast.Description);
        Assert.False(await model.Requests.ApproveAsync("a", "req", ApprovalVerb.NotNow));
        Assert.Equal("Couldn't decline the request", app.Model.Toasts.Toasts[1].Title);
        Assert.False(await model.Requests.DecidePlanAsync("a", "i1", false));
        Assert.Equal("Couldn't send your feedback", app.Model.Toasts.Toasts[2].Title);
    }

    [Fact]
    public async Task A_plan_is_approved_or_sent_back()
    {
        await model.Requests.DecidePlanAsync("a", "i1", true);
        Assert.True(Command().GetProperty("approved").GetBoolean());
        await model.Requests.DecidePlanAsync("a", "i1", false);
        Assert.Equal("Adjust the plan", Command().GetProperty("feedback").GetString());
    }

    [Fact]
    public async Task A_secret_goes_once_to_its_own_route()
    {
        app.Core.Routes["POST /api/threads/a/requests/s1/secret"] = _ => new(200, "{}");
        SecretCard Card(string fields) => Rust.SecretCard($$"""{"type":"secret_request","request_id":"s1","label":"Token","fields":{{fields}}}""", null)!;
        Assert.True(await model.Requests.SaveSecretAsync("a", Card("[]"), new() { [""] = "hush" }));
        Assert.EndsWith("""{"answer":{"type":"save","secret":"hush"}}""", app.Core.Requests[^1]);
        Assert.True(await model.Requests.SaveSecretAsync("a", Card("""[{"name":"user","label":"User","secret":false}]"""), new() { ["user"] = "me" }));
        Assert.EndsWith("""{"answer":{"type":"save","values":{"user":"me"}}}""", app.Core.Requests[^1]);
        Assert.True(await model.Requests.DeclineSecretAsync("a", "s1"));
        Assert.EndsWith("""{"answer":{"type":"decline"}}""", app.Core.Requests[^1]);
        // Never in a log.
        Assert.DoesNotContain(app.Log, l => l.Contains("hush"));
    }

    [Fact]
    public async Task A_choice_leaves_after_a_moment_and_only_once()
    {
        var q = Ask(d => d with { prompt = "Which one?", options = ["Red", "Blue"] });
        Assert.Equal("Type your own answer", composer.Placeholder);
        Assert.True(q.Digit(2));
        Assert.False(q.Digit(3));
        await Task.Delay(100);
        Assert.Equal(("respond_user_input", "Blue"), (Command().GetProperty("type").GetString(), Command().GetProperty("answer").GetString()));
        Assert.True(q.Responding);
        await q.ChooseAsync("Red");
        Assert.Equal(1, Sent);
        // The daemon closes it.
        Give("running");
        Assert.Null(model.Questions.Current);
        Assert.Null(composer.Question);
    }

    [Fact]
    public async Task Checked_options_wait_for_the_button_and_a_refusal_gives_them_back()
    {
        var q = Ask(d => d with { prompt = "Which ones?", options = ["Red", "Blue", "Green"], multiSelect = true });
        IPendingQuestion field = q;
        Assert.False(field.CanSubmit(""));
        await q.ChooseAsync("Green");
        await q.ChooseAsync("Red");
        await q.ChooseAsync("Blue");
        await q.ChooseAsync("Blue");
        Assert.Equal(0, Sent);
        Assert.True(field.CanSubmit(""));
        Refuse(409, "closed");
        Assert.False(await field.SubmitAsync(""));
        Assert.Equal("Red, Green", Command().GetProperty("answer").GetString());
        Assert.Equal(("Couldn't send your answer", false), (Toast.Title, q.Responding));
        // What is typed wins over what is checked.
        app.Core.Routes["POST /api/dispatch"] = _ => new(200, "{}");
        composer.Text = " none of them ";
        await composer.SendAsync();
        Assert.Equal(("none of them", ""), (Command().GetProperty("answer").GetString(), composer.Text));
    }

    [Fact]
    public async Task The_cross_dismisses_or_answers_nothing()
    {
        await Ask(d => d with { prompt = "?" }).DismissAsync();
        Assert.Equal(("respond_user_input", ""), (Command().GetProperty("type").GetString(), Command().GetProperty("answer").GetString()));
        var q = Ask(d => d with { prompt = "?", dismissible = true }, "q2");
        await q.DismissAsync();
        Assert.Equal(("dismiss_user_input", "q2"), (Command().GetProperty("type").GetString(), Command().GetProperty("request_id").GetString()));
        Refuse(0, "");
        var lost = Ask(d => d with { prompt = "?", dismissible = true }, "q3");
        await lost.DismissAsync();
        Assert.Equal(("The connection to the host was lost.", false), (lost.Error, lost.Responding));
    }

    [Fact]
    public async Task A_form_goes_from_question_to_question_then_leaves()
    {
        var q = Ask(d => d with { questions = [Q("color", "Color", ["Red", "Blue"]), Q("sizes", "", ["S", "M", "L"], several: true, least: 2, required: true), Q("why", "Why", [])] });
        IPendingQuestion field = q;
        Assert.Equal("Type another answer for Color, or press Return to submit", field.Placeholder);
        Assert.True(q.Digit(1));
        Assert.Equal(1, q.Active);
        Assert.Equal("Type another answer for this question, or press Return to submit", field.Placeholder);
        q.Digit(1);
        Assert.Equal((1, false), (q.Active, q.Form.canSubmit));
        q.Digit(3);
        q.Step(1);
        Assert.Equal("Type your answer for Why", field.Placeholder);
        composer.Text = "it is warm";
        await composer.SendAsync();
        Assert.Equal("", composer.Text);
        var answers = Command().GetProperty("answers");
        Assert.Equal("""{"color":"Red","sizes":["S","L"],"why":"it is warm"}""", JsonSerializer.Serialize(new { color = answers.GetProperty("color"), sizes = answers.GetProperty("sizes"), why = answers.GetProperty("why") }));
        Assert.True(q.Responding);
    }

    [Fact]
    public void In_a_free_field_a_digit_is_a_text()
    {
        var q = Ask(d => d with { questions = [Q("color", "", ["Red", "Blue"])] });
        q.OtherFocused = true;
        Assert.False(q.Digit(1));
        q.OtherFocused = false;
        q.Fold();
        Assert.False(q.Digit(1));
        q.Fold();
        Assert.True(q.Digit(1, repeated: true));
        Assert.False(q.Form.canSubmit);
        q.Type(0, "Green");
        Assert.True(q.Form.canSubmit);
        q.Toggle(0, "Red");
        Assert.Equal("", q.DraftOf("color")!.custom);
    }

    [Fact]
    public void A_question_of_a_run_that_ended_is_not_asked()
    {
        Assert.NotNull(Ask(d => d with { prompt = "?" }));
        Give("awaiting_input", "r2");
        Assert.Null(model.Questions.Current);
        Give("awaiting_input");
        Assert.NotNull(model.Questions.Current);
        app.Model.Shell.StartDraft();
        Assert.Null(model.Questions.Current);
    }

    private const string Children = """
        [{"thread_id":"c1","title":"[tester] Run the suite","item":{"id":"i1","kind":{"type":"approval_request","request_id":"r1","title":"Bash","command":"npm test"}}},
         {"thread_id":"c2","title":"Fix login","item":{"id":"i2","kind":{"type":"user_input_request","request_id":"r2","prompt":"Which browser?","options":["Edge","Firefox"]}}}]
        """;

    [Fact]
    public async Task The_requests_of_the_sub_agents_are_answered_in_their_threads()
    {
        app.Core.Routes["GET /api/threads/a/child-requests"] = _ => new(200, Children);
        await model.Children.RefreshAsync();
        Assert.Equal(["Approval from Run the suite", "Fix login asks"], model.Children.All.Select(r => r.title));
        Assert.Equal(["c1", "c2"], app.Model.Banners.ShownInline.Order());

        var (approval, question) = (model.Children.All[0], model.Children.All[1]);
        app.Core.Routes["POST /api/threads/c1/child-approvals/r1"] = _ => new(500, "");
        Assert.False(await model.Children.ApproveAsync(approval, ApprovalVerb.AllowSession));
        Assert.Equal("Failed to submit approval decision.", model.Children.Errors[approval.id]);
        Assert.Contains("""POST /api/threads/c1/child-approvals/r1 {"decision":"acceptForSession"}""", app.Core.Requests);

        Assert.False(await model.Children.AnswerAsync(question, "  "));
        Assert.True(await model.Children.AnswerAsync(question, " Edge "));
        Assert.Equal(("c2", "Edge"), (Command().GetProperty("thread_id").GetString(), Command().GetProperty("answer").GetString()));

        app.Core.Routes["GET /api/threads/a/child-requests"] = _ => new(200, "[]");
        await model.Children.RefreshAsync();
        Assert.Empty(model.Children.All);
        Assert.Empty(app.Model.Banners.ShownInline);
    }

    [Fact]
    public async Task An_older_daemon_lists_the_approvals_only()
    {
        app.Core.Routes["GET /api/threads/a/child-approvals"] = _ => new(200, Children);
        await model.Children.RefreshAsync();
        Assert.Equal(2, model.Children.All.Count);
        // A list that cannot be read keeps what is shown.
        app.Core.Routes.Remove("GET /api/threads/a/child-approvals");
        await model.Children.RefreshAsync();
        Assert.Equal(2, model.Children.All.Count);
        app.Model.Shell.StartDraft();
        Assert.Empty(model.Children.All);
    }
}
