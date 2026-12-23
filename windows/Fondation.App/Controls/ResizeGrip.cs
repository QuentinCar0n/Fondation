using Microsoft.UI.Input;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;

namespace Fondation.App.Controls;

/// <summary>The strip between two columns, with the cursor that says it can be dragged.</summary>
public sealed partial class ResizeGrip : Grid
{
    private double? from;

    public ResizeGrip()
    {
        ProtectedCursor = InputSystemCursor.Create(InputSystemCursorShape.SizeWestEast);
        Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        PointerPressed += (_, e) =>
        {
            if (!e.GetCurrentPoint(this).Properties.IsLeftButtonPressed || !CapturePointer(e.Pointer)) return;
            from = At(e);
            Started?.Invoke();
            e.Handled = true;
        };
        PointerMoved += (_, e) => { if (from is { } x) Moved?.Invoke(At(e) - x); };
        PointerReleased += (_, e) =>
        {
            if (from is { } x) Moved?.Invoke(At(e) - x);
            ReleasePointerCapture(e.Pointer);
        };
        PointerCaptureLost += (_, _) =>
        {
            if (from is null) return;
            from = null;
            Ended?.Invoke();
        };
    }

    public event Action? Started;

    /// <summary>How far the pointer is from where it was pressed. The grip moves with the column: the window does not.</summary>
    public event Action<double>? Moved;

    public event Action? Ended;

    private double At(PointerRoutedEventArgs e) => e.GetCurrentPoint(XamlRoot.Content).Position.X;
}
