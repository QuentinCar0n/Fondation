using Fondation.App.ChatViews;
using Fondation.App.Controls;
using Fondation.App.GitViews;
using Fondation.App.Issues;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;
using Windows.Foundation;
using Windows.System;
using Path = Microsoft.UI.Xaml.Shapes.Path;

namespace Fondation.App.IssueViews;

/// <summary>
/// The map of the links between machines (EnvironmentLinkMapView): this PC, those it links to, those known only
/// through a link; under it, what one of them links to. The page Environments of the settings holds it, with the
/// field "Find a machine" (<see cref="LinkMapModel.Find"/>) and the zoom buttons.
/// </summary>
internal sealed partial class LinkMapView : UserControl
{
    private const double RowStep = 64, CardWidth = 170;
    private readonly AppServices services;
    private readonly LinkMapModel model;
    private readonly Canvas canvas = new() { Background = Tokens.Clear };
    private readonly ScrollViewer view;
    private readonly ScaleTransform zoom = new();
    private readonly Border room;
    private readonly StackPanel fold = Kit.Row(8).With(r => r.Padding = new Thickness(12, 6, 12, 6));
    private readonly TextBlock offline = Kit.Text(Texts.LinkMap_Offline, 12, "SettingsMuted").Pad(12, 6, 12, 6), summary = Kit.Text("", 14, "SettingsStrong", FontWeights.Medium);
    private readonly SoftButton several, picked;
    private readonly ContentControl details = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
    private string filter = "";
    private string? dragged;

    public LinkMapView(AppServices services, LinkMapModel model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = true;
        UseSystemFocusVisuals = true;
        canvas.RenderTransform = zoom;
        room = new Border { Child = canvas, HorizontalAlignment = HorizontalAlignment.Left };
        view = new ScrollViewer { Content = room, HorizontalScrollMode = ScrollMode.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled, IsTabStop = false };
        several = SoftButton.Action(Texts.LinkMap_Several, model.AskSeveral, height: 24).Id("fd.linkMap.several");
        picked = SoftButton.Action(Texts.LinkMap_LinkMany, () => model.AskSheet(null, model.Picked), height: 24).Id("fd.linkMap.picked");
        Content = Kit.Column(0, offline, view, fold, Kit.Rule("Divider"), Kit.Line(8, ("*", summary), ("Auto", picked), ("Auto", several)).With(g => g.Padding = new Thickness(16, 10, 16, 10)), Kit.Rule("Divider"), details);
        this.Named(Texts.LinkMap_Name, "fd.linkMap");
        canvas.Tapped += (_, e) => { if (ReferenceEquals(e.OriginalSource, canvas)) model.Select(null); };
        PreviewKeyDown += Keys;
        void Sheet(string? source, IReadOnlyList<string> preset) => services.Shell.Overlays.Show(LinkSheetView.Id, new LinkSheetModel(services, model, source, preset));
        this.While(() => { model.Changed += Draw; model.SheetAsked += Sheet; _ = model.LoadAsync(); Draw(); }, () => { model.Changed -= Draw; model.SheetAsked -= Sheet; });
    }

    /// <summary>Arrows choose, Space picks, + and - zoom, 0 fits. Not in a field.</summary>
    private void Keys(object _, KeyRoutedEventArgs e)
    {
        if (!ReferenceEquals(e.OriginalSource, this) || RowSurface.Down(VirtualKey.Control)) return;
        switch (e.Key)
        {
            case VirtualKey.Down or VirtualKey.Right: model.Step(1); break;
            case VirtualKey.Up or VirtualKey.Left: model.Step(-1); break;
            case VirtualKey.Space: model.TogglePicked(); break;
            case VirtualKey.Add or (VirtualKey)187: model.SetZoom(model.Zoom + 0.25); break;
            case VirtualKey.Subtract or (VirtualKey)189: model.SetZoom(model.Zoom - 0.25); break;
            case VirtualKey.Number0 or VirtualKey.NumberPad0: model.SetZoom(1); break;
            default: return;
        }
        e.Handled = true;
    }

