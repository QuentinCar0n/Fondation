using Fondation.App.Shell;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Pages;

/// <summary>The open thread, read only: see <see cref="ThreadPageViewModel"/>.</summary>
public sealed partial class ThreadPage : UserControl
{
    private bool atEnd = true;

    public ThreadPage(AppServices services)
    {
        Thread = services.Shell.Thread;
        InitializeComponent();
        // The end of a thread is what matters: shown at first, and followed while the reader stays there.
        Thread.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ThreadPageViewModel.ThreadId)) atEnd = true; };
        Scroller.ViewChanged += (_, e) => { if (!e.IsIntermediate) atEnd = Scroller.VerticalOffset >= Scroller.ScrollableHeight - 24; };
        List.SizeChanged += (_, _) => { if (atEnd) Scroller.ChangeView(null, double.MaxValue, null, true); };
    }

    public ThreadPageViewModel Thread { get; }
}
