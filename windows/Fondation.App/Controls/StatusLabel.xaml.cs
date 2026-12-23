using Fondation.App.Shell;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Controls;

/// <summary>The status word at the end of a thread row, or its age.</summary>
public sealed partial class StatusLabel : UserControl
{
    public static readonly DependencyProperty StatusProperty = DependencyProperty.Register(
        nameof(Status), typeof(ThreadStatus), typeof(StatusLabel),
        new PropertyMetadata(ThreadStatus.Age, (d, e) => VisualStateManager.GoToState((StatusLabel)d, e.NewValue.ToString(), false)));
    public static readonly DependencyProperty TextProperty = DependencyProperty.Register(
        nameof(Text), typeof(string), typeof(StatusLabel), new PropertyMetadata(""));

    public StatusLabel() => InitializeComponent();

    public ThreadStatus Status { get => (ThreadStatus)GetValue(StatusProperty); set => SetValue(StatusProperty, value); }
    public string Text { get => (string)GetValue(TextProperty); set => SetValue(TextProperty, value); }
}
