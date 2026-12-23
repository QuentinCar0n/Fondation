using System.ComponentModel;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Fondation.App.Theme;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.Shell;

public sealed partial class SidebarView : UserControl
{
    private readonly AppServices services;
    private readonly DispatcherQueueTimer ages, bannerDelay;

    public SidebarView(AppServices services)
    {
        this.services = services;
        Shell = services.Shell;
        InitializeComponent();
        ages = DispatcherQueue.CreateTimer();
        ages.Interval = TimeSpan.FromSeconds(30);
        ages.Tick += (_, _) => Shell.Sidebar.Refresh();
        ages.Start();
        // A short cut is not worth a word: the banner comes after 3 s, as on the Mac.
        bannerDelay = DispatcherQueue.CreateTimer();
        bannerDelay.Interval = TimeSpan.FromSeconds(3);
        bannerDelay.IsRepeating = false;
        bannerDelay.Tick += (_, _) => ShowBanner(true);
        Shell.PropertyChanged += OnShell;
        ActualThemeChanged += (_, _) => ShowBanner(Banner.Visibility == Visibility.Visible);
        FollowLink();
    }

    public ShellViewModel Shell { get; }

    /// <summary>What can be clicked in the title bar band.</summary>
    public IEnumerable<FrameworkElement> TitleBarControls => [ToggleButton, HomeButton, BackButton, ForwardButton];

    public void StartSearch()
    {
        SearchButton.Visibility = Visibility.Collapsed;
        SearchBox.Visibility = Visibility.Visible;
        SearchBox.Focus(FocusState.Programmatic);
    }

    private void EndSearch()
    {
        Shell.Sidebar.Search = "";
        SearchBox.Visibility = Visibility.Collapsed;
        SearchButton.Visibility = Visibility.Visible;
    }

    private void OnSearchClick(object sender, RoutedEventArgs e) => StartSearch();

    private void OnSearchLeft(object sender, RoutedEventArgs e)
    {
        if (SearchBox.Text.Length == 0) EndSearch();
    }

    private void OnSearchKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Escape)
        {
            EndSearch();
            SearchButton.Focus(FocusState.Programmatic);
            e.Handled = true;
        }
        else if (e.Key == VirtualKey.Enter && Shell.Sidebar.FirstThreadId is { } id)
        {
            Shell.Open(id);
            e.Handled = true;
        }
    }

    private void OnSettings(object sender, RoutedEventArgs e) => services.ShowSettings();

    private void OnShell(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(ShellViewModel.Link)) FollowLink();
    }

    private void FollowLink()
    {
        switch (Shell.Link.Phase)
        {
            case LinkPhase.Connected:
                bannerDelay.Stop();
                ShowBanner(false);
                break;
            case LinkPhase.Unavailable:
                bannerDelay.Stop();
                ShowBanner(true);
                break;
            default:
                if (Banner.Visibility == Visibility.Visible) ShowBanner(true);
                else if (!bannerDelay.IsRunning) bannerDelay.Start();
                break;
        }
    }

    private void ShowBanner(bool visible)
    {
        Banner.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        if (!visible) return;
        var link = Shell.Link;
        var offline = link.Phase == LinkPhase.Unavailable;
        BannerText.Text = link.Phase switch
        {
            LinkPhase.Unavailable => "Offline",
            LinkPhase.Reconnecting => "Reconnecting…",
            _ => "Connecting…",
        };
        ToolTipService.SetToolTip(Banner, link.Detail);

        var tint = Themes.Of(this)(offline ? "RemovedBrush" : "AmberBrush");
        BannerTint.Background = BannerDot.Fill = tint;
    }
}
