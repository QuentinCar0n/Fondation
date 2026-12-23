using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Pages;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Shell;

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
            title.Content = services.Registry.Make(Slot.ThreadTitle).LastOrDefault() ?? new ThreadTitle(shell);
            return;
        }
        if (page is { } now && now.Id == id && now.Argument == shell.PageArgument) return;
        var spec = services.Registry.PageOf(id);
        page = (id, shell.PageArgument, spec.Create(services, shell.PageArgument));
        body.Content = page.Value.View;
        title.Content = Kit.Text(spec.Title, 14, "Fg", FontWeights.Medium).Id("fd.page.title").Heading(1);
    }
}

/// <summary>Project / title, until the area Thread fills the place.</summary>
internal sealed partial class ThreadTitle : UserControl
{
    public ThreadTitle(ShellViewModel shell)
    {
        IsTabStop = false;
        var badge = new ProjectBadge { Size = 14 };
        var project = Kit.Text("", 14, "FgMuted", FontWeights.Medium).Id("fd.thread.project");
        project.MaxWidth = 240;
        var before = Kit.Row(6, badge, project, Kit.Text("/", 14, "FgMuted").Pad(6, 0, 12, 0));
        var title = Kit.Text("", 14, "Fg", FontWeights.Medium).Id("fd.thread.title").Heading(1);
        Content = Kit.Line(0, ("Auto", before), ("*", title));
        void Show()
        {
            before.Shown(shell.HasProject);
            project.Text = badge.ProjectName = shell.ProjectName;
            title.Text = shell.Title;
        }
        void Follow(object? _, System.ComponentModel.PropertyChangedEventArgs e)
        {
            if (e.PropertyName is nameof(ShellViewModel.Title) or nameof(ShellViewModel.ProjectName)) Show();
        }
        this.While(() => { shell.PropertyChanged += Follow; Show(); }, () => shell.PropertyChanged -= Follow);
        Show();
    }
}

/// <summary>
/// The conversation: the timeline of the open thread or the page of a new chat, what stands above the
/// composer, and the composer. The areas fill its places.
/// </summary>
public sealed partial class ConversationView : UserControl
{
    /// <summary>The width of the messages, the banners and the composer.</summary>
    public const double ColumnWidth = 768;

    public ConversationView(AppServices services)
    {
        IsTabStop = false;
        var (shell, registry) = (services.Shell, services.Registry);
        var thread = new TimelineView(services);
        var fresh = registry.IsFilled(Slot.NewChat) ? Kit.Column(24, [.. registry.Make(Slot.NewChat)]) : (FrameworkElement)new NewChatPage();
        var top = Kit.Column(0, [.. registry.Make(Slot.ThreadTop)]).With(p => p.VerticalAlignment = VerticalAlignment.Top);
        var over = new Grid().Fill(registry.Make(Slot.ThreadOverlay));
        var above = Kit.Column(6, [.. registry.Make(Slot.AboveComposer)]).With(p => { p.MaxWidth = ColumnWidth; p.Margin = new Thickness(24, 0, 24, 8); });
        var composer = registry.Make(Slot.Composer).LastOrDefault();
        Content = Kit.Stack(0, ("*", new Grid { Children = { thread, fresh, over, top } }), ("Auto", above), ("Auto", composer));
        void Show()
        {
            thread.Shown(shell.HasThread);
            over.Shown(shell.HasThread);
            top.Shown(shell.HasThread);
            fresh.Shown(!shell.HasThread);
        }
        shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ShellViewModel.HasThread)) Show(); };
        Show();
    }
}
