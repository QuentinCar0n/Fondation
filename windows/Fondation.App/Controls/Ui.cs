using Fondation.App.Shell;
using Microsoft.UI.Input;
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

/// <summary>The template of each kind of sidebar row.</summary>
public sealed partial class SidebarTemplates : DataTemplateSelector
{
    public DataTemplate? Card { get; set; }
    public DataTemplate? Slim { get; set; }
    public DataTemplate? Folder { get; set; }
    public DataTemplate? Section { get; set; }
    public DataTemplate? More { get; set; }
    public DataTemplate? Message { get; set; }

    protected override DataTemplate? SelectTemplateCore(object item) => item switch
    {
        ThreadRow { IsCard: true } => Card,
        ThreadRow => Slim,
        FolderRow => Folder,
        SectionRow => Section,
        MoreRow => More,
        _ => Message,
    };

    protected override DataTemplate? SelectTemplateCore(object item, DependencyObject container) => SelectTemplateCore(item);
}

/// <summary>The template of each kind of line of a thread.</summary>
public sealed partial class TimelineTemplates : DataTemplateSelector
{
    public DataTemplate? User { get; set; }
    public DataTemplate? Assistant { get; set; }
    public DataTemplate? Other { get; set; }

    protected override DataTemplate? SelectTemplateCore(object item) => (item as TimelineRow)?.Role switch
    {
        Core.TimelineRole.User => User,
        Core.TimelineRole.Assistant => Assistant,
        _ => Other,
    };

    protected override DataTemplate? SelectTemplateCore(object item, DependencyObject container) => SelectTemplateCore(item);
}

/// <summary>The strip between two columns, with the cursor that says it can be dragged.</summary>
public sealed partial class ResizeGrip : Grid
{
    public ResizeGrip()
    {
        ProtectedCursor = InputSystemCursor.Create(InputSystemCursorShape.SizeWestEast);
        ManipulationMode = Microsoft.UI.Xaml.Input.ManipulationModes.TranslateX;
        Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent);
    }
}