    private void Draw()
    {
        var map = model.Map;
        offline.Shown(model.Offline);
        summary.Text = map.summary;
        var n = model.Picked.Count;
        picked.Shown(n > 0);
        var words = (n == 1 ? Texts.LinkMap_LinkOne : Texts.LinkMap_LinkMany).Fill(("count", n));
        picked.Named(words);
        if (picked.Content is Panel { Children: [TextBlock t] }) t.Text = words;
        Fold(map);
        Paint(map);
        details.Content = Details();
    }

    private void Fold(LinkMap map)
    {
        fold.Children.Clear();
        fold.Shown(map.canFold);
        if (!map.canFold) return;
        if (map.cluster is not null) fold.Children.Add(SoftButton.Action(Texts.LinkMap_ShowAll, () => model.Expand(true), height: 24));
        else
        {
            fold.Children.Add(SoftButton.Action(Texts.LinkMap_ShowFirst.Fill(("count", 6)), () => model.Expand(false), height: 24));
            fold.Children.Add(SoftButton.Action(Texts.LinkMap_Collapse, () => model.Expand(false), height: 24));
        }
    }

    // The map

    private void Paint(LinkMap map)
    {
        var targets = map.nodes.Where(n => n.kind == LinkNodeKind.Target).ToList();
        var middle = map.shownPeers.Count + (map.cluster is null ? 0 : 1);
        var height = Math.Max(179, Math.Max(Math.Max(middle, targets.Count), 1) * RowStep + 50);
        const double width = 790;
        (canvas.Width, canvas.Height) = (width, height);
        (zoom.ScaleX, zoom.ScaleY) = (model.Zoom, model.Zoom);
        (room.Width, room.Height) = (width * model.Zoom, height * model.Zoom);
        var at = new Dictionary<string, Point> { [model.Me.id] = new(120, 60) };
        for (var i = 0; i < map.shownPeers.Count; i++) at[map.shownPeers[i]] = new(400, 60 + i * RowStep);
        for (var i = 0; i < targets.Count; i++) at[targets[i].id] = new(680, 60 + i * RowStep);
        if (map.cluster is { } c) foreach (var id in c.ids) at[id] = new(400, 60 + map.shownPeers.Count * RowStep);
        canvas.Children.Clear();
        foreach (var e in map.edges) if (at.TryGetValue(e.from, out var a) && at.TryGetValue(e.to, out var b)) canvas.Children.Add(Arrow(a, b, e, e.from == model.Selected || e.to == model.Selected));
        if (map.nodes.Count == 1) Place(Kit.Text(Texts.LinkMap_Empty, 12, "SettingsMuted", wrap: true).With(x => { x.Width = 260; x.TextAlignment = TextAlignment.Center; }), new(400, 60), 260, 20);
        foreach (var node in map.nodes) if (at.TryGetValue(node.id, out var p) && map.cluster?.ids.Contains(node.id) != true) Place(Card(node), p, CardWidth, 48);
        if (map.cluster is { } cluster) Place(Cluster(cluster), at[cluster.ids[0]], CardWidth, 40);
    }

    private void Place(FrameworkElement e, Point center, double width, double height)
    {
        Canvas.SetLeft(e, center.X - width / 2);
        Canvas.SetTop(e, center.Y - height / 2);
        canvas.Children.Add(e);
    }

