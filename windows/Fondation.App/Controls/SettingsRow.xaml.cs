using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Controls;

/// <summary>One setting: a title, a sentence, and its control at the end of the line.</summary>
public sealed partial class SettingsRow : ContentControl
{
    public static readonly DependencyProperty TitleProperty = DependencyProperty.Register(
        nameof(Title), typeof(string), typeof(SettingsRow), new PropertyMetadata("", (d, _) => ((SettingsRow)d).Write()));
    public static readonly DependencyProperty DetailProperty = DependencyProperty.Register(
        nameof(Detail), typeof(string), typeof(SettingsRow), new PropertyMetadata("", (d, _) => ((SettingsRow)d).Write()));

    public SettingsRow() => InitializeComponent();

    public string Title { get => (string)GetValue(TitleProperty); set => SetValue(TitleProperty, value); }
    public string Detail { get => (string)GetValue(DetailProperty); set => SetValue(DetailProperty, value); }

    protected override void OnApplyTemplate()
    {
        base.OnApplyTemplate();
        Write();
    }

    private void Write()
    {
        if (GetTemplateChild("TitleText") is TextBlock title) title.Text = Title;
        if (GetTemplateChild("DetailText") is not TextBlock detail) return;
        detail.Text = Detail;
        detail.Visibility = Ui.Shown(Detail);
    }
}
