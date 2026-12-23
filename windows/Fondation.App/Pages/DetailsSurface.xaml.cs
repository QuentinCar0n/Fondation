using Fondation.App.Shell;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Pages;

/// <summary>Where the open thread works: the first surface of the right panel.</summary>
public sealed partial class DetailsSurface : UserControl
{
    public DetailsSurface(AppServices services)
    {
        Shell = services.Shell;
        InitializeComponent();
    }

    public ShellViewModel Shell { get; }
}
