using Fondation.App.ChatViews;
using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using uniffi.fondation_client_core;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.Composer;

/// <summary>What the agent may do without asking: four squares, and the words of the one chosen or pointed at (PermissionsPanel).</summary>
public sealed partial class PermissionsPanel : UserControl
{
    public PermissionsPanel(ComposerViewModel composer, Action close)
    {
        IsTabStop = false;
        Width = 296;
        var title = Kit.Text("", 14, "Fg").With(t => t.MinHeight = 20);
        var words = Kit.Text("", 12, "FgMuted", wrap: true).With(t => { t.Width = 272; t.MinHeight = 32; });
        void Say(PermissionMode m) { title.Text = m.title; words.Text = m.detail; }
        var squares = new Grid();
        var now = Rust.PermissionMode(composer.Mode);
        foreach (var m in Rust.PermissionModes())
        {
            var on = m.mode == now.mode;
            squares.ColumnDefinitions.Add(new ColumnDefinition());
            var b = new SoftButton { MinHeight = 24, HorizontalAlignment = HorizontalAlignment.Stretch, CornerRadius = new CornerRadius(6), Content = Kit.Icon(IconOf(m.mode), 14, on ? "Fg" : "FgMuted") }
                .Colors(on ? "Fg08" : null, "Fg06").Does(() => { composer.SetMode(m.mode); close(); }).Tip(m.title).Named(m.title, "fd.permission." + m.mode).State(on ? "selected" : "");
            AutomationProperties.SetHelpText(b, m.detail);
            b.PointerEntered += (_, _) => Say(m);
            b.GotFocus += (_, _) => Say(m);
            b.PointerExited += (_, _) => Say(now);
            Grid.SetColumn(b, squares.ColumnDefinitions.Count - 1);
            squares.Children.Add(b);
        }
        Say(now);
        Content = Kit.Column(8, Kit.Text(Texts.Permissions_Title, 12, "FgMuted", FontWeights.Medium), Kit.Box(squares, "Fg04", radius: 8, padding: new Thickness(2)), title, words).Pad(12, 12, 12, 10).Named(Texts.Permissions_Title, "fd.permissions");
    }

    public static AppIcon IconOf(string mode) => mode switch { "supervised" => AppIcon.Lock, "auto_accept_edits" => AppIcon.Edit, "full_access" => AppIcon.Warning, _ => AppIcon.Shield };
}

/// <summary>The "+" of the composer: files, a folder, connectors, skills, permissions, the summary of the history (ComposerAttachMenu).</summary>
public sealed partial class AttachButton : UserControl
{
    private readonly AppServices services;
    private readonly ComposerViewModel composer;
    private readonly SoftButton plus, risk;

    public AttachButton(AppServices services, ComposerViewModel composer)
    {
        (this.services, this.composer) = (services, composer);
        IsTabStop = false;
        VerticalAlignment = VerticalAlignment.Center;
        plus = new SoftButton { Width = 30, Height = 30, CornerRadius = new CornerRadius(15), Content = Kit.Icon(AppIcon.Add) }.Colors("Fg06", "Fg08").Tip(Local ? Texts.Attach_TipLocal : Texts.Attach_Tip).Named(Local ? Texts.Attach_NameLocal : Texts.Attach_Name, "fd.composer.attach");
        AutomationProperties.SetHelpText(plus, Texts.Attach_Hint);
        plus.Click += (_, _) => Open(false);
        risk = new SoftButton { MinHeight = 28, Padding = new Thickness(8, 0, 8, 0) }.Does(() => Open(true)).Id("fd.composer.risk");
        Content = Kit.Row(4, plus, risk);
        void Property(object? _, System.ComponentModel.PropertyChangedEventArgs e) { if (e.PropertyName == nameof(ComposerViewModel.Mode)) Draw(); }
        this.While(() => { composer.PropertyChanged += Property; Draw(); }, () => composer.PropertyChanged -= Property);
        Draw();
    }

    private bool Local => services.Core.BaseUrl?.IsLoopback != false;

    /// <summary>A mode without questions stays in sight beside the button.</summary>
    private void Draw()
    {
        var m = Rust.PermissionMode(composer.Mode);
        risk.Shown(m.isWarning);
        risk.Content = Kit.Row(4, Kit.Icon(PermissionsPanel.IconOf(m.mode), 12, "ToneWarning"), Kit.Text(m.chipTitle, 12, "ToneWarning", FontWeights.Medium));
        risk.Tip($"{m.title}: {m.detail}").Named(m.accessibilityLabel);
    }

