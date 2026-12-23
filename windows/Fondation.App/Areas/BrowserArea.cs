using Fondation.App.Controls;
using Fondation.App.Navigation;

namespace Fondation.App.Areas;

/// <summary>The browser of the panel and the devices. Parity list: <c>mac/browser.md</c>.</summary>
internal static class BrowserArea
{
    public static void Register(AppRegistry app)
    {
        app.Surface(new("browser", Texts.Panel_Preview, AppIcon.Browser, 'R', _ => new Placeholder(Texts.Panel_Preview)) { Built = false });
        app.Surface(new("mdevice", "Device", AppIcon.Device, 'M', _ => new Placeholder("Device")) { Advanced = true, Built = false });
    }
}
