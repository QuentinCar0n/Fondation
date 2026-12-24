using Fondation.App.Controls;
using Fondation.App.Git;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.GitViews;

/// <summary>The window that resolves conflicts (MergeConflicts.swift): the files on the left, the blocks of one on the right.</summary>
internal sealed partial class ConflictsView : UserControl
{
    private readonly AppServices services;
    private readonly ConflictsModel model;
    private readonly Action close;
    private readonly Part head, error, files, body;

    public ConflictsView(AppServices services, ConflictsModel model, Action close)
    {
        (this.services, this.model, this.close) = (services, model, close);
        IsTabStop = false;
        head = new Part(() => (model.State, model.Busy), Head);
        error = new Part(() => model.Error, () => model.Error.Length == 0 ? null : Kit.Text(model.Error, 12, "Stop", wrap: true).With(t => { t.IsTextSelectionEnabled = true; t.Margin = new Thickness(14, 6, 14, 6); }).Id("fd.conflicts.error"));
        files = new Part(() => (model.State, model.Selected), Files);
        var picks = 0;
        var none = new Part(() => Going(model.State), () => Going(model.State) ? null : Kit.Text(Texts.Conflict_None, 13, "TextMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Center));
        body = new Part(() => (model.File, model.Selected, model.Manual is null, model.ShowBase, model.Busy, model.State, picks), Detail);
        var going = Kit.Line(0, ("230", files), ("1", new Border { Background = Tokens.Brush("Hairline") }), ("*", body));
        var place = new Grid { Children = { none, going } };
        var card = Kit.Box(Kit.Stack(0, ("Auto", head), ("Auto", Kit.Rule()), ("Auto", error), ("*", place)), "Canvas", "Hairline", 12).With(b => Motion.Shadow(b, 48));
        Content = card.Named(Texts.Conflict_Title, "fd.conflicts");
        void Draw()
        {
            // A choice changes no object: it is counted.
            picks++;
            foreach (var p in new[] { head, error, files, body, none }) p.Refresh();
            going.Shown(Going(model.State));
        }
        this.While(() =>
        {
            model.Changed += Draw;
            model.Finished += close;
            Fit();
            if (XamlRoot is { } root) root.Changed += Resized;
            _ = model.LoadAsync();
        }, () =>
        {
            model.Changed -= Draw;
            model.Finished -= close;
        });
        void Resized(XamlRoot _, XamlRootChangedEventArgs __) => Fit();
    }

    /// <summary>860 x 560 at least, and most of a larger window.</summary>
    private void Fit()
    {
        if (XamlRoot?.Size is not { } size) return;
        Width = Math.Min(size.Width - 24, Math.Max(860, size.Width * 0.8));
        Height = Math.Min(size.Height - 24, Math.Max(560, size.Height * 0.82));
    }

    private static bool Going(ConflictState? s) => s?.operation is not null;

    private UIElement Head()
    {
        var s = model.State;
        var title = Kit.Column(2, Kit.Text(Going(s) ? s!.title : Texts.Conflict_Title, 14, "TextStrong", FontWeights.SemiBold).Heading(1).Id("fd.conflicts.title"), Going(s) ? Kit.Text(s!.progress, 11.5, "TextMuted").Id("fd.conflicts.progress") : null);
        var abort = SoftButton.Action(Texts.Conflict_Abort, () => _ = Abort()).Id("fd.conflicts.abort");
        var go = SoftButton.Action(s?.operation == "merge" ? Texts.Conflict_CommitMerge : Texts.Conflict_Continue, () => _ = model.ContinueAsync(), true).Id("fd.conflicts.continue");
        go.IsEnabled = s?.canContinue == true && !model.Busy;
        abort.IsEnabled = !model.Busy;
        return Kit.Line(8, ("*", title), ("Auto", model.Busy ? ForgeKit.Ring() : null), ("Auto", Going(s) ? abort : null), ("Auto", Going(s) ? go : null), ("Auto", SoftButton.Action(Texts.Conflict_Done, close).Id("fd.conflicts.done"))).With(g => g.Padding = new Thickness(14, 10, 14, 10));
    }

    private async Task Abort()
    {
        if (await Dialogs.AskAsync(XamlRoot, Texts.Conflict_AbortTitle.Fill(("operation", model.State?.operation ?? "merge")), Texts.Conflict_AbortText, Texts.Conflict_Abort, true)) await model.AbortAsync();
    }

    private UIElement Files()
    {
        var rows = Kit.Column(2, [.. (model.State?.files ?? []).Select(f =>
        {
            var face = Kit.Line(7, ("Auto", f.resolved ? Kit.Icon(AppIcon.CheckCircle, 14, "Done") : ForgeKit.Mark(AppIcon.Warning, 14, Tokens.Fixed(ForgeKit.Amber))),
                ("*", Kit.Column(1, Kit.Text(f.path[(f.path.LastIndexOf('/') + 1)..], 12.5, "Text"), Kit.Text(f.resolved ? Texts.Conflict_IsResolved : f.kindLabel, 10.5, "TextMuted")))).With(g => g.Padding = new Thickness(8, 5, 8, 5));
            return SoftButton.OfRow(face, () => _ = model.OpenAsync(f.path), 36, 6).Colors(model.Selected == f.path ? "FgActiveTab" : null, "FgHover").Tip(f.path)
                .Named(f.resolved ? Texts.Conflict_FileResolved.Fill(("path", f.path)) : Texts.Conflict_FileKind.Fill(("path", f.path), ("kind", f.kindLabel)), "fd.conflicts.file." + f.path).State(model.Selected == f.path ? "selected" : "");
        })]);
        return new Border { Background = Tokens.Brush("Sidebar"), CornerRadius = new CornerRadius(0, 0, 0, 12), Child = new ScrollViewer { Content = rows.Pad(8, 8, 8, 8), IsTabStop = false } };
    }

    private UIElement Detail()
    {
        if (model.File is not { } f) return model.Selected is null || model.Error.Length > 0 ? Kit.Text(Texts.Conflict_Select, 13, "TextMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Center) : ForgeKit.Ring();
        UIElement content;
        if (f.resolved)
        {
            content = f.working is { } text ? Scrolled(Kit.Text(text, 12, "Text", mono: true).With(t => { t.IsTextSelectionEnabled = true; t.VerticalAlignment = VerticalAlignment.Top; })) : Kit.Text(Texts.Conflict_FileRemoved, 13, "TextMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Center);
        }
        else if (model.Manual is not null)
        {
            var box = ForgeKit.Editor(model.Manual, "", f.path, 200, double.PositiveInfinity, 12).Id("fd.conflicts.manual");
            box.FontFamily = Families.Mono;
            box.TextWrapping = TextWrapping.NoWrap;
            // TextBox writes \r for a new line.
            box.TextChanged += (_, _) => model.Manual = box.Lines();
            content = box.Pad(12, 8, 12, 12);
        }
        else if (f.binary || f.segments.Count == 0) content = Sides(f);
        else content = Segments(f);
        return Kit.Stack(0, ("Auto", Toolbar(f)), ("Auto", Kit.Rule()), ("*", content));
    }

    private static ScrollViewer Scrolled(UIElement content) => new() { Content = content, Padding = new Thickness(12), HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, IsTabStop = false };

    private UIElement Sides(ConflictFileDetail f)
    {
        var ours = f.ours is null && !f.binary ? Texts.Conflict_DeleteOurs : Texts.Conflict_KeepOurs;
        var theirs = f.theirs is null && !f.binary ? Texts.Conflict_DeleteTheirs : Texts.Conflict_KeepTheirs;
        var column = Kit.Column(12, Kit.Text(f.binary ? Texts.Conflict_Binary : Texts.Conflict_DeletedSide, 13, "TextMuted", wrap: true),
            Kit.Row(8, SoftButton.Action(ours, () => _ = model.TakeSideAsync(ConflictChoice.Ours)).Id("fd.conflicts.ours"), SoftButton.Action(theirs, () => _ = model.TakeSideAsync(ConflictChoice.Theirs)).Id("fd.conflicts.theirs")).With(r => r.HorizontalAlignment = HorizontalAlignment.Center));
        column.HorizontalAlignment = HorizontalAlignment.Center;
        column.VerticalAlignment = VerticalAlignment.Center;
        return column;
    }

    private UIElement Toolbar(ConflictFileDetail f)
    {
        var name = PullPageView.PathText(f.path, 12.5, "TextStrong").With(t => { t.FontWeight = FontWeights.Medium; });
        var count = f.resolved || f.conflictCount == 0 ? null : Kit.Text(f.conflictCount == 1 ? Texts.Conflict_One : Texts.Conflict_Count.Fill(("count", f.conflictCount)), 11, "TextMuted");
        var row = Kit.Row(6);
        SoftButton Add(string title, Action click, string id, string tip = "", bool main = false, bool enabled = true)
        {
            var b = SoftButton.Action(title, click, main, height: 24).Tip(tip).Id("fd.conflicts." + id);
            b.IsEnabled = enabled && !model.Busy;
            row.Children.Add(b);
            return b;
        }
        if (model.Manual is not null)
        {
            Add(Texts.Setting_Cancel, () => model.StartManual(false), "manual.cancel");
            Add(Texts.Conflict_SaveManual, () => _ = model.SaveManualAsync(), "manual.save", main: true);
        }
        else if (!f.resolved)
        {
            var blocks = f.segments.Count > 0;
            if (blocks) Add(Texts.Conflict_Base, model.ToggleBase, "base", Texts.Conflict_BaseTip).State(model.ShowBase ? "on" : "").Colors(model.ShowBase ? "FgActiveTab" : "SettingsFillStrong", "SettingsFillStrongHover");
            SoftButton? all = null;
            all = Add(Texts.Conflict_AcceptAll, () =>
            {
                List<ActivityMenuItem> items =
                [
                    new("all.ours", Texts.Conflict_AllOurs.Fill(("label", model.State?.oursLabel ?? "HEAD"))) { Run = () => _ = model.TakeSideAsync(ConflictChoice.Ours) },
                    new("all.theirs", Texts.Conflict_AllTheirs.Fill(("label", model.State?.theirsLabel ?? Texts.Conflict_Incoming))) { Run = () => _ = model.TakeSideAsync(ConflictChoice.Theirs) },
                ];
                if (blocks) items.AddRange([new("every.ours", Texts.Conflict_OursEvery) { SeparatorBefore = true, Run = () => model.ChooseAll(ConflictChoice.Ours) },
                    new("every.theirs", Texts.Conflict_TheirsEvery) { Run = () => model.ChooseAll(ConflictChoice.Theirs) }, new("every.both", Texts.Conflict_BothEvery) { Run = () => model.ChooseAll(ConflictChoice.Both) }]);
                Activity.ShowMenu(all!, items, true);
            }, "acceptAll");
            if (!f.binary)
            {
                Add(Texts.Conflict_Edit, () => model.StartManual(true), "edit", Texts.Conflict_EditTip);
                Add(Texts.Conflict_Mark, () => _ = model.MarkAsync(), "mark", Texts.Conflict_MarkTip);
            }
            if (blocks) Add(Texts.Conflict_Apply, () => _ = model.ApplyAsync(), "apply", model.AllChosen ? Texts.Conflict_ApplyTip : Texts.Conflict_ApplyWait, true, model.AllChosen);
        }
        return Kit.Line(8, ("Auto", name), ("*", count ?? (UIElement)new Border()), ("Auto", row)).With(g => g.Padding = new Thickness(12, 8, 12, 8));
    }

    private double place;

    /// <summary>The blocks; the scroll stays where it was when a choice draws them again.</summary>
    private ScrollViewer Segments(ConflictFileDetail f)
    {
        var column = Kit.Column(10);
        foreach (var s in f.segments)
        {
            switch (s)
            {
                case ConflictSegment.Common c:
                    column.Children.Add(Kit.Column(0, [.. c.folded.Select(l => Kit.Text(l.text.Length == 0 ? " " : l.text, 11.5, l.skipped ? "TextDim" : "TextMuted", mono: true))]));
                    break;
                case ConflictSegment.Conflict c: column.Children.Add(Block(c)); break;
            }
        }
        var scroll = new ScrollViewer { Content = column, Padding = new Thickness(12), IsTabStop = false };
        var at = model.Selected == shown ? place : 0;
        shown = model.Selected;
        scroll.Loaded += (_, _) => scroll.ChangeView(null, at, null, true);
        scroll.ViewChanged += (_, _) => place = scroll.VerticalOffset;
        return scroll;
    }

    private string? shown;

    private Border Block(ConflictSegment.Conflict c)
    {
        var choice = model.ChoiceOf(c.index);
        SoftButton Mini(string title, ConflictChoice to) => ForgeKit.Chrome(title, () => model.Choose(c.index, to), height: 22).Colors(choice == to ? "AccentSoft" : "AuControl", "AuFgHover", choice == to ? "Accent" : "AuControlBorder").State(choice == to ? "selected" : "").Id($"fd.conflicts.{c.index}.{to}");
        var head = Kit.Line(6, ("Auto", Kit.Text(Texts.Conflict_Block.Fill(("number", c.index + 1)), 11.5, "TextStrong", FontWeights.SemiBold)), ("*", choice is { } now ? Kit.Text("· " + Rust.ConflictChoiceCaption(now), 11.5, "TextMuted") : new Border()),
            ("Auto", Kit.Row(4, Mini(Texts.Conflict_Ours, ConflictChoice.Ours), Mini(Texts.Conflict_Theirs, ConflictChoice.Theirs), Mini(Texts.Conflict_Both, ConflictChoice.Both), model.ShowBase ? Mini(Texts.Conflict_Base, ConflictChoice.Base) : null,
                ForgeKit.Chrome(Texts.Conflict_Edit, () => model.Edit(c.index, c.ours), height: 22).Id($"fd.conflicts.{c.index}.edit"))));
        TextBox? box = null;
        if (choice == ConflictChoice.Custom)
        {
            box = ForgeKit.Editor(model.CustomOf(c.index), "", $"{Texts.Conflict_Edit} {c.index + 1}", 80, 260, 11.5).Id($"fd.conflicts.{c.index}.custom");
            box.FontFamily = Families.Mono;
            box.TextChanged += (_, _) => model.Write(c.index, box.Lines());
        }
        string Title(string side, string? label) => string.IsNullOrEmpty(label) ? side : Texts.Conflict_Pane.Fill(("title", side), ("label", label));
        Border Pane(string title, string text, string brush, bool chosen) => new()
        {
            CornerRadius = new CornerRadius(6), BorderThickness = new Thickness(1), Padding = new Thickness(8), Background = Tokens.Brush(brush, 0.07), BorderBrush = chosen ? Tokens.Brush(brush, 0.7) : Tokens.Brush("Hairline"),
            Child = Kit.Column(4, Kit.Text(title, 10.5, brush, FontWeights.SemiBold).Tip(title), Kit.Text(text.Length == 0 ? Texts.Conflict_Empty : text.TrimEnd('\n'), 11.5, text.Length == 0 ? "TextDim" : "Text", wrap: true, mono: true).With(t => { t.IsTextSelectionEnabled = true; t.VerticalAlignment = VerticalAlignment.Top; })),
        };
        var panes = Kit.Line(6, ("*", Pane(Title(Texts.Conflict_Ours, model.State?.oursLabel), c.ours, "Added", choice == ConflictChoice.Ours)), ("*", Pane(Title(Texts.Conflict_Theirs, model.State?.theirsLabel), c.theirs, "AuBlue", choice == ConflictChoice.Theirs)),
            ("*", model.ShowBase ? Pane(Texts.Conflict_Base, c.@base, "TextMuted", choice == ConflictChoice.Base) : null));
        return Kit.Box(Kit.Column(8, head, box, panes), "CardBg", "CardBorder", 9, new Thickness(10));
    }
}
