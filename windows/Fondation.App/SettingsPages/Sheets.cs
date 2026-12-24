using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.SettingsPages;

/// <summary>A sheet over the settings: one at a time, Escape and the veil close it.</summary>
internal static class Sheets
{
    private const string Id = "settings.sheet";

    public static void Register(AppRegistry app) =>
        app.Overlay(new(Id, OverlayFrame.Dialog, (s, make) => ((Func<Action, UIElement>)make!)(() => s.Shell.Overlays.Close(Id))));

    /// <param name="make">Gets what closes the sheet.</param>
    public static void Show(AppServices services, Func<Action, UIElement> make)
    {
        services.Shell.Overlays.Close(Id);
        services.Shell.Overlays.Show(Id, make);
    }

    /// <summary>Title, sentence, content, buttons at the right of the foot. What is too high scrolls.</summary>
    public static FrameworkElement Frame(double width, string title, string subtitle, UIElement content, params UIElement?[] buttons)
    {
        var foot = Kit.Row(8, buttons).With(r => r.HorizontalAlignment = HorizontalAlignment.Right);
        var body = new ScrollViewer { Content = new Border { Child = content, Padding = new Thickness(20, 0, 20, 0) }, HorizontalScrollMode = ScrollMode.Disabled, Margin = new Thickness(-20, 0, -20, 0) };
        var head = Kit.Column(4, Kit.Text(title, 16, "SettingsStrong", FontWeights.SemiBold, wrap: true).Heading(1), subtitle.Length == 0 ? null : Kit.Text(subtitle, 13, "SettingsMuted", wrap: true));
        var box = Kit.Box(Kit.Stack(14, ("Auto", head), ("*", body), ("Auto", buttons.Length == 0 ? null : foot)), "SettingsWindow", "SettingsPanelBorder", 12, new Thickness(20));
        var sheet = new Sheet { Content = box, MaxWidth = width, MinWidth = Math.Min(width, 320), Width = width, IsTabStop = false, Margin = new Thickness(16) };
        // The keyboard comes into the sheet, unless one of its fields took it already.
        sheet.Loaded += (_, _) => sheet.DispatcherQueue.TryEnqueue(() =>
        {
            if (sheet.XamlRoot is null) return;
            for (var at = Microsoft.UI.Xaml.Input.FocusManager.GetFocusedElement(sheet.XamlRoot) as DependencyObject; at is not null; at = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(at)) if (at == sheet) return;
            (Microsoft.UI.Xaml.Input.FocusManager.FindFirstFocusableElement(sheet) as Control)?.Focus(FocusState.Programmatic);
        });
        return sheet.Named(title, "fd.settings.sheet");
    }

    /// <summary>A name over its field, with what is wrong under it.</summary>
    public static StackPanel Field(string name, UIElement field, TextBlock? problem = null)
    {
        if (field is FrameworkElement { Width: var width } f && !double.IsNaN(width)) f.HorizontalAlignment = HorizontalAlignment.Left;
        return Kit.Column(6, Kit.Text(name, 12, "SettingsMuted", FontWeights.Medium), field, problem);
    }

    public static TextBlock Problem()
    {
        var t = Kit.Text("", 12, "ErrorText", wrap: true).Shown(false);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetLiveSetting(t, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        return t;
    }

    public static void Say(this TextBlock text, string? what)
    {
        text.Text = what ?? "";
        text.Shown(text.Text.Length > 0);
    }

    private sealed partial class Sheet : GroupView;
}
