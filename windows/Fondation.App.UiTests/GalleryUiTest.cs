using FlaUI.Core.AutomationElements;
using FlaUI.Core.WindowsAPI;
using Xunit;

namespace Fondation.App.UiTests;

/// <summary>Every shared control, in light and in dark, and in the Claude and Codex themes: pictures to compare with the Swift views.</summary>
public sealed class GalleryUiTest
{
    private static readonly string[] Tabs = ["Colors", "Blocks", "Settings", "Theme", "Working", "Activity", "Data"];

    [UiFact]
    public void Every_control_shows_in_both_modes_and_in_the_themes()
    {
        AppDriver.StartFresh();
        using var app = new AppDriver();
        try
        {
            app.MouseClick("fd.panel.hide");
            AppDriver.ToFront(app.Window);
            AppDriver.Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.SHIFT, VirtualKeyShort.F12);
            app.Find("fd.gallery.tabs");
            foreach (var mode in new[] { "Dark", "Light" })
            {
                app.SetMode(mode);
                foreach (var tab in Tabs) Pictures(app, tab, $"gallery-{tab.ToLowerInvariant()}-{mode.ToLowerInvariant()}");
            }
            // The other two themes, on the pages where most tokens meet.
            foreach (var theme in new[] { "claude", "codex" })
            {
                foreach (var mode in new[] { "Dark", "Light" })
                {
                    app.OpenSettings("general");
                    app.Click("fd.theme." + theme);
                    app.CloseSettings();
                    app.SetMode(mode);
                    Choose(app, "Blocks");
                    AppDriver.Shot($"theme-{theme}-{mode.ToLowerInvariant()}", app.Window);
                }
            }
            app.OpenSettings("general");
            app.Click("fd.theme.fondation");
            app.CloseSettings();
        }
        catch
        {
            AppDriver.Shot("gallery-failure", app.Window);
            throw;
        }
        app.Quit();
    }

    private static void Choose(AppDriver app, string tab)
    {
        var tabs = app.Find("fd.gallery.tabs");
        AppDriver.Until("the tab " + tab, () => tabs.FindFirstDescendant(c => c.ByName(tab))).AsButton().Invoke();
        Thread.Sleep(400);
        Assert.False(app.Shows("fd.gallery.broken"), "a control of the gallery throws: see app.log and the picture");
    }

    private static void Pictures(AppDriver app, string tab, string name)
    {
        Choose(app, tab);
        var scroll = app.Find("fd.gallery.body").Patterns.Scroll.Pattern;
        var pages = scroll.VerticallyScrollable ? Math.Min(4, (int)Math.Ceiling(100 / scroll.VerticalViewSize)) : 1;
        for (var i = 0; i < pages; i++)
        {
            app.ScrollTo("fd.gallery.body", pages == 1 ? 0 : 100.0 * i / (pages - 1));
            AppDriver.Shot(pages == 1 ? name : $"{name}-{i + 1}", app.Window);
        }
    }
}

/// <summary>What Windows changes for the eyes: a contrast theme, and text at 150 percent.</summary>
public sealed class SightUiTest
{
    [UiFact]
    public void The_window_holds_with_a_contrast_theme_and_with_large_text()
    {
        AppDriver.StartFresh();
        Each(Picture);
    }

    /// <summary>The app with text at 150 percent, then with a contrast theme.</summary>
    internal static void Each(Action<AppDriver, string> look)
    {
        var key = Microsoft.Win32.Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Accessibility");
        try
        {
            key.SetValue("TextScaleFactor", 150, Microsoft.Win32.RegistryValueKind.DWord);
            using (var large = new AppDriver())
            {
                look(large, "large-text");
                large.Quit();
            }
            key.DeleteValue("TextScaleFactor");
            Contrast(true);
            using var app = new AppDriver();
            look(app, "contrast");
            app.Quit();
        }
        finally
        {
            key.DeleteValue("TextScaleFactor", false);
            Contrast(false);
        }
    }

    private static void Picture(AppDriver app, string name)
    {
        app.Text("No projects yet");
        app.MouseClick("fd.panel.hide");
        app.OpenSettings("general");
        AppDriver.Shot(name + "-settings", app.Window);
        app.CloseSettings();
        AppDriver.ToFront(app.Window);
        AppDriver.Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.KEY_K);
        app.Find("fd.palette.search");
        AppDriver.Shot(name + "-palette", app.Window);
        AppDriver.Keys(VirtualKeyShort.ESCAPE);
        AppDriver.Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.SHIFT, VirtualKeyShort.F12);
        AppDriver.Until("the tab Blocks", () => app.Find("fd.gallery.tabs").FindFirstDescendant(c => c.ByName("Blocks"))).AsButton().Invoke();
        AppDriver.Shot(name + "-blocks", app.Window);
    }

    internal static void Contrast(bool on)
    {
        var h = new HighContrast { Size = System.Runtime.InteropServices.Marshal.SizeOf<HighContrast>(), Flags = on ? 1u : 0u, Scheme = "High Contrast Black" };
        SystemParametersInfoW(0x43, (uint)h.Size, ref h, 2);
        Thread.Sleep(3000);
    }

    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential, CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    private struct HighContrast { public int Size; public uint Flags; [System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.LPWStr)] public string Scheme; }

    [System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    private static extern bool SystemParametersInfoW(uint action, uint size, ref HighContrast data, uint flags);
}
