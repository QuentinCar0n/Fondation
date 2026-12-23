using System.Security.Cryptography;
using System.Text;
using Fondation.App.Settings;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;

namespace Fondation.App;

public static class Program
{
    [STAThread]
    private static void Main()
    {
#if !DEBUG
        EnvironmentGuard.Clean();
#endif
        WinRT.ComWrappersSupport.InitializeComWrappers();
        Platform.JumpList.SetCurrentProcessExplicitAppUserModelID(Platform.JumpList.AppId);
        // One app per account and folder: the core allows one client on its cache. A second start
        // shows the window of the first one.
        var key = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(AppPaths.Root.ToUpperInvariant())));
        var first = AppInstance.FindOrRegisterForKey(key);
        if (!first.IsCurrent)
        {
            var activation = AppInstance.GetCurrent().GetActivatedEventArgs();
            Task.Run(() => first.RedirectActivationToAsync(activation).AsTask()).Wait(TimeSpan.FromSeconds(5));
            return;
        }
        Application.Start(p =>
        {
            SynchronizationContext.SetSynchronizationContext(new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread()));
            _ = new App(first);
        });
    }
}
