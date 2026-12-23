using Fondation.App.Controls;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Pages;

/// <summary>The page of a new chat until the area Composer fills <c>Slot.NewChat</c>: the name, nothing else.</summary>
public sealed partial class NewChatPage : UserControl
{
    public NewChatPage()
    {
        Content = new Wordmark(28);
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Center;
        VerticalAlignment = VerticalAlignment.Center;
        this.Id("fd.newChat");
    }
}
