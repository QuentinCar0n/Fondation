using Fondation.App.Shell;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Controls;

/// <summary>Functions for x:Bind.</summary>
public static class Ui
{
    public static Visibility Hidden(bool value) => value ? Visibility.Collapsed : Visibility.Visible;
    public static Visibility Shown(string text) => text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
    public static AppIcon FolderIcon(bool collapsed) => collapsed ? AppIcon.FolderClosed : AppIcon.FolderOpen;
    public static AppIcon MoreIcon(bool expanded) => expanded ? AppIcon.ShowLess : AppIcon.ShowMore;
    public static string FolderName(string name, bool collapsed) => $"{name}, {(collapsed ? "collapsed" : "expanded")}";
}
