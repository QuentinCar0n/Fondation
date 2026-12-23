using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Shell;

/// <summary>The threads of the sidebar: cards, or folders. The area Chats builds the rest of it.</summary>
public sealed partial class ThreadList : UserControl
{
    public ThreadList(AppServices services)
    {
        Shell = services.Shell;
        InitializeComponent();
        // Ages move on, and "Done" turns to an age.
        var ages = DispatcherQueue.CreateTimer();
        ages.Interval = TimeSpan.FromSeconds(30);
        ages.Tick += (_, _) => Shell.Sidebar.Refresh();
        Loaded += (_, _) => ages.Start();
        Unloaded += (_, _) => ages.Stop();
    }

    public ShellViewModel Shell { get; }
}