    private void Open(bool permissions)
    {
        var flyout = new Flyout { Placement = FlyoutPlacementMode.TopEdgeAlignedLeft, FlyoutPresenterStyle = Popups.Bare() };
        flyout.Content = permissions ? Permissions(flyout) : Panel(flyout);
        flyout.ShowAt(permissions ? risk : plus);
    }

    /// <summary>In the simple interface the mode is explained, not changed.</summary>
    private UIElement Permissions(Flyout flyout)
    {
        if (composer.Advanced) return new PermissionsPanel(composer, flyout.Hide);
        var m = Rust.PermissionMode(composer.Mode);
        return Kit.Column(6, Kit.Text(Texts.Permissions_Title, 12, "FgMuted", FontWeights.Medium), Kit.Row(6, Kit.Icon(PermissionsPanel.IconOf(m.mode), 14, m.isWarning ? "ToneWarning" : "Fg"), Kit.Text(m.title, 14, m.isWarning ? "ToneWarning" : "Fg")),
            Kit.Text(m.detail, 12, "FgMuted", wrap: true), Kit.Text(Texts.Permissions_ToChange.Fill(("title", Texts.Settings_ShowAdvanced)), 11, "FgMuted", wrap: true)).With(c => c.Width = 248).Pad(12, 12, 12, 12).Named(m.accessibilityLabel, "fd.permissions");
    }

    private StackPanel Panel(Flyout flyout)
    {
        SoftButton Row(AppIcon icon, string title, string detail, Action run, string id, string end = "", bool next = false, bool check = false, bool stays = false)
        {
            var line = Kit.Line(8, ("Auto", new Border { Width = 22, Height = 22, CornerRadius = new CornerRadius(6), Background = Tokens.Brush("Fg06"), Child = Kit.Icon(icon, 12, "Fg").With(i => i.HorizontalAlignment = HorizontalAlignment.Center) }), ("*", Kit.Text(title, 13, "Fg")),
                ("Auto", end.Length == 0 ? null : Kit.Text(end, 12, "FgMuted")), ("Auto", check ? Kit.Icon(AppIcon.Check, 11, "Fg") : null), ("Auto", next ? Kit.Icon(AppIcon.Next, 9) : null));
            line.Padding = new Thickness(5, 0, 8, 0);
            // The panel goes first: a dialog of Windows takes the window.
            return SoftButton.OfRow(line, () => { if (stays) { run(); return; } flyout.Hide(); DispatcherQueue.TryEnqueue(() => run()); }, 30, 8).Tip(detail).Named(title, "fd.attach." + id);
        }
        var mode = Rust.PermissionMode(composer.Mode);
        var panel = Kit.Column(1, Kit.Text(Texts.Attach_Title, 11, "FgMuted", FontWeights.SemiBold).Pad(9, 5, 9, 3),
            Row(AppIcon.File, Texts.Attach_Files, Texts.Attach_FilesDetail, () => _ = Pick(false), "files"), Row(AppIcon.Image, Texts.Attach_Photos, Texts.Attach_PhotosDetail, () => _ = Pick(true), "photos"),
            Local ? Row(AppIcon.Folder, Texts.Attach_Folder, Texts.Attach_FolderDetail, async () => { if (await services.PickFolderAsync() is { } f) composer.AddWord($"@{f} "); }, "folder") : null,
            Kit.Rule("Border", 6).Pad(6, 4, 6, 4), Row(AppIcon.Link, Texts.Attach_Connectors, Texts.Attach_ConnectorsDetail, () => services.OpenSettings("connectors"), "connectors"),
            composer.Advanced ? Row(AppIcon.Sparkle, Texts.Attach_Skills, Texts.Attach_SkillsDetail, () => composer.AddWord("$"), "skills") : null,
            Kit.Rule("Border", 6).Pad(6, 4, 6, 4), Row(PermissionsPanel.IconOf(mode.mode), Texts.Permissions_Title, mode.detail, () => flyout.Content = Permissions(flyout), "permissions", mode.chipTitle, next: true, stays: true));
        if (composer.Advanced && composer.CompactTokens is { } tokens)
        {
            var count = Rust.HistoryTokensText(tokens);
            var keep = composer.KeepHistory;
            panel.Children.Add(Row(AppIcon.Collapse, Texts.Attach_Compact, (keep ? Texts.Attach_CompactKeeps : Texts.Attach_CompactDoes).Fill(("tokens", count)), () => { composer.KeepHistory = !keep; flyout.Content = Panel(flyout); }, "compact", count, check: !keep, stays: true).State(keep ? "off" : "on"));
        }
        panel.Width = 240;
        panel.Padding = new Thickness(4);
        return panel.Named(Texts.Attach_Title, "fd.attach");
    }