    /// <summary>From the right side of a card to the left side of the other; two that go both ways bend apart.</summary>
    private static Path Arrow(Point from, Point to, LinkEdge edge, bool strong)
    {
        var back = to.X < from.X;
        var a = new Point(from.X + (back ? -85 : 85), from.Y);
        var b = new Point(to.X + (back ? 85 : -85), to.Y);
        var bend = edge.bothWays ? back ? 14 : -14 : 0;
        var control = new Point((a.X + b.X) / 2, (a.Y + b.Y) / 2 + bend);
        var angle = Math.Atan2(b.Y - control.Y, b.X - control.X);
        Point Head(double turn) => new(b.X - 7 * Math.Cos(angle + turn), b.Y - 7 * Math.Sin(angle + turn));
        var curve = new PathFigure { StartPoint = a, Segments = { new QuadraticBezierSegment { Point1 = control, Point2 = b } } };
        var head = new PathFigure { StartPoint = Head(0.45), Segments = { new LineSegment { Point = b }, new LineSegment { Point = Head(-0.45) } } };
        return new Path { Data = new PathGeometry { Figures = { curve, head } }, Stroke = strong ? Tokens.Brush("SettingsStrong", 0.8) : Tokens.Brush("SettingsMuted", 0.55), StrokeThickness = strong ? 1.75 : 1.25, IsHitTestVisible = false }.Decorative();
    }

    private Grid Card(LinkNode n)
    {
        var chosen = n.id == model.Selected;
        var tick = model.Picked.Contains(n.id) ? Kit.Icon(AppIcon.Check, 12, "Accent") : null;
        var words = Kit.Column(1, Kit.Text(n.name, 12, "SettingsStrong", FontWeights.SemiBold), Kit.Text(n.subtitle, 11, "SettingsMuted"));
        var linkable = n.kind != LinkNodeKind.Target;
        var face = Kit.Line(8, ("Auto", Kit.Icon(n.kind == LinkNodeKind.This ? AppIcon.Laptop : AppIcon.Server, 16, "SettingsMuted")), ("*", words), ("Auto", tick), ("18", linkable ? new Border() : null));
        var b = new SoftButton
        {
            Width = CardWidth, Height = Math.Min(60, 48 * ForgeKit.TextScale), CornerRadius = new CornerRadius(9), Padding = new Thickness(10, 0, 8, 0), HorizontalContentAlignment = HorizontalAlignment.Stretch, Content = face, IsTabStop = false,
            Background = Tokens.Brush("AuCard"), BorderBrush = chosen ? Tokens.Brush("Accent") : Tokens.Brush("SettingsStrong", 0.18), BorderThickness = new Thickness(chosen ? 1.5 : 1),
        }.Does(() => { model.Select(n.id); Focus(FocusState.Programmatic); }).Tip($"{n.name}\n{n.subtitle}").Named(Texts.LinkMap_Node.Fill(("name", n.name), ("subtitle", n.subtitle)), "fd.linkMap.node." + n.id).State(chosen ? "selected" : "");
        var both = new Grid { Children = { b }, Opacity = model.Matches(n) ? 1 : 0.35, AllowDrop = true };
        if (linkable) both.Children.Add(Plus(n));
        both.DragOver += (_, e) =>
        {
            if (dragged is null || dragged == n.id) return;
            e.AcceptedOperation = Windows.ApplicationModel.DataTransfer.DataPackageOperation.Link;
            e.DragUIOverride.Caption = n.name;
            e.Handled = true;
        };
        both.Drop += (_, e) =>
        {
            if (dragged is not { } from || from == n.id) return;
            dragged = null;
            e.Handled = true;
            model.AskSheet(from, n.id);
        };
        return both;
    }

    /// <summary>The handle: dragged on another machine, or pressed, it links them.</summary>
    private Handle Plus(LinkNode n)
    {
        var name = Texts.LinkMap_LinkFrom.Fill(("name", n.name));
        var handle = new Handle(() => model.AskSheet(n.id));
        handle.Tip(name).Named(name, "fd.linkMap.link." + n.id);
        handle.DragStarting += (_, e) =>
        {
            dragged = n.id;
            e.Data.SetText(n.id);
            e.Data.RequestedOperation = Windows.ApplicationModel.DataTransfer.DataPackageOperation.Link;
        };
        return handle;
    }

