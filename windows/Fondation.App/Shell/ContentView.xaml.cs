using Fondation.App.Navigation;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Shell;

/// <summary>The middle column: the header (project / title) and the page of <see cref="MainPages"/>.</summary>
public sealed partial class ContentView : UserControl
{
    private readonly Dictionary<MainPage, UIElement> pages = [];

    public ContentView(AppServices services)
    {
        Shell = services.Shell;
        InitializeComponent();
        void Show()
        {
            // A page is made once, and keeps its place when the user comes back to it.
            if (!pages.TryGetValue(Shell.Page, out var page)) pages[Shell.Page] = page = MainPages.Create(Shell.Page, services);
            PageHost.Content = page;
        }
        Shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ShellViewModel.Page)) Show(); };
        Show();
    }

    public ShellViewModel Shell { get; }

    public IEnumerable<FrameworkElement> TitleBarControls => [ShowSidebarButton, ShowPanelButton];

    /// <summary>Room for the buttons of the window when this column is the last one.</summary>
    public void SetCaptionInset(double width) => Header.Padding = new Thickness(16, 0, Math.Max(12, width + 4), 0);
}
