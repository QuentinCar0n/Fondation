using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;

namespace Fondation.App;

/// <summary>A surface of the right panel in its own window (the "Surface" windows of the Mac): at least 560 x 520.</summary>
public sealed partial class SurfaceWindow : Window
{
    public SurfaceWindow(AppServices services, SurfaceSpec surface)
    {
        Title = surface.Title;
        SystemBackdrop = new MicaBackdrop();
        var bar = Kit.Row(8, Kit.Icon(surface.Icon, 16, "Fg"), Kit.Text(surface.Title, 14, "Fg", FontWeights.SemiBold).Heading(1)).With(r => r.Padding = new Thickness(12)).Id("fd.surface." + surface.Id);
        Content = Kit.Stack(0, ("Auto", bar), ("Auto", Kit.Rule("Divider")), ("*", surface.Create(services))).With(g => g.Background = Tokens.Brush("Canvas"));
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(bar);
        AppWindow.SetIcon(System.IO.Path.Combine(AppContext.BaseDirectory, "Assets", "Fondation.ico"));
        services.Theme.Attach(this);
        var scale = GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0;
        if (AppWindow.Presenter is OverlappedPresenter p) (p.PreferredMinimumWidth, p.PreferredMinimumHeight) = ((int)(560 * scale), (int)(520 * scale));
        AppWindow.Resize(new((int)(760 * scale), (int)(720 * scale)));
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(nint window);
}