    /// <summary>A round "+" that can be dragged: a button would keep the pointer.</summary>
    private sealed partial class Handle : RowSurface
    {
        private readonly Border face = new() { Width = 18, Height = 18, CornerRadius = new CornerRadius(9), Child = Kit.Text("+", 12, "SettingsMuted").With(t => { t.HorizontalAlignment = HorizontalAlignment.Center; t.VerticalAlignment = VerticalAlignment.Center; }) };
        private readonly Action press;

        public Handle(Action press)
        {
            this.press = press;
            (IsTabStop, CanDrag) = (false, true);
            (HorizontalAlignment, VerticalAlignment, Margin) = (HorizontalAlignment.Right, VerticalAlignment.Center, new Thickness(0, 0, 8, 0));
            Content = face;
            Hovered(false);
        }

        protected override void Press(bool ctrl, bool shift) => press();
        protected override void Hovered(bool on) => face.Background = Tokens.Brush(on ? "SettingsFillHover" : "SettingsFill");
    }

    private Grid Cluster(LinkCluster c)
    {
        var edge = new Rectangle { RadiusX = 9, RadiusY = 9, Stroke = Tokens.Brush("SettingsMuted"), StrokeThickness = 1, StrokeDashArray = [4, 3], IsHitTestVisible = false };
        var b = new SoftButton { Width = CardWidth, Height = 40, CornerRadius = new CornerRadius(9), Content = Kit.Text(c.label, 12, "SettingsStrong", FontWeights.SemiBold), IsTabStop = false }.Colors("AuCard", "SettingsFillHover").Does(() => model.Expand(true)).Named(c.spoken, "fd.linkMap.cluster");
        return new Grid { Children = { b, edge } };
    }

    // The machine that is chosen

    private FrameworkElement Details()
    {
        if (model.Selected is not { } id || model.Node(id) is not { } n || model.Details is not { } d) return Kit.Text(Texts.LinkMap_Select, 13, "SettingsMuted").Pad(16, 16, 16, 16);
        TextBlock Note(string text) => Kit.Text(text, 12, "SettingsMuted", wrap: true);
        var several = n.kind == LinkNodeKind.Peer ? SoftButton.Action(Texts.LinkMap_Several, () => model.AskSheet(id), height: 24) : null;
        return new NamedGroup(Kit.Column(12,
            Kit.Row(8, Kit.Text(n.name, 14, "SettingsStrong", FontWeights.SemiBold).Heading(3), Kit.Text(n.status, 12, "SettingsMuted")), model.Error.Length > 0 ? Kit.Text(model.Error, 12, "Removed", wrap: true) : null, d.note is { } note ? Note(note) : null,
            d.linksNote is { } two ? Note(two) : null, d.links.Count == 0 ? null : Kit.Column(6, [.. d.links.Select(e => Link(e, d.canLinkBack ? () => model.AskSheet(id, model.Me.id) : null))]),
            d.outgoingTitle is { } outgoing ? List(outgoing, d.outgoing, e => e.to, several) : null, n.kind == LinkNodeKind.Target ? null : List(d.incomingTitle, d.incoming, e => e.from, null),
            n.kind == LinkNodeKind.This ? null : Kit.Line(12, ("Auto", Kit.Text(Texts.LinkMap_Addresses, 12, "SettingsMuted")), ("*", Kit.Text(n.endpoint, 11, "SettingsStrong", mono: true).With(t => t.IsTextSelectionEnabled = true)))).Pad(16, 16, 16, 16)).Named(n.name, "fd.linkMap.details");
    }

