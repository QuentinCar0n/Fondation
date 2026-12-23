using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Pages;

/// <summary>The new chat page: its title only, until the composer is there.</summary>
public sealed partial class NewChatPage : UserControl
{
    public NewChatPage(AppServices services)
    {
        _ = services;
        InitializeComponent();
    }
}
