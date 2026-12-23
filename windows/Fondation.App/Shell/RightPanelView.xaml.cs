using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Fondation.App.Shell;

/// <summary>
/// The right panel: a tab per surface of <see cref="PanelSurfaces"/>, and the chosen one below. Tabs
/// that open and close come with the second surface that needs them.
/// </summary>
public sealed partial class RightPanelView : UserControl
{
    private readonly AppServices services;
    private readonly Dictionary<string, UIElement> surfaces = [];

    public RightPanelView(AppServices services)
    {
        this.services = services;
        Shell = services.Shell;
        InitializeComponent();
        foreach (var info in PanelSurfaces.All)
        {
            var tab = new Button
            {
                Style = (Style)Application.Current.Resources["RowButtonStyle"],
                Height = 28,
                Padding = new Thickness(6, 0, 8, 0),
                CornerRadius = new CornerRadius(6),
                Tag = info,
                Content = new StackPanel
                {
                    Orientation = Orientation.Horizontal,
                    Spacing = 4,
                    Children =
                    {
                        new RoleIcon { Role = info.Icon, FontSize = 14 },
                        new TextBlock { Text = info.Title, FontSize = 12, VerticalAlignment = VerticalAlignment.Center },
                    },
                },
            };
            AutomationProperties.SetName(tab, info.Title);
            AutomationProperties.SetAutomationId(tab, "fd.panel.tab." + info.Id);
            tab.Click += (_, _) => Select(info);
            Tabs.Children.Add(tab);
        }
        ActualThemeChanged += (_, _) => PaintTabs();
        Loaded += (_, _) => PaintTabs();
        Select(PanelSurfaces.All[0]);
    }

    public ShellViewModel Shell { get; }

    public IEnumerable<FrameworkElement> TitleBarControls => [Tabs, HideButton];

    public void SetCaptionInset(double width) => Header.Padding = new Thickness(12, 0, Math.Max(12, width + 4), 0);

    private PageInfo? selected;

    private void Select(PageInfo info)
    {
        selected = info;
        if (!surfaces.TryGetValue(info.Id, out var view)) surfaces[info.Id] = view = info.Create(services);
        SurfaceHost.Content = view;
        PaintTabs();
    }

    private void PaintTabs()
    {
        var theme = Themes.Of(this);
        foreach (var tab in Tabs.Children.Cast<Button>())
        {
            var on = ReferenceEquals(tab.Tag, selected);
            tab.Background = on ? theme("FgActiveTabBrush") : new SolidColorBrush(Microsoft.UI.Colors.Transparent);
            tab.Foreground = theme(on ? "FgBrush" : "FgMutedBrush");
            tab.FontWeight = FontWeights.Normal;
        }
    }
}
