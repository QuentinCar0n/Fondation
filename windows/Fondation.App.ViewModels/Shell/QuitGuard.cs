using CommunityToolkit.Mvvm.ComponentModel;

namespace Fondation.App.Shell;

/// <summary>
/// Keeps a Ctrl+Q pressed by mistake from ending the app (QuitShortcutGuard.swift and QuitGuard of
/// Toasts.swift). Hold: the key held 1 s, or pressed twice in 0.6 s. Double press: twice. Direct: at once.
/// Lives on the UI thread.
/// </summary>
public sealed partial class QuitGuard(TimeProvider time, Func<string> mode, Action quit) : ObservableObject
{
    public const string Key = "pref.general.confirmQuit";
    public const string Direct = "direct", Hold = "hold", DoublePress = "double-click";
    private static readonly TimeSpan Twice = TimeSpan.FromSeconds(0.6), Held = TimeSpan.FromSeconds(1), Linger = TimeSpan.FromSeconds(1.2);
    private static readonly TimeSpan Armed = TimeSpan.FromSeconds(1.5), MenuHint = TimeSpan.FromSeconds(1.6);

    private readonly SynchronizationContext? home = SynchronizationContext.Current;
    private DateTimeOffset pressed = DateTimeOffset.MinValue, armedUntil = DateTimeOffset.MinValue;
    private CancellationTokenSource? holding, hiding;

    /// <summary>What the capsule at the top of the window says, or null.</summary>
    [ObservableProperty] public partial string? Hint { get; private set; }

    /// <summary>The key went down. <paramref name="repeated"/>: it was already down.</summary>
    public void KeyDown(bool repeated)
    {
        if (mode() == Direct) { quit(); return; }
        if (repeated) return;
        var now = time.GetUtcNow();
        if (now - pressed < Twice) { quit(); return; }
        pressed = now;
        hiding?.Cancel();
        if (mode() == DoublePress)
        {
            Hint = Texts.Quit_Again;
            return;
        }
        Hint = Texts.Quit_Hold;
        holding = After(Held, quit);
    }

    /// <summary>Q or Ctrl went up.</summary>
    public void KeyUp()
    {
        holding?.Cancel();
        if (Hint is null || ended) return;
        hiding?.Cancel();
        hiding = After(mode() == DoublePress ? TimeSpan.Zero : Linger, () => Hint = null);
    }

    /// <summary>Exit in a menu: the second time within 1.5 s ends the app.</summary>
    public void Request()
    {
        var now = time.GetUtcNow();
        if (mode() == Direct || now < armedUntil) { quit(); return; }
        armedUntil = now + Armed;
        Hint = Texts.Quit_Again;
        hiding?.Cancel();
        hiding = After(MenuHint, () => Hint = null);
    }

    /// <summary>The window is gone: a key that goes up later shows and hides nothing.</summary>
    public void End()
    {
        ended = true;
        holding?.Cancel();
        hiding?.Cancel();
    }

    private bool ended;

    private CancellationTokenSource After(TimeSpan delay, Action act)
    {
        var stop = new CancellationTokenSource();
        _ = Task.Delay(delay, time, stop.Token).ContinueWith(_ =>
        {
            void Go() { if (!stop.IsCancellationRequested && !ended) act(); }
            if (home is null) Go(); else home.Post(_ => Go(), null);
        }, CancellationToken.None, TaskContinuationOptions.OnlyOnRanToCompletion | TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
        return stop;
    }
}
