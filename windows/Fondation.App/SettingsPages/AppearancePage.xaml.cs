using Fondation.App.Settings;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Fondation.App.SettingsPages;

public sealed partial class AppearancePage : UserControl
{
    private readonly AppServices services;

    public AppearancePage(AppServices services)
    {
        this.services = services;
        InitializeComponent();
        var current = services.Settings.Current;
        foreach (var mode in Enum.GetValues<ThemeMode>()) Mode.Items.Add(new ComboBoxItem { Content = mode.ToString(), Tag = mode });
        Mode.SelectedIndex = (int)current.Theme;
        foreach (var p in AccentPalette.All)
        {
            var item = new GridViewItem
            {
                Tag = p.Id,
                MinWidth = 0,
                MinHeight = 0,
                CornerRadius = new CornerRadius(15),
                Content = new Border { Width = 22, Height = 22, Margin = new Thickness(4), CornerRadius = new CornerRadius(11) },
            };
            ToolTipService.SetToolTip(item, p.Name);
            AutomationProperties.SetName(item, p.Name);
            Accents.Items.Add(item);
            if (p == AccentPalette.Resolve(current.Accent)) Accents.SelectedItem = item;
        }
        Paint();
        ActualThemeChanged += (_, _) => Paint();
        Loaded += (_, _) => Paint();
    }

    /// <summary>Each accent as it shows in the mode in use.</summary>
    private void Paint()
    {
        foreach (var item in Accents.Items.Cast<GridViewItem>())
        {
            ((Border)item.Content).Background = new SolidColorBrush(
                ThemeService.ToColor(AccentPalette.Resolve((string)item.Tag).Accent(ActualTheme == ElementTheme.Dark)));
        }
    }

    private void OnMode(object sender, SelectionChangedEventArgs e)
    {
        if (Mode.SelectedItem is ComboBoxItem { Tag: ThemeMode mode }) services.Settings.Update(s => s with { Theme = mode });
    }

    private void OnAccent(object sender, SelectionChangedEventArgs e)
    {
        if (Accents.SelectedItem is GridViewItem { Tag: string id }) services.Settings.Update(s => s with { Accent = id });
    }
}
