using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.SettingsPages;

public sealed partial class AboutPage : UserControl
{
    public AboutPage(AppServices services)
    {
        _ = services;
        InitializeComponent();
        VersionRow.Detail = $"Version {typeof(App).Assembly.GetName().Version?.ToString(3)}";
    }
}
