using Fondation.App.Composer;

namespace Fondation.App.Approvals;

/// <summary>What waits for an answer in the open thread, and how it is answered. Lives on the UI thread.</summary>
public sealed class ApprovalsModel
{
    private IReadOnlySet<string> panelRequests = new HashSet<string>();

    public ApprovalsModel(AppModel app, ComposerViewModel? composer)
    {
        Requests = new RequestsModel(app);
        Questions = new QuestionWatch(app, composer);
        Children = new ChildRequests(app, Requests);
    }

    public RequestsModel Requests { get; }
    public QuestionWatch Questions { get; }

    /// <summary>The requests of the sub-agents of the open thread.</summary>
    public ChildRequests Children { get; }

    /// <summary>Open requests that the page of a bot shows in its own panel: the thread leaves them out. The area bots sets it.</summary>
    public IReadOnlySet<string> PanelRequests
    {
        get => panelRequests;
        set { panelRequests = value; PanelRequestsChanged?.Invoke(); }
    }

    public event Action? PanelRequestsChanged;
}
