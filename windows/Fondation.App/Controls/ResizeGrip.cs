using Fondation.App.Theme;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Fondation.App.Controls;

/// <summary>
/// The strip on the edge of a column: it is dragged, double clicked for the usual width, or moved by 20 with
/// the arrows. A screen reader reads and sets its width.
/// </summary>
public sealed partial class ResizeGrip : UserControl
{
    private readonly double least, most, usual;
    private readonly Func<double> width;
    private readonly Action<double, bool> set;
    private (double X, double Width)? from;

    /// <param name="set">The new width, and whether it is the last one of the move.</param>
    public ResizeGrip(string name, double least, double most, double usual, Func<double> width, Action<double, bool> set)
    {
        (this.least, this.most, this.usual, this.width, this.set) = (least, most, usual, width, set);
        ProtectedCursor = InputSystemCursor.Create(InputSystemCursorShape.SizeWestEast);
        Content = new Border { Background = Tokens.Clear };
        IsTabStop = true;
        UseSystemFocusVisuals = true;
        FocusVisualPrimaryBrush = Tokens.Brush("FocusRing");
        FocusVisualSecondaryBrush = Tokens.Clear;
        this.Named(name);
        PointerPressed += (_, e) =>
        {
            if (!e.GetCurrentPoint(this).Properties.IsLeftButtonPressed || !CapturePointer(e.Pointer)) return;
            from = (At(e), width());
            e.Handled = true;
        };
        PointerMoved += (_, e) => Move(e, false);
        PointerReleased += (_, e) => { Move(e, false); ReleasePointerCapture(e.Pointer); };
        PointerCaptureLost += (_, _) =>
        {
            if (from is null) return;
            from = null;
            set(width(), true);
        };
        DoubleTapped += (_, _) => set(usual, true);
        KeyDown += (_, e) =>
        {
            var by = e.Key switch { VirtualKey.Left => -20, VirtualKey.Right => 20, _ => 0 };
            if (by == 0) return;
            set(Math.Clamp(width() + by, least, most), true);
            e.Handled = true;
        };
    }

    /// <summary>The grip moves with the column: only the window stands still.</summary>
    private double At(PointerRoutedEventArgs e) => e.GetCurrentPoint(XamlRoot.Content).Position.X;

    private void Move(PointerRoutedEventArgs e, bool last)
    {
        if (from is { } f) set(Math.Clamp(f.Width + At(e) - f.X, least, most), last);
    }

    protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);

    private sealed partial class Peer(ResizeGrip owner) : FrameworkElementAutomationPeer(owner), IRangeValueProvider
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Thumb;
        protected override object GetPatternCore(PatternInterface pattern) => pattern == PatternInterface.RangeValue ? this : base.GetPatternCore(pattern);
        public bool IsReadOnly => false;
        public double LargeChange => 20;
        public double SmallChange => 20;
        public double Minimum => owner.least;
        public double Maximum => owner.most;
        public double Value => owner.width();
        public void SetValue(double value) => owner.set(Math.Clamp(value, owner.least, owner.most), true);
    }
}