    private StackPanel List(string title, IReadOnlyList<LinkEdge> edges, Func<LinkEdge, string> other, UIElement? action)
    {
        var rows = Kit.Column(2);
        var count = Kit.Text("", 11, "SettingsMuted");
        void Fill()
        {
            var shown = edges.Where(e => model.NameOf(other(e)).Contains(filter, StringComparison.CurrentCultureIgnoreCase)).ToList();
            count.Text = Texts.LinkMap_Shown.Fill(("shown", shown.Count), ("total", edges.Count));
            rows.Children.Clear();
            if (edges.Count == 0) rows.Children.Add(Kit.Text(Texts.LinkMap_NoLinks, 12, "SettingsMuted"));
            rows.Fill(shown.Select(e => SoftButton.OfRow(Kit.Row(6, Kit.Text(model.NameOf(other(e)), 12, "SettingsStrong"), Kit.Text(e.accessLabel, 11, "SettingsMuted")), () => model.Select(other(e)), 24, 5).Named($"{model.NameOf(other(e))}, {e.accessLabel}")));
        }
        Grid? search = null;
        if (edges.Count > 5)
        {
            var box = Fields.Text(filter, Texts.LinkMap_Filter, 200, label: Texts.LinkMap_FilterLabel);
            box.TextChanged += (_, _) => { filter = box.Text; Fill(); };
            search = Kit.Line(8, ("Auto", box), ("*", count));
        }
        Fill();
        return Kit.Column(6, Kit.Line(8, ("*", Kit.Text(title, 12, "SettingsStrong", FontWeights.Medium)), ("Auto", action)), search, rows);
    }

    private Grid Link(LinkEdge e, Action? back)
    {
        var busy = model.Forgetting is { } f && f.from == e.from && f.to == e.to;
        var forget = SoftButton.Action(busy ? Texts.LinkMap_Forgetting : Texts.LinkMap_Forget, () => _ = model.ForgetAsync(e), destructive: true, height: 24).Id($"fd.linkMap.forget.{e.from}.{e.to}");
        forget.IsEnabled = model.Forgetting is null;
        return Kit.Line(6, ("*", Kit.Row(6, Kit.Text(model.NameOf(e.from), 12, "SettingsStrong", FontWeights.Medium), Kit.Icon(AppIcon.GoForward, 11, "SettingsMuted").Named(Texts.LinkMap_LinksTo), Kit.Text(model.NameOf(e.to), 12, "SettingsStrong", FontWeights.Medium),
            Kit.Text(Texts.LinkMap_Access.Fill(("access", e.accessLabel)), 11, "SettingsMuted"))), ("Auto", back is null ? null : SoftButton.Action(Texts.LinkMap_LinkBack, back, height: 24)), ("Auto", forget));
    }
}

/// <summary>"Link several machines from …": which ones, what their agents may do, and back.</summary>
internal sealed partial class LinkSheetView : UserControl
{
    public const string Id = "machines.link";

