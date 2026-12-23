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

    private sealed partial class Peer(GroupView owner) : FrameworkElementAutomationPeer(owner)
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Group;
        protected override string GetClassNameCore() => owner.GetType().Name;
        private readonly GroupView owner = owner;
    }
}
