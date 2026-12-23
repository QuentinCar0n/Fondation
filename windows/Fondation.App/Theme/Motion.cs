using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Windows.UI.ViewManagement;

namespace Fondation.App.Theme;

/// <summary>
/// The movements of FMotion.swift. With "Animation effects" off in Windows, what appears fades in 0.18 s and
/// what loops stands still.
/// </summary>
public static class Motion
{
    private static readonly UISettings System = new();

    public static bool Reduced => !System.AnimationsEnabled;

    public static readonly TimeSpan Snappy = TimeSpan.FromMilliseconds(280), Panel = TimeSpan.FromMilliseconds(320), Travel = TimeSpan.FromMilliseconds(340),
        Fade = TimeSpan.FromMilliseconds(180), Quick = TimeSpan.FromMilliseconds(120);

    /// <summary>Animates a number of an element: <c>Opacity</c>, <c>(UIElement.RenderTransform).(RotateTransform.Angle)</c>.</summary>
    public static Storyboard To(DependencyObject target, string property, double to, TimeSpan duration, double? from = null, bool forever = false, EasingFunctionBase? ease = null)
    {
        var move = new DoubleAnimation
        {
            To = to, From = from, Duration = duration, EnableDependentAnimation = true, EasingFunction = ease ?? (forever ? null : new CubicEase { EasingMode = EasingMode.EaseOut }),
        };
        if (forever) move.RepeatBehavior = RepeatBehavior.Forever;
        Storyboard.SetTarget(move, target);
        Storyboard.SetTargetProperty(move, property);
        var board = new Storyboard { Children = { move } };
        board.Begin();
        return board;
    }

    public static void FadeIn(UIElement element) => To(element, "Opacity", 1, Fade, 0, ease: new CubicEase { EasingMode = EasingMode.EaseInOut });

    /// <summary>A chevron that points down (90 degrees) while something is open.</summary>
    public static void Turn(UIElement element, double degrees)
    {
        element.RenderTransformOrigin = new(0.5, 0.5);
        if (element.RenderTransform is not RotateTransform turn) element.RenderTransform = turn = new RotateTransform();
        if (Reduced) { turn.Angle = degrees; return; }
        To(turn, "Angle", degrees, TimeSpan.FromMilliseconds(200));
    }

    /// <summary>
    /// Calls <paramref name="draw"/> with the seconds since it started, 30 times a second while the element is
    /// on screen; once with 0 when movements are off.
    /// </summary>
    public static void Loop(FrameworkElement element, Action<double> draw)
    {
        var from = 0L;
        var timer = element.DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromMilliseconds(33);
        timer.Tick += (_, _) => { if (element.XamlRoot is { IsHostVisible: true }) draw((Environment.TickCount64 - from) / 1000.0); };
        void Start()
        {
            draw(0);
            if (Reduced) return;
            from = Environment.TickCount64;
            timer.Start();
        }
        element.Loaded += (_, _) => Start();
        element.Unloaded += (_, _) => timer.Stop();
        if (element.IsLoaded) Start();
    }

    /// <summary>The shadow of what floats: black at this opacity, blurred and moved down.</summary>
    public static void Shadow(UIElement element, float depth = 32)
    {
        element.Shadow = new ThemeShadow();
        element.Translation = new Vector3(0, 0, depth);
    }

    public static Visual VisualOf(UIElement element) => ElementCompositionPreview.GetElementVisual(element);
}
