using Fondation.App.Commands;
using Fondation.App.Shell;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;
using Windows.UI.Core;

namespace Fondation.App.Platform;

/// <summary>
/// Reads the keys of a window before the control that has the focus, and runs the command they are bound to
/// (ShellKeyRouter). A key nobody takes goes on to the control.
/// </summary>
internal sealed class KeyRouter
{
    private readonly AppServices services;
    private readonly UIElement root;

    public KeyRouter(AppServices services, UIElement root)
    {
        this.services = services;
        this.root = root;
        root.AddHandler(UIElement.PreviewKeyDownEvent, new KeyEventHandler(Down), true);
        root.AddHandler(UIElement.PreviewKeyUpEvent, new KeyEventHandler(Up), true);
        root.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler(Pressed), true);
        services.Commands.Flag("editableFocus", () => Editing && !Terminal);
        // Any text field, as on the Mac, where it is not the composer only.
        services.Commands.Flag("composerFocus", () => Editing && !Terminal);
    }

    private bool Editing => FocusManager.GetFocusedElement(root.XamlRoot) is TextBox { IsReadOnly: false } or RichEditBox { IsReadOnly: false } or PasswordBox or AutoSuggestBox;

    private bool Terminal => services.Commands.IsOn("terminalFocus");

    private static bool Held(VirtualKey key) => InputKeyboardSource.GetKeyStateForCurrentThread(key).HasFlag(CoreVirtualKeyStates.Down);

    private void Down(object sender, KeyRoutedEventArgs e)
    {
        bool ctrl = Held(VirtualKey.Control), alt = Held(VirtualKey.Menu), shift = Held(VirtualKey.Shift);
        // AltGr is the left Ctrl and the right Alt together: a layout types characters with it.
        var altGr = Held(VirtualKey.RightMenu) && Held(VirtualKey.LeftControl);
        var pressed = PressedKey.Of((int)e.Key, (int)e.KeyStatus.ScanCode, ctrl, alt, shift, altGr);
        if (services.KeyCapture is { } capture)
        {
            e.Handled = capture(pressed, e.Key == VirtualKey.Escape);
            return;
        }
        if (pressed is null) return;
        if (pressed == (Terminal ? "ctrl+shift+q" : "ctrl+q"))
        {
            services.Quit.KeyDown(e.KeyStatus.WasKeyDown);
            e.Handled = true;
            return;
        }
        // The dialogs that fill the window have their own keyboard.
        var over = services.Shell.Overlays;
        if (over.IsOpen(OverlayIds.Settings) || over.IsOpen(OverlayIds.AddProject) || over.IsOpen(OverlayIds.Welcome)) return;
        var command = services.Keys.CommandOf(pressed, services.Commands.Flags()) ?? pressed switch
        {
            "ctrl+," => "settings",
            // The keys of Windows for back and forward, beside those of the Mac.
            "alt+left" when !Editing => "navigation.back",
            "alt+right" when !Editing => "navigation.forward",
            // The surfaces of the panel by their letter.
            ['a', 'l', 't', '+', var letter] when !Terminal => Commands.SurfaceCommands.Prefix + letter,
#if DEBUG
            "ctrl+shift+f12" => "debug.gallery",
            "ctrl+shift+f11" => "debug.rowLayout",
            "ctrl+shift+f9" => "debug.projectIcon",
            "ctrl+shift+f7" => "debug.linkMap",
            "ctrl+shift+f8" => "script.add",
#endif
            _ => null,
        };
        if (command is not null && services.Commands.Run(command)) e.Handled = true;
    }

    private void Up(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key is VirtualKey.Q or VirtualKey.Control or VirtualKey.LeftControl or VirtualKey.RightControl) services.Quit.KeyUp();
    }

    /// <summary>The side buttons of the mouse.</summary>
    private void Pressed(object sender, PointerRoutedEventArgs e)
    {
        var p = e.GetCurrentPoint(null).Properties;
        if (p.IsXButton1Pressed) e.Handled = services.Commands.Run("navigation.back");
        else if (p.IsXButton2Pressed) e.Handled = services.Commands.Run("navigation.forward");
    }
}
