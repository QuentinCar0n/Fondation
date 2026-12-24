using Fondation.App.Controls;
using Fondation.App.GitViews;
using Fondation.App.Issues;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;

namespace Fondation.App.IssueViews;

/// <summary>
/// The map of the page Computers with its tools (mapView of SettingsPagesSystem.swift): find, help, what the lines
/// mean, zoom, the names of the two columns.
/// </summary>
internal sealed partial class LinkMapPage : UserControl
{
    public LinkMapPage(AppServices services, LinkedMachines machines)
    {
        IsTabStop = false;
        var model = new LinkMapModel(services);
        var find = Activity.Search(Texts.LinkMap_Find, text => model.Find = text, 28, false).Named(Texts.LinkMap_FindLabel, "fd.linkMap.find");
        var help = SoftButton.OfIcon(AppIcon.Question, Texts.LinkMap_Help, iconSize: 14, rest: "SettingsMuted").Id("fd.linkMap.help");
        help.Does(() => ForgeKit.Popover(help, Kit.Column(6, Kit.Text(Texts.LinkMap_Empty, 12, "SettingsStrong", wrap: true), Kit.Text(Texts.LinkMap_HelpKeys, 12, "SettingsStrong", wrap: true)), 276));
        SoftButton Zoom(AppIcon icon, string name, Action act, string id) => SoftButton.OfIcon(icon, name, act, 24, 13, "SettingsMuted").Id("fd.linkMap." + id);
        var zoom = Kit.Box(Kit.Row(4, Zoom(AppIcon.Minus, Texts.LinkMap_ZoomOut, () => model.SetZoom(model.Zoom - 0.25), "zoomOut"), Zoom(AppIcon.Add, Texts.LinkMap_ZoomIn, () => model.SetZoom(model.Zoom + 0.25), "zoomIn"),
            Zoom(AppIcon.Maximize, Texts.LinkMap_ZoomFit, () => model.SetZoom(1), "zoomFit")), "AuCard", "AuControlBorder", 8, new Thickness(2));
        zoom.VerticalAlignment = VerticalAlignment.Center;
        var tools = Kit.Line(8, ("192", Activity.WithGlass(find)), ("*", new Border()), ("Auto", help));
        (tools.MinHeight, tools.Padding) = (40, new Thickness(12, 0, 12, 0));
        var quiet = Tokens.Brush("SettingsMuted", 0.6);
        var legend = Kit.Line(12, ("Auto", Legend(Texts.Env_InUse, Stroke(Tokens.Brush("Done"), 2))), ("Auto", Legend(Texts.Env_Standby, Stroke(quiet, 1.25))), ("Auto", Legend(Texts.Env_Offline, Stroke(quiet, 1.25, 3.2))),
            ("Auto", Legend(Texts.LinkMap_Legend, new Polygon { Points = [new(0, 2.5), new(22, 0), new(22, 5)], Fill = Tokens.Brush("SettingsStrong", 0.7), Width = 22, Height = 5, VerticalAlignment = VerticalAlignment.Center })), ("*", new Border()), ("Auto", zoom));
        (legend.MinHeight, legend.Padding) = (38, new Thickness(12, 0, 12, 0));
        var columns = Kit.Line(0, ("240", Heading(Texts.LinkMap_ThisApp)), ("*", Heading(Texts.Env_Computers)));
        columns.Padding = new Thickness(36, 8, 36, 0);
        Content = Kit.Box(Kit.Column(0, tools, Kit.Rule("Divider"), legend, Kit.Rule("Divider"), columns, new LinkMapView(services, model)), "SettingsFill", "Divider", 12);

        // A link that is made or forgotten here changes the rest of the page.
        var known = model.PeersJson;
        void Follow()
        {
            if (known == model.PeersJson) return;
            var first = known == "[]";
            known = model.PeersJson;
            if (!first) _ = machines.LoadAsync();
        }
        this.While(() => model.Changed += Follow, () => model.Changed -= Follow);
    }

    private static TextBlock Heading(string text) => Kit.Text(text, 11, "SettingsMuted", FontWeights.Medium);

    private static StackPanel Legend(string title, UIElement sample) => Kit.Row(6, sample, Kit.Text(title, 11, "SettingsMuted").With(t => t.VerticalAlignment = VerticalAlignment.Center));

    private static Line Stroke(Brush ink, double thickness, double dash = 0) => new()
    {
        X2 = 18, Y1 = 1, Y2 = 1, Width = 18, Height = 2, Stroke = ink, StrokeThickness = thickness, StrokeDashArray = dash > 0 ? [dash, dash] : [], VerticalAlignment = VerticalAlignment.Center,
    };
}
