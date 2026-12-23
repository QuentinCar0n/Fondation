using Fondation.App.Chats;
using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Windows.System;
using Windows.UI.Core;

namespace Fondation.App.ChatViews;

/// <summary>
/// A line of a list that can be pressed, dragged and dropped on: a button would keep the pointer and never
/// start a drag. To a screen reader it is a button. Enter and Space press it, the menu key opens its menu.
/// </summary>
public partial class RowSurface : UserControl
{
    private bool hovered;

    public RowSurface()
    {
        IsTabStop = true;
        UseSystemFocusVisuals = true;
        // Without a background, a click between two words goes through the row.
        RegisterPropertyChangedCallback(ContentProperty, (_, _) => { if (Content is Panel { Background: null } panel) panel.Background = Tokens.Clear; });
        PointerEntered += (_, _) => SetHover(true);
        PointerExited += (_, _) => SetHover(false);
        PointerCaptureLost += (_, _) => SetHover(false);
        Tapped += (_, e) =>
        {
            if (IsInControl(e.OriginalSource)) return;
            Press(Down(VirtualKey.Control), Down(VirtualKey.Shift));
            e.Handled = true;
        };
        KeyDown += (_, e) =>
        {
            if (!ReferenceEquals(e.OriginalSource, this) || e.Key is not (VirtualKey.Enter or VirtualKey.Space)) return;
            Press(Down(VirtualKey.Control), Down(VirtualKey.Shift));
            e.Handled = true;
        };
        ContextRequested += (_, e) =>
        {
            if (Menu() is not { Count: > 0 } items) return;
            ChatMenuFlyout.Show(this, items, e.TryGetPosition(this, out var at) ? at : null);
            e.Handled = true;
        };
    }

    /// <summary>What a press does; with Ctrl, with Shift.</summary>
    protected virtual void Press(bool ctrl, bool shift) { }

    protected virtual IReadOnlyList<ChatMenuItem> Menu() => [];

    protected virtual void Hovered(bool on) { }

    protected bool IsHovered => hovered;

    /// <summary>The state said with the name: "Expanded", "Selected".</summary>
    protected string State { set => AutomationProperties.SetItemStatus(this, value); }

    private void SetHover(bool on)
    {
        if (hovered == on) return;
        hovered = on;
        Hovered(on);
    }

    internal static bool Down(VirtualKey key) => InputKeyboardSource.GetKeyStateForCurrentThread(key).HasFlag(CoreVirtualKeyStates.Down);

    /// <summary>The press was for a button or a field inside.</summary>
    private bool IsInControl(object source)
    {
        for (var at = source as DependencyObject; at is not null && at != this; at = VisualTreeHelper.GetParent(at)) if (at is ButtonBase or TextBox) return true;
        return false;
    }

    protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);

    private sealed partial class Peer(RowSurface owner) : FrameworkElementAutomationPeer(owner), IInvokeProvider
    {
        public void Invoke() => owner.Press(false, false);
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Button;
        protected override string GetClassNameCore() => "RowSurface";
        protected override object GetPatternCore(PatternInterface pattern) => pattern == PatternInterface.Invoke ? this : base.GetPatternCore(pattern);
    }
}

/// <summary>The menus of <see cref="ChatMenus"/> as a menu of WinUI.</summary>
internal static class ChatMenuFlyout
{
    public static MenuFlyout Build(IReadOnlyList<ChatMenuItem> items)
    {
        var menu = new MenuFlyout();
        Add(menu.Items, items);
        return menu;
    }

    public static void Show(FrameworkElement at, IReadOnlyList<ChatMenuItem> items, Windows.Foundation.Point? point = null)
    {
        var menu = Build(items);
        // Down from the pointer: by itself a menu of WinUI goes up, and out of a window near the top of the screen.
        menu.ShowAt(at, new FlyoutShowOptions { Position = point, Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft });
    }

    private static void Add(IList<MenuFlyoutItemBase> into, IReadOnlyList<ChatMenuItem> items)
    {
        foreach (var i in items)
        {
            if (i.SeparatorBefore && into.Count > 0) into.Add(new MenuFlyoutSeparator());
            var icon = Enum.TryParse<AppIcon>(i.Icon, out var role) && role != AppIcon.None ? Kit.Icon(role) : null;
            // A menu of Windows closes at a click: the second click is the one line of a submenu.
            var below = i.Items ?? (i.Confirm.Length > 0 && !i.Disabled ? [new ChatMenuItem(i.Confirm, "Archive", i.Run) { Destructive = true }] : null);
            if (below is not null)
            {
                var sub = new MenuFlyoutSubItem { Text = i.Title, Icon = icon, IsEnabled = !i.Disabled };
                Add(sub.Items, below);
                into.Add(sub);
                continue;
            }
            var item = i.Checked ? new ToggleMenuFlyoutItem { IsChecked = true } : new MenuFlyoutItem();
            item.Text = i.Title;
            item.Icon = icon;
            item.KeyboardAcceleratorTextOverride = i.Detail;
            item.IsEnabled = !i.Disabled;
            if (i.Destructive) item.Foreground = Tokens.Brush("ToneDanger");
            item.Click += (_, _) => i.Run?.Invoke();
            into.Add(item);
        }
    }
}