    public LinkSheetView(LinkSheetModel model, Action close)
    {
        IsTabStop = false;
        var top = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
        var address = Fields.Text(model.Address, Texts.LinkSheet_AddressPlaceholder, 320, true, label: Texts.LinkSheet_Address).Id("fd.linkSheet.address");
        address.HorizontalAlignment = HorizontalAlignment.Left;
        address.TextChanged += (_, _) => model.Address = address.Text;
        var place = Kit.Column(4, Kit.Text(Texts.LinkSheet_Address, 12, "SettingsMuted", FontWeights.Medium), address);
        var levels = Rust.MapAccessLevels();
        var detail = Kit.Text("", 11, "SettingsMuted", wrap: true);
        var access = Fields.Picker(model.Access, [.. levels.Select(l => new PickerOption(l.id, l.label))], v => model.Access = v, Texts.LinkSheet_Access, false).Id("fd.linkSheet.access");
        access.HorizontalAlignment = HorizontalAlignment.Left;
        var back = new CheckBox { IsChecked = model.AlsoBack, MinWidth = 0, VerticalContentAlignment = VerticalAlignment.Top }.Id("fd.linkSheet.back");
        back.Click += (_, _) => model.AlsoBack = back.IsChecked == true;
        var foot = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
        var scroll = new ScrollViewer { MaxHeight = 640, IsTabStop = false, Content = Kit.Column(14, top, Kit.Column(6, Kit.Text(Texts.LinkSheet_Access, 12, "SettingsStrong", FontWeights.Medium), access, detail, Kit.Text(Texts.LinkSheet_AccessNote, 11, "SettingsMuted", wrap: true)), back, place) };
        var card = Kit.Box(Kit.Column(14, scroll, foot), "Popover", "Hairline", 12, new Thickness(20)).With(b => { b.Width = 460; Motion.Shadow(b, 48); b.TakesFocus(); });
        Content = card;
        void Draw()
        {
            var s = model.Sheet;
            card.Named(s.title, "fd.linkSheet");
            detail.Text = levels.Find(l => l.id == model.Access)?.detail ?? "";
            TextBlock Note(string text) => Kit.Text(text, 11, "SettingsMuted", wrap: true);
            top.Content = Kit.Column(14, [Kit.Column(4, Kit.Text(s.title, 16, "SettingsStrong", FontWeights.SemiBold, wrap: true).Heading(1), Kit.Text(Texts.LinkSheet_Text, 12, "SettingsMuted", wrap: true)),
                s.empty is { } none ? Kit.Text(none, 13, "SettingsMuted", wrap: true) : Machines(s), .. s.notes.Select(Note), s.summary is { } end ? Kit.Text(end, 12, "SettingsMuted", wrap: true).Named(end, "fd.linkSheet.summary") : null]);
            back.Shown(s.offersBack);
            back.IsEnabled = access.IsHitTestVisible = !model.Busy;
            access.Opacity = model.Busy ? 0.5 : 1;
            var words = Texts.LinkSheet_Back.Fill(("source", s.sourceName));
            back.Content = Kit.Column(1, Kit.Text(words, 13, "SettingsStrong", FontWeights.Medium, wrap: true), Kit.Text(Texts.LinkSheet_BackText.Fill(("source", s.sourceName)), 11, "SettingsMuted", wrap: true));
            back.Named(words);
            place.Shown(s.needsAddress);
            var leave = SoftButton.Action(model.Tried ? Texts.Publish_Done : Texts.Setting_Cancel, close).Id("fd.linkSheet.close");
            leave.IsEnabled = !model.Busy;
            var go = SoftButton.Action(s.button, () => _ = model.LinkAsync(), true).Id("fd.linkSheet.ok");
            go.IsEnabled = !model.Busy && s.chosen.Count > 0;
            foot.Content = Kit.Row(8, leave, s.showsButton ? go : null).With(r => r.HorizontalAlignment = HorizontalAlignment.Right);
        }
        StackPanel Machines(MapLinkSheet s)
        {
            var all = SoftButton.Action(s.allSelected ? Texts.LinkSheet_None : Texts.LinkSheet_All, model.PickAll, height: 24).Id("fd.linkSheet.all");
            all.IsEnabled = s.canSelect;
            var rows = Kit.Column(0, [.. s.rows.Select(r =>
            {
                var tick = ForgeKit.Check("", r.selected, on => model.Pick(r.id, on), r.name).Id("fd.linkSheet.pick." + r.id);
                tick.IsEnabled = !model.Busy && !r.done;
                return Kit.Line(8, ("Auto", tick), ("Auto", Kit.Icon(r.isThis ? AppIcon.Laptop : AppIcon.Server, 15, "SettingsMuted")), ("*", Kit.Column(1, Kit.Text(r.name, 13, "SettingsStrong", FontWeights.Medium), r.error is { } why ? Kit.Text(why, 11, "Removed", wrap: true) : null)),
                    ("Auto", r.status.Length > 0 ? Kit.Text(r.status, 11, "SettingsMuted") : null)).With(g => { g.MinHeight = 34; g.Padding = new Thickness(10, 2, 10, 2); });
            })]);
            return Kit.Column(6, Kit.Line(8, ("*", Kit.Text(Texts.LinkSheet_Computers, 12, "SettingsStrong", FontWeights.Medium)), ("Auto", all)), Kit.Box(rows, border: "CardBorder"));
        }
        this.While(() => { model.Changed += Draw; Draw(); }, () => model.Changed -= Draw);
    }
}
