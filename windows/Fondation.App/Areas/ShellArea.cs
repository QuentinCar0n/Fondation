using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Pages;
using Fondation.App.Settings;
using Fondation.App.SettingsPages;
using Fondation.App.Shell;

namespace Fondation.App.Areas;

/// <summary>The window itself: palette, settings sheet, banners, keys. Parity list: <c>mac/shell.md</c>.</summary>
internal static class ShellArea
{
    public static void Register(AppRegistry app)
    {
        app.Overlay(new(OverlayIds.Settings, OverlayFrame.Sheet, (s, page) => new SettingsSheet(s, page as string)));
        app.Overlay(new(OverlayIds.Palette, OverlayFrame.Palette, (s, start) => new PaletteView(s, start as string)));
        app.Overlay(new(OverlayIds.FilePicker, OverlayFrame.Palette, (s, from) => new FileSearchView(s, false, from is not null)));
        app.Overlay(new(OverlayIds.ProjectSearch, OverlayFrame.Palette, (s, from) => new FileSearchView(s, true, from is not null)));
        app.Overlay(new(OverlayIds.AddProject, OverlayFrame.Palette, (s, _) => new AddFolderView(s)));
        app.Services.Commands.Handle("addProject", () => app.Services.Shell.Overlays.Show(OverlayIds.AddProject));
        app.Services.Commands.Handle("newProject", () => app.Services.Shell.Overlays.Show(OverlayIds.AddProject));
        app.Fill(Slot.SidebarNotice, 0, s => new ConnectionLine(s));
        app.Fill(Slot.SidebarFooter, 0, s => SoftButton.OfIcon(AppIcon.Settings, s.Keys.Hint("settings") is { } key ? $"{Texts.Shell_Settings} ({key})" : $"{Texts.Shell_Settings} (Ctrl+,)",
            () => s.OpenSettings(""), 32, rest: "FooterIcon").Named(Texts.Shell_Settings, "fd.sidebar.settings"));
        app.Fill(Slot.AboveComposer, 0, s => new ThreadBanners(s));
        app.SettingsPage("keybindings", s => new KeybindingsPage(s));
        app.TimelineRow("*", c => new PlainRow(c));
    }
}
