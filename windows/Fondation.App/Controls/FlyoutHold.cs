using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;

namespace Fondation.App.Controls;

/// <summary>A part of a page that is not made again while a menu or a panel is open over it.</summary>
public interface IFlyoutHold
{
    void Hold(FlyoutBase flyout);
}

public static class FlyoutHold
{
    /// <summary>Says to the part around <paramref name="at"/> that this menu or panel opens over it.</summary>
    public static void Over(DependencyObject at, FlyoutBase flyout)
    {
        for (var up = at; up is not null; up = VisualTreeHelper.GetParent(up))
        {
            if (up is not IFlyoutHold part) continue;
            part.Hold(flyout);
            return;
        }
    }
}
