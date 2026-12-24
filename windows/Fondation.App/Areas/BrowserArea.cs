using Fondation.App.Browser;
using Fondation.App.BrowserViews;
using Fondation.App.Controls;
using Fondation.App.Devices;
using Fondation.App.DeviceViews;
using Fondation.App.Navigation;
using Fondation.App.Surfaces;

namespace Fondation.App.Areas;

/// <summary>The browser of the panel and the devices. Parity list: <c>mac/browser.md</c>.</summary>
internal static class BrowserArea
{
    public static void Register(AppRegistry app)
    {
        var s = app.Services;
        var profiles = s.BrowserProfiles = new BrowserProfiles(s);
        var web = new WebProfiles(s, profiles);
        BrowserModel? model = null;
        BrowserModel Local()
        {
            if (model is not null) return model;
            model = new BrowserModel(s, new CaptureStore(s.Log)) { Muted = s.Offer?.BrowserMuted == true };
            var title = "";
            model.Changed += () => { if (title == model.Title) return; title = model.Title; app.RefreshTabs(); };
            if (s.Offer is { } offer) offer.Changed += () => { if (model.Muted != offer.BrowserMuted) model.Muted = offer.BrowserMuted; };
            return model;
        }
        void Open(string address)
        {
            s.Shell.Panel = s.Shell.Panel.OpenTab("browser");
            Local().Navigate(address);
        }
        var server = s.ServerBrowser = new ServerBrowserModel(s, (id, title, body, open) => s.Notices?.Announce(id, title, body, true, open));
        var floating = new FloatingBrowser(s, web, Open);
        CancellationTokenSource stop = new();
        s.Started += () => server.Start(stop.Token);
        s.Ended += () => { stop.Cancel(); floating.Close(); };
        s.Conversation.BrowserAsked = address => Local().Navigate(address);
        s.Conversation.OpensLinksInApp = () => s.Prefs.Text("pref.browser.openLinksIn") == "app" && !Conversation.Rows.CtrlHeld;
        foreach (var command in new[] { "preview.refresh", "preview.focusUrl", "preview.zoomIn", "preview.zoomOut", "preview.resetZoom", "preview.find" }) s.Commands.Handle(command, () => Local().Run(command), () => s.Shell.Panel.Shown == "browser");
        app.TimelineRow("browser_intervention", c => new InterventionRow(c, server));
        app.Surface(new("browser", Texts.Panel_Preview, AppIcon.Browser, 'R', x => new BrowserSurface(x, server, () => new LocalBrowser(x, Local(), web, floating)))
        {
            TabTitle = _ => server.Shown is { } tab ? tab.title.Length > 0 ? tab.title : Texts.Panel_Preview : model is { Title.Length: > 0 } m ? m.Title : Texts.Panel_Preview,
        });
        server.Changed += app.RefreshTabs;
        app.SettingsPage("browser", x => new BrowserSettingsPage(x));

        var devices = s.Devices = new DevicesModel(s);
        app.Surface(new(SurfaceOffer.DeviceId, Texts.Device_Title, AppIcon.Device, 'M', x => new DeviceSurface(x, devices)) { Advanced = true, NameKey = SurfaceOffer.DeviceNameKey });
        app.Fill(Slot.ThreadOverlay, 200, x => new FloatingDevice(x, devices));
        app.SettingsPage("devices", x => new DevicesSettingsPage(x));
    }
}