    private async Task Pick(bool photos)
    {
        var picker = new Windows.Storage.Pickers.FileOpenPicker { SuggestedStartLocation = photos ? Windows.Storage.Pickers.PickerLocationId.PicturesLibrary : Windows.Storage.Pickers.PickerLocationId.DocumentsLibrary };
        foreach (var type in photos ? [".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic", ".heif", ".bmp", ".tiff", ".mp4", ".mov", ".m4v", ".avi", ".mkv", ".webm"] : new[] { "*" }) picker.FileTypeFilter.Add(type);
        WinRT.Interop.InitializeWithWindow.Initialize(picker, services.MainWindowHandle());
        var files = await picker.PickMultipleFilesAsync();
        if (files.Count > 0) await composer.Files.AddAsync([.. files.Select(f => f.Path)]);
    }
}

/// <summary>The branches of a project: those that are there, and one to make (BranchPickerList).</summary>
public sealed partial class BranchList : UserControl
{
    public BranchList(IReadOnlyList<string> branches, string current, Action<string> change, Action<string> create)
    {
        IsTabStop = false;
        Width = 318;
        var rows = new StackPanel { Padding = new Thickness(8, 6, 4, 8) };
        var search = FullPicker.PaletteLikeField(Texts.Branch_Search, 14).Id("fd.branch.search");
        var line = new Border { Height = 1, Background = Tokens.Brush("Fg06") };
        search.GotFocus += (_, _) => line.Background = Ink.Focus;
        search.LostFocus += (_, _) => line.Background = Tokens.Brush("Fg06");
        string Typed() => search.Text.Trim();
        List<string> Found() => [.. branches.OrderByDescending(b => b == current).Where(b => b.Contains(Typed(), StringComparison.CurrentCultureIgnoreCase))];
        bool CanCreate() => Typed().Length > 0 && !Typed().Contains(' ') && !branches.Contains(Typed());
        void Draw()
        {
            rows.Children.Clear();
            var found = Found();
            foreach (var b in found)
            {
                var on = b == current;
                rows.Children.Add(SoftButton.OfRow(Kit.Line(6, ("*", Kit.Text(b, 14, "Fg")), ("Auto", on ? Kit.Text(Texts.Branch_Current, 11, "FgMuted").With(t => t.Opacity = 0.7) : null)).With(g => g.Padding = new Thickness(8, 0, 8, 0)), () => { if (!on) change(b); }, 29, 4)
                    .Colors(on ? "Fg06" : null, "Fg08").Named(b, "fd.branch.item").State(on ? "selected" : ""));
            }
            if (CanCreate())
            {
                var words = Texts.Branch_Create.Fill(("name", Typed()));
                rows.Children.Add(SoftButton.OfRow(Kit.Row(6, Kit.Icon(AppIcon.Add, 12), Kit.Text(words, 14, "Fg").With(t => t.MaxWidth = 250)).With(r => r.Padding = new Thickness(8, 0, 8, 0)), () => create(Typed()), 29, 4).Colors(found.Count == 0 ? "Fg08" : null, "Fg08").Named(words, "fd.branch.create"));
            }
            else if (found.Count == 0) rows.Children.Add(Kit.Text(Texts.Branch_None, 14, "FgMuted").Pad(8, 8, 8, 8));
        }
        search.TextChanged += (_, _) => Draw();
        search.KeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Enter) return;
            e.Handled = true;
            var found = Found();
            if (branches.Contains(Typed())) { if (Typed() != current) change(Typed()); }
            else if (CanCreate()) create(Typed());
            else if (found.Count == 1) change(found[0]);
        };
        Content = Kit.Column(0, Kit.Column(5, Kit.Line(4, ("Auto", Kit.Icon(AppIcon.Search).With(i => i.Opacity = 0.55)), ("*", search)), line).Pad(12, 9, 12, 0), new ScrollViewer { Content = rows, MaxHeight = 280, HorizontalScrollMode = ScrollMode.Disabled });
        Loaded += (_, _) => search.Focus(FocusState.Programmatic);
        Draw();
    }
}

/// <summary>A label of the row under the composer; pressed, it opens something above.</summary>
internal static class FooterLabel
{
    public static SoftButton Button(AppIcon icon, string text, string name, string id, string ink = "FgMuted") =>
        new SoftButton { MinHeight = 24, CornerRadius = new CornerRadius(8), Padding = new Thickness(8, 0, 8, 0), Content = Face(icon, text, ink) }.Colors(null, "Fg06").Named(name, id);

    public static StackPanel Face(AppIcon icon, string text, string ink = "FgMuted") => Kit.Row(5, Kit.Icon(icon, 12, ink), Kit.Text(text, 12, ink).With(t => t.MaxWidth = 260));
}
