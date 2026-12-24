using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Shell;

/// <summary>A page that draws the line of the title itself: a search, menus, the way back.</summary>
public interface IPageHeader
{
    UIElement PageHeader { get; }
}

/// <summary>The middle column: the header, then the conversation, the new chat, or a page over them.</summary>
public sealed partial class ContentView : UserControl, ITitleBarContent
{
    private readonly ShellViewModel shell;
    private readonly Grid header;
    private readonly SoftButton showSidebar, showPanel;
    private readonly StackPanel actions;
    private readonly ContentPresenter title = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Center };
    private readonly ContentPresenter body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch };
    private readonly AppServices services;
    private ConversationView? conversation;
    private (string Id, string? Argument, UIElement View)? page;

    public ContentView(AppServices services)
    {
        this.services = services;
        shell = services.Shell;
        IsTabStop = false;
        showSidebar = SoftButton.OfIcon(AppIcon.ToggleSidebar, services.Keys.WithHint(Texts.Shell_ToggleSidebar, "sidebar.toggle"), () => services.Commands.Run("sidebar.toggle"))
            .Named(Texts.Shell_ToggleSidebar, "fd.sidebar.show").Pad(-6, 0, 8, 0);
        showPanel = SoftButton.OfIcon(AppIcon.ToggleRightPanel, services.Keys.WithHint(Texts.Shell_ToggleRightPanel, "rightPanel.toggle"), () => services.Commands.Run("rightPanel.toggle"))
            .Named(Texts.Shell_ToggleRightPanel, "fd.panel.show");
        actions = Kit.Row(4, [.. services.Registry.Make(Slot.ThreadActions), showPanel]);
        header = Kit.Line(0, ("Auto", showSidebar), ("*", title), ("Auto", actions)).With(g => g.Height = 52);
        Content = Kit.Stack(0, ("Auto", header), ("*", body)).With(g => g.Background = Tokens.Brush("Canvas"));
        shell.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName is nameof(ShellViewModel.Page) or nameof(ShellViewModel.PageArgument)) ShowPage();
            if (e.PropertyName is nameof(ShellViewModel.SidebarVisible) or nameof(ShellViewModel.RightPanelVisible)) Buttons();
        };
        Buttons();
        ShowPage();
    }

    public IReadOnlyList<FrameworkElement> TitleBarControls =>
        [showSidebar, actions, .. (title.Content as ITitleBarContent)?.TitleBarControls ?? [], .. (body.Content as ITitleBarContent)?.TitleBarControls ?? []];

    /// <summary>Room for the buttons of the window when this column is the last one.</summary>
    public void SetCaptionInset(double width) => header.Padding = new Thickness(16, 0, Math.Max(12, width + 4), 0);

    private void Buttons()
    {
        showSidebar.Shown(!shell.SidebarVisible);
        showPanel.Shown(!shell.RightPanelVisible);
    }

    private void ShowPage()
    {
        if (shell.Page is not { } id)
        {
            page = null;
            body.Content = conversation ??= new ConversationView(services);
            title.Content = services.Registry.Make(Slot.ThreadTitle).LastOrDefault() ;
            return;
        }
        if (page is { } now && now.Id == id && now.Argument == shell.PageArgument) return;
        var spec = services.Registry.PageOf(id);
        page = (id, shell.PageArgument, spec.Create(services, shell.PageArgument));
        body.Content = page.Value.View;
        title.Content = page.Value.View is IPageHeader own ? own.PageHeader : Kit.Text(spec.Title, 14, "Fg", FontWeights.Medium).Id("fd.page.title").Heading(1);
    }
}
