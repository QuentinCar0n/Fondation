using Fondation.App.Navigation;
using Fondation.App.Notices;
using Fondation.App.Platform;

namespace Fondation.App.Areas;

/// <summary>The bell, the notices, the notifications of Windows. Parity list: <c>mac/notifications.md</c>.</summary>
internal static class NotificationsArea
{
    public static void Register(AppRegistry app)
    {
        var s = app.Services;
        var system = new WindowsNotices(s);
        var model = s.Notices = new NoticesModel(s, system);
        s.Activated += model.ActivationChanged;
        app.Fill(Slot.SidebarTitle, 0, _ => new Bell(model));
        app.Fill(Slot.Window, 0, x => new NoticeHost(x, model));
        app.SettingsPage("notifications", x => new NotificationsPage(x, model));
        s.Commands.Handle("notifications", () => model.ShowInbox(true));
        var stop = new CancellationTokenSource();
        var toasts = new DaemonToasts(s, s.Providers, () => s.InFront);
        s.Started += () =>
        {
            system.DrawBadge();
            model.Start();
            toasts.Start(stop.Token);
        };
        s.Ended += () =>
        {
            stop.Cancel();
            model.Dispose();
            system.Dispose();
        };
    }
}
