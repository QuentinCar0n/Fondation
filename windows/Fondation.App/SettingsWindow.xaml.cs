using Fondation.App.Navigation;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;

namespace Fondation.App;

/// <summary>The settings: a list of the pages of <see cref="SettingsPageList"/> and the chosen one.</summary>
public sealed partial class SettingsWindow : Window
{
    private readonly AppServices services;

    public SettingsWindow(AppServices services)
    {
        this.services = services;
        InitializeComponent();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleBand);
        services.Theme.Attach(this);
        // The Mac's sheet is 1180 x 960 at most. Its own window opens a little smaller.
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        var scale = GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0;
        var w = Math.Min((int)(1040 * scale), area.Width);
        var h = Math.Min((int)(720 * scale), area.Height);
        AppWindow.MoveAndResize(new RectInt32(area.X + (area.Width - w) / 2, area.Y + (area.Height - h) / 2, w, h));
        if (AppWindow.Presenter is OverlappedPresenter p)
        {
            p.PreferredMinimumWidth = (int)(720 * scale);
            p.PreferredMinimumHeight = (int)(480 * scale);
        }
        Nav.ContainerContentChanging += (_, e) =>
        {
            if (e.Item is PageInfo page) AutomationProperties.SetAutomationId(e.ItemContainer, "fd.settings.nav." + page.Id);
        };
        Nav.ItemsSource = SettingsPageList.All;
        Nav.SelectedIndex = 0;
    }

    private void OnSelected(object sender, SelectionChangedEventArgs e)
    {
        if (Nav.SelectedItem is not PageInfo page) return;
        PageHost.Content = page.Create(services);
        Scroller.ChangeView(null, 0, null, true);
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(nint window);
}
