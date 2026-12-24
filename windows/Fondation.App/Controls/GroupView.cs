using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Controls;

/// <summary>
/// A view that a screen reader and a test find as a group, by its name and its id. A plain
/// <see cref="UserControl"/> is not in the tree of UI Automation: only what it holds is.
/// </summary>
public abstract partial class GroupView : UserControl
{
    protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);

    /// <summary>What it holds for a screen reader, in its order. A view may put it in another one, or keep some of it out.</summary>
    protected virtual IList<AutomationPeer> Arrange(IList<AutomationPeer> held) => held;

    private sealed partial class Peer(GroupView owner) : FrameworkElementAutomationPeer(owner)
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Group;
        protected override string GetClassNameCore() => owner.GetType().Name;
        protected override IList<AutomationPeer> GetChildrenCore() => owner.Arrange(base.GetChildrenCore() ?? []);
        private readonly GroupView owner = owner;
    }
}
