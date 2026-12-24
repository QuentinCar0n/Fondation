using Fondation.App.Approvals;
using Fondation.App.Conversation;
using Fondation.App.Navigation;
using uniffi.fondation_client_core;

namespace Fondation.App.Areas;

/// <summary>The cards that wait for an answer: approvals, questions, plans, secrets. Parity list: <c>mac/approvals.md</c>.</summary>
internal static class ApprovalsArea
{
    public static void Register(AppRegistry app)
    {
        var s = app.Services;
        s.Approvals = new ApprovalsModel(s, s.Composer);
        app.TimelineRow("approval_request", c => new ApprovalRow(c));
        app.TimelineRow("user_input_request", c => new QuestionRow(c));
        app.TimelineRow("secret_request", c => new SecretRow(c));
        app.TimelineRow("feedback_request", c => new FeedbackRow(c));
        app.TimelineRow("proposed_plan", c => new ProposedPlanRow(c));
        app.TimelineRow("todo_list", c => new CardRow(c, item => new PlanRow(((TimelineCard.Plan)item.Card!).plan, c)));
        app.Fill(Slot.AboveComposer, 50, x => new ChildRequestsList(x));
        app.Fill(Slot.ComposerDrawer, 0, x => new QuestionDrawer(x));
    }
}
