using System.ComponentModel;
using Fondation.App.ChatViews;
using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.Composer;

/// <summary>
/// The composer and what stands over it: selection, notices, citations; or the bar in its place when the thread
/// takes no message (ComposerShell). One on the page of a new chat, one under the conversation, on the same model.
/// </summary>
public sealed partial class ComposerView : UserControl
{
    /// <summary>Under this width of the column the composer is one line until it is asked for.</summary>
    private const double Narrow = 640;
    private readonly AppServices services;
    private readonly ComposerViewModel composer;
    private readonly bool home;
    private readonly StackPanel above = new() { Spacing = 8 };
    private readonly Border small;
    private readonly ContentPresenter bar = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch }, context = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private readonly ComposerCard card;
    private readonly TextBlock smallText = Kit.Text("", 14, "FgMuted");
    private string drawnAbove = "", drawnContext = "";

    public ComposerView(AppServices services, ComposerViewModel composer, bool home = false)
    {
        (this.services, this.composer, this.home) = (services, composer, home);
        IsTabStop = false;
        card = new ComposerCard(services, composer, () => IsShown);
        small = Small();
        Content = Kit.Column(8, above, home ? null : new StatusStrip(services), new Grid { Children = { card, small, bar } }, context);
        this.Id(home ? "fd.composer.home" : "fd.composer");
        void Property(object? _, PropertyChangedEventArgs e) => Draw();
        void Pref(string key) { if (key is ComposerViewModel.ContextKey or Settings.SettingsNavViewModel.ModeKey) services.Post(Draw); }
        void Shell(object? _, PropertyChangedEventArgs e) { if (e.PropertyName is nameof(ShellViewModel.HasThread) or nameof(ShellViewModel.Current)) { Draw(); if (e.PropertyName == nameof(ShellViewModel.HasThread)) Arrive(); } }
        SizeChanged += (_, _) => Draw();
        this.While(() => { composer.StateChanged += Draw; composer.PropertyChanged += Property; services.Prefs.Changed += Pref; services.Shell.PropertyChanged += Shell; Draw(); },
            () => { composer.StateChanged -= Draw; composer.PropertyChanged -= Property; services.Prefs.Changed -= Pref; services.Shell.PropertyChanged -= Shell; });
    }

    /// <summary>The one of the two that is on screen.</summary>
    private bool IsShown => IsLoaded && home != services.Shell.HasThread;

    /// <summary>It comes to its new place: a light dip and back, as one object that moved (ComposerTravel).</summary>
    private void Arrive()
    {
        if (!IsShown) return;
        if (Motion.Reduced) { Motion.FadeIn(card); return; }
        Motion.To(card, "Opacity", 1, TimeSpan.FromMilliseconds(180), 0.2);
        card.RenderTransformOrigin = new(0.5, 0.5);
        var scale = new ScaleTransform();
        card.RenderTransform = scale;
        foreach (var axis in new[] { "ScaleX", "ScaleY" }) Motion.To(scale, axis, 1, TimeSpan.FromMilliseconds(340), 0.97);
    }

    private void Draw()
    {
        this.Shown(home != services.Shell.HasThread);
        if (home == services.Shell.HasThread) return;
        var archived = !home && composer.Archived;
        var room = !home && composer.Thread?.linkOrigin == "bots_room";
        var column = Parent is FrameworkElement ? ActualWidth : 0;
        var collapsed = !archived && !room && !composer.Expanded && !composer.Held && column is > 0 and < Narrow && !composer.Text.Contains(' ') && !composer.Text.Contains('\r') && !composer.Text.Contains('\n');
        card.Shown(!archived && !room && !collapsed);
        small.Shown(collapsed);
        smallText.Text = composer.Text.Length > 0 ? composer.Text : Texts.Composer_AskShort;
        bar.Shown(archived || room);
        if (archived) bar.Content = ArchivedBar(); else if (room) bar.Content = ReadOnlyBar(Texts.ReadOnly_Team); else bar.Content = null;
        DrawAbove(archived || room);
        DrawContext(archived);
    }

    // Over the composer

    private void DrawAbove(bool readOnly)
    {
        var state = $"{string.Join(',', composer.Notices)}|{composer.ReplyTo}|{composer.Citations.Count}|{string.Join(',', composer.Citations.Select(c => c.Comment.Length))}|{readOnly}";
        if (state == drawnAbove) return;
        drawnAbove = state;
        above.Children.Clear();
        foreach (var n in composer.Notices) above.Children.Add(Notice(n));
        if (composer.Citations.Count > 0) above.Children.Add(new WrapRow(6).Fill(composer.Citations.Select(c => new CitationChip(services, composer, c))).Pad(4, 0, 4, 0));
    }

    private Border Notice(ComposerNotice n)
    {
        var (icon, title, words, action, close) = n switch
        {
            ComposerNotice.HeldSend => (AppIcon.Send, Texts.Held_Title, Texts.Held_Detail, Texts.Setting_Cancel, ""),
            ComposerNotice.FreshSession => (AppIcon.Reset, Texts.Fresh_Title, Texts.Fresh_Detail, "", Texts.Fresh_Keep),
            _ => (AppIcon.Reply, Texts.Reply_Title, Quote(composer.ReplyTo ?? ""), "", Texts.Reply_Cancel),
        };
        UIElement mark = n == ComposerNotice.HeldSend ? new ProgressRing { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0 } : Kit.Icon(icon, 14);
        return new Border
        {
            MinHeight = 48, CornerRadius = new CornerRadius(16), Background = Tokens.Brush("NewComposerBg"), BorderBrush = Tokens.Brush("NewComposerBorder"), BorderThickness = new Thickness(1), Padding = new Thickness(20, 8, 8, 8),
            Child = Kit.Line(12, ("Auto", mark), ("Auto", Kit.Text(title, 14, "Fg", FontWeights.Medium)), ("*", Kit.Text(words, 14, "FgMuted").Tip(words)),
                ("Auto", action.Length == 0 ? null : SoftButton.Action(action, () => composer.Dismiss(n), height: 24)), ("Auto", close.Length == 0 ? null : SoftButton.OfIcon(AppIcon.Close, close, () => composer.Dismiss(n), 24, 12))),
        }.Named($"{title}. {words}", "fd.composer.notice." + n);
    }

    private static string Quote(string text)
    {
        var line = text.Replace('\r', ' ').Replace('\n', ' ');
        return line.Length <= 120 ? line : line[..120];
    }

    // In place of the composer

    private Border Small()
    {
        var open = new SoftButton { HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left, MinHeight = 32, Padding = new Thickness(4, 0, 4, 0), Content = smallText }.Colors(null, "Fg04").Does(Expand).Tip(Texts.Composer_Expand).Named(Texts.Composer_Expand, "fd.composer.expand");
        var send = new SoftButton { Width = 32, Height = 32, CornerRadius = new CornerRadius(16), Content = Kit.Icon(AppIcon.Send, 14, "Fg") }.Colors("Fg14", "Fg06").Does(Expand).Tip(Texts.Composer_Submit).Named(Texts.Composer_Submit);
        return Glass.Composer(Kit.Line(8, ("*", open), ("Auto", send)).Pad(12, 8, 8, 8)).Shown(false);
    }

    private void Expand()
    {
        composer.Expanded = true;
        card.FocusField();
    }

    private static Border ReadOnlyBar(string detail) => new Border
    {
        MinHeight = 48, CornerRadius = new CornerRadius(16), Background = Tokens.Brush("NewComposerBg"), BorderBrush = Tokens.Brush("NewComposerBorder"), BorderThickness = new Thickness(1), Padding = new Thickness(20, 8, 20, 8),
        Child = Kit.Line(12, ("Auto", Kit.Icon(AppIcon.Lock)), ("Auto", Kit.Text(Texts.ReadOnly_Title, 14, "Fg", FontWeights.Medium)), ("*", Kit.Text(detail, 14, "FgMuted"))),
    }.Named($"{Texts.ReadOnly_Title}, {detail}", "fd.composer.readOnly");

    /// <summary>The daemon takes no message for an archived thread: it is brought back first.</summary>
    private Border ArchivedBar()
    {
        var back = new SoftButton { MinHeight = 28, CornerRadius = new CornerRadius(14), Padding = new Thickness(12, 0, 12, 0), Content = Kit.Text(Texts.Archived_Back, 13, "Fg", FontWeights.Medium), IsEnabled = !composer.Unarchiving }.Colors("Fg08", "Fg06").Does(() => _ = composer.UnarchiveAsync()).Named(Texts.Archived_Back, "fd.composer.unarchive");
        return new Border
        {
            CornerRadius = new CornerRadius(18), Background = Tokens.Brush("Fg04"), Padding = new Thickness(16, 12, 16, 12),
            Child = Kit.Column(6, Kit.Line(10, ("Auto", Kit.Icon(AppIcon.Archive)), ("Auto", Kit.Text(Texts.Archived_Title, 13, "Fg", FontWeights.SemiBold)), ("*", Kit.Text(Texts.Archived_Detail, 13, "FgMuted")), ("Auto", back)),
                composer.ArchiveError.Length == 0 ? null : Kit.Text(composer.ArchiveError, 12.5, "Removed", wrap: true)),
        }.Named(Texts.Archived_Title, "fd.composer.archived");
    }

    /// <summary>Where the thread works, under the composer, with the setting Composer context.</summary>
    private void DrawContext(bool archived)
    {
        var t = home || archived || !services.Prefs.Bool(ComposerViewModel.ContextKey) ? null : composer.Thread;
        var state = t is null ? "" : $"{t.worktreePath}|{t.branch}";
        if (state == drawnContext) return;
        drawnContext = state;
        context.Shown(t is not null);
        if (t is null) { context.Content = null; return; }
        var tree = t.worktreePath is { Length: > 0 } path ? new WorktreeCandidate(path, "").Label : null;
        var place = FooterLabel.Face(tree is null ? AppIcon.Folder : AppIcon.Branch, tree is null ? Texts.Context_Local : Texts.Context_Worktree.Fill(("name", tree))).Tip(t.worktreePath is { Length: > 0 } full ? full : Texts.Context_LocalTip);
        context.Content = Kit.Line(4, ("Auto", place), ("*", new Border()), ("Auto", t.branch is { Length: > 0 } b ? FooterLabel.Face(AppIcon.Branch, b).Tip(Texts.Branch_Label.Fill(("branch", b))) : null))
            .With(g => { g.MinHeight = 24; g.Padding = new Thickness(16, 0, 16, 0); }).Id("fd.composer.context");
    }
}

/// <summary>The card: files, field, and the line of buttons; the drawer is attached above it (composerCore).</summary>
public sealed partial class ComposerCard : UserControl
{
    private const int MostLines = 8;
    private readonly AppServices services;
    private readonly ComposerViewModel composer;
    private readonly Func<bool> shown;
    private readonly TextBox field;
    private readonly TextBlock ghost;
    private readonly SoftButton tab;
    private readonly AttachmentChips chips;
    private readonly ContentPresenter end = new() { VerticalAlignment = VerticalAlignment.Center };
    private readonly Grid drop;
    private string drawn = "";
    private bool writing;
    private (int Start, int Length)? composing;

    public ComposerCard(AppServices services, ComposerViewModel composer, Func<bool> shown)
    {
        (this.services, this.composer, this.shown) = (services, composer, shown);
        IsTabStop = false;
        chips = new AttachmentChips(services, composer.Files) { Margin = new Thickness(16, 4, 16, 0) };
        field = Field();
        ghost = Kit.Text("", field.FontSize, "FgMuted").With(t => { t.VerticalAlignment = VerticalAlignment.Top; t.IsHitTestVisible = false; }).Pad(17, 17, 80, 0);
        tab = new SoftButton { MinHeight = 18, Height = 18, CornerRadius = new CornerRadius(4), Padding = new Thickness(5, 0, 5, 0), HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top, Content = Kit.Text(Texts.Suggest_Tab, 11, "FgMuted", FontWeights.Medium) }
            .Colors(null, "Fg06", "Border").Does(() => { composer.UseSuggestion(); FocusField(); }).Tip(Texts.Suggest_Use).Named(Texts.Suggest_Use, "fd.composer.suggest").Pad(0, 19, 16, 0);
        var line = Kit.Line(8, ("Auto", new AttachButton(services, composer)), ("*", Kit.Row(6, [.. services.Registry.Make(Slot.ComposerStart)])), ("Auto", new ModelChip(services, composer)), ("Auto", Kit.Row(8, [.. services.Registry.Make(Slot.ComposerEnd)])), ("Auto", end))
            .With(g => { g.MinHeight = 32; g.Margin = new Thickness(8, 0, 8, 8); });
        drop = DropFrame();
        var glass = Glass.Composer(new Grid { Children = { Kit.Column(0, chips, new Grid { Children = { field, ghost, tab } }, line), drop } });
        Content = Kit.Column(0, new ComposerDrawer(services, composer, Accept).With(d => Canvas.SetZIndex(d, 0)), glass.With(g => Canvas.SetZIndex(g, 1)));
        TakeDrops();
        void Property(object? _, PropertyChangedEventArgs e) { if (e.PropertyName == nameof(ComposerViewModel.Text)) Show(); }
        void Pref(string _) => services.Post(() => { field.FontSize = ghost.FontSize = services.Theme.TextSize(14); Draw(); });
        List<IDisposable> commands = [];
        this.While(() =>
        {
            composer.StateChanged += Draw;
            composer.PropertyChanged += Property;
            composer.FocusAsked += FocusField;
            composer.CursorAsked += Cursor;
            services.Prefs.Changed += Pref;
            var c = services.Commands;
            commands.Add(c.Flag("composerEmpty", () => shown() && composer.Text.Length == 0));
            bool Send(bool ctrl, bool alt) { if (!shown() || field.FocusState == FocusState.Unfocused) return false; _ = SendAsync(ctrl, alt); return true; }
            foreach (var (id, alt) in new[] { ("composer.sendAlternate", false), ("composer.sendAndNextThread", false), ("composer.sendAndNewThread", true), ("composer.sendBackground", true) }) commands.Add(c.Handle(id, () => Send(true, alt)));
            Show();
            Draw();
        }, () =>
        {
            composer.StateChanged -= Draw;
            composer.PropertyChanged -= Property;
            composer.FocusAsked -= FocusField;
            composer.CursorAsked -= Cursor;
            services.Prefs.Changed -= Pref;
            foreach (var c in commands) c.Dispose();
            commands.Clear();
        });
    }

    public void FocusField()
    {
        if (shown()) DispatcherQueue.TryEnqueue(() => field.Focus(FocusState.Programmatic));
    }

    // The field

    private TextBox Field()
    {
        var box = new TextBox
        {
            AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, BorderThickness = new Thickness(0), Background = Tokens.Clear, MinHeight = 62, FontSize = services.Theme.TextSize(14), Padding = new Thickness(16, 16, 16, 8),
            // Words the user did not type were sent to an agent once: nothing completes the text. The spelling is checked.
            IsTextPredictionEnabled = false, IsSpellCheckEnabled = true, Foreground = Tokens.Brush("Fg"),
        }.Id("fd.composer.field");
        foreach (var key in new[] { "TextControlBackgroundPointerOver", "TextControlBackgroundFocused", "TextControlBorderBrushFocused", "TextControlBorderBrushPointerOver" }) box.Resources[key] = Tokens.Clear;
        box.Resources["TextControlPlaceholderForeground"] = box.Resources["TextControlPlaceholderForegroundFocused"] = box.Resources["TextControlPlaceholderForegroundPointerOver"] = Tokens.Brush("FgMuted");
        ScrollViewer.SetVerticalScrollBarVisibility(box, ScrollBarVisibility.Auto);
        box.MaxHeight = Math.Ceiling(box.FontSize * 1.4) * MostLines + 24;
        // TextChanged comes later, after a key that follows when the app is busy: Ctrl+Enter then took the field for empty
        // and sent the first message of the queue. This one comes with the change.
        box.TextChanging += (_, _) =>
        {
            if (!writing && shown()) composer.Text = box.Text.Replace("\r\n", "\n").Replace('\r', '\n');
        };
        box.TextChanged += (_, _) =>
        {
            // The field of the other composer follows the text, and its cursor means nothing.
            if (writing || !shown()) return;
            composer.Cursor = box.SelectionStart;
            composer.Text = box.Text.Replace("\r\n", "\n").Replace('\r', '\n');
            composer.UpdateMenu();
        };
        box.SelectionChanged += (_, _) =>
        {
            if (writing || !shown() || composer.Cursor == box.SelectionStart) return;
            composer.Cursor = box.SelectionStart;
            if (composer.Menu.IsOpen) composer.UpdateMenu();
        };
        // What an input method is still composing is no text yet.
        box.TextCompositionChanged += (_, e) => composing = (e.StartIndex, e.Length);
        box.TextCompositionEnded += (_, _) => composing = null;
        box.PreviewKeyDown += (_, e) => e.Handled = Key(e.Key) || e.Handled;
        box.Paste += async (_, e) => await PasteAsync(e);
        return box;
    }

    /// <summary>True: the key is taken from the field.</summary>
    private bool Key(VirtualKey key)
    {
        bool ctrl = RowSurface.Down(VirtualKey.Control), shift = RowSurface.Down(VirtualKey.Shift), alt = RowSurface.Down(VirtualKey.Menu);
        var menu = composer.Menu;
        if (menu.IsOpen)
        {
            switch (key)
            {
                case VirtualKey.Down when !ctrl && !shift: menu.Move(1); return true;
                case VirtualKey.Up when !ctrl && !shift: menu.Move(-1); return true;
                case VirtualKey.Escape: menu.Dismiss(); return true;
                // Without a line that fits, Enter sends what was typed: "/echo hi" is for the provider.
                case VirtualKey.Enter or VirtualKey.Tab when !ctrl && !shift && menu.Current is { } item: Accept(item); return true;
            }
        }
        switch (key)
        {
            case VirtualKey.Enter when composing is not null: return false;
            case VirtualKey.Enter when ctrl && composer.SendFirstQueued(): return true;
            case VirtualKey.Enter when ctrl: _ = SendAsync(true, alt, shift); return true;
            case VirtualKey.Enter when !shift && !alt:
                if (composer.SendsWithCtrl) return false;
                _ = SendAsync(false, false);
                return true;
            case VirtualKey.Tab when !shift && !ctrl && composer.UseSuggestion(): return true;
            case VirtualKey.Escape when composer.Held: composer.Dismiss(ComposerNotice.HeldSend); return true;
            case VirtualKey.Up when alt && composer.EditLastQueued(): return true;
            case VirtualKey.V when ctrl && shift: _ = PastePlainAsync(); return true;
            default: return false;
        }
    }

    private Task SendAsync(bool ctrl, bool alt, bool shift = false)
    {
        if (composing is { } c) composer.Text = Rust.CommittedText(composer.Text, (uint)c.Start, (uint)c.Length);
        return composer.SendAsync(ctrl, alt, shift);
    }

    private void Accept(ComposerTriggerItem item)
    {
        if (composer.Menu.Accept(composer.Text, item) is not { } done) return;
        composer.Text = done.Edit.text;
        Cursor((int)done.Edit.cursor);
        FocusField();
        if (done.Command is { } command) _ = composer.RunAsync(command);
    }

    private void Show()
    {
        if (field.Text.Replace('\r', '\n') == composer.Text) return;
        writing = true;
        field.Text = composer.Text;
        writing = false;
    }

    private void Cursor(int at)
    {
        writing = true;
        field.Select(Math.Clamp(at, 0, field.Text.Length), 0);
        writing = false;
        composer.Cursor = field.SelectionStart;
    }

    // The clipboard

    private async Task PasteAsync(TextControlPasteEventArgs e)
    {
        var data = Clipboard.GetContent();
        if (data.Contains(StandardDataFormats.StorageItems))
        {
            e.Handled = true;
            await composer.DropAsync([.. (await data.GetStorageItemsAsync()).Select(i => i.Path)], null);
        }
        else if (data.Contains(StandardDataFormats.Text))
        {
            e.Handled = true;
            var text = await data.GetTextAsync();
            if (!composer.PasteText(text)) Insert(text);
        }
        else if (data.Contains(StandardDataFormats.Bitmap))
        {
            e.Handled = true;
            using var stream = await (await data.GetBitmapAsync()).OpenReadAsync();
            var decoder = await Windows.Graphics.Imaging.BitmapDecoder.CreateAsync(stream);
            using var png = new Windows.Storage.Streams.InMemoryRandomAccessStream();
            var encoder = await Windows.Graphics.Imaging.BitmapEncoder.CreateAsync(Windows.Graphics.Imaging.BitmapEncoder.PngEncoderId, png);
            encoder.SetSoftwareBitmap(await decoder.GetSoftwareBitmapAsync());
            await encoder.FlushAsync();
            var bytes = new byte[png.Size];
            await png.AsStreamForRead().ReadExactlyAsync(bytes);
            composer.PasteImage(bytes);
        }
    }

    /// <summary>Ctrl+Shift+V: in the text, whatever its size.</summary>
    private async Task PastePlainAsync()
    {
        var data = Clipboard.GetContent();
        if (data.Contains(StandardDataFormats.Text)) Insert(await data.GetTextAsync());
    }

    private void Insert(string text)
    {
        field.SelectedText = text.Replace("\r\n", "\r").Replace('\n', '\r');
        field.Select(field.SelectionStart + field.SelectionLength, 0);
    }

    // The rest

    private void Draw()
    {
        var suggestion = composer.Suggestion;
        ghost.Text = suggestion?.Replace('\n', ' ') ?? "";
        ghost.Shown(suggestion is not null);
        tab.Shown(suggestion is not null);
        field.PlaceholderText = composer.Placeholder;
        field.Named(Texts.Composer_Message.Fill(("title", services.Shell.Title)));
        chips.Shown(!composer.Files.IsEmpty || composer.Files.Notice.Length > 0);
        var words = composer.Button;
        var question = composer.Question;
        var ready = question is not null ? question.CanSubmit(composer.Text) : composer.CanSend || composer.Paused;
        var state = $"{composer.ShowsStop}|{composer.Stopping}|{ready}|{words}|{question is not null}";
        if (state == drawn) return;
        drawn = state;
        end.Content = composer.ShowsStop ? Stop() : Send(ready, words, question is not null);
    }

    private SoftButton Stop() => new SoftButton
    {
        Width = 32, Height = 32, CornerRadius = new CornerRadius(16), IsEnabled = !composer.Stopping, Opacity = composer.Stopping ? 0.6 : 1, Content = new Rectangle { Width = 10, Height = 10, RadiusX = 1.5, RadiusY = 1.5, Fill = Tokens.Fixed(0xFFFFFF) },
    }.Colors("Stop", "Fg06").Does(() => _ = composer.StopAsync()).Tip(composer.Stopping ? Texts.Stop_Stopping : services.Keys.WithHint(Texts.Stop_Interrupt, "thread.stop")).Named(composer.Stopping ? Texts.Stop_StoppingLabel : Texts.Stop_Label, "fd.composer.stop");

    private SoftButton Send(bool ready, SendButtonTexts words, bool answers)
    {
        var glyph = Kit.Icon(AppIcon.Send, 14, ready ? "OnSend" : "FgMuted");
        if (!ready) glyph.Opacity = 0.8;
        if (answers) return Answer(ready);
        var label = words.label;
        var b = new SoftButton { Width = 32, Height = 32, CornerRadius = new CornerRadius(16), Content = glyph, IsEnabled = ready }.Colors(ready ? "Send" : "Fg08", "Fg06").Tip(words.help).Named(label, "fd.composer.send");
        if (ready) { b.BorderBrush = Tokens.Fixed(0xFFFFFF, 0.18); b.BorderThickness = new Thickness(1); }
        return b.Does(() => _ = SendAsync(RowSurface.Down(VirtualKey.Control), RowSurface.Down(VirtualKey.Menu)));
    }

    /// <summary>"Submit answer", while a question is open (ComposerSubmitAnswerButton). Ctrl+Enter does it too.</summary>
    private SoftButton Answer(bool ready) => new SoftButton
    {
        MinHeight = 28, CornerRadius = new CornerRadius(14), Padding = new Thickness(16, 0, 16, 0), IsEnabled = ready, Margin = new Thickness(0, 0, 4, 0),
        Content = Kit.Text(Texts.Composer_SubmitAnswer, 13, ready ? "Canvas" : "FgMuted", FontWeights.Medium), Background = ready ? Tokens.Brush("Fg") : Tokens.Brush("Fg", 0.12), HoverFill = Tokens.Clear,
    }.Does(() => _ = SendAsync(false, false)).Tip(Texts.Composer_SubmitAnswer).Named(Texts.Composer_SubmitAnswer, "fd.composer.send");

    // Drops

    private static Grid DropFrame()
    {
        var words = new Border
        {
            CornerRadius = new CornerRadius(20), Padding = new Thickness(16, 10, 16, 10), Background = Tokens.Brush("Canvas", 0.95), BorderBrush = Tokens.Brush("Accent", 0.25), BorderThickness = new Thickness(1), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
            Child = Kit.Row(8, Kit.Icon(AppIcon.Attach, 16, "Accent"), Kit.Text(Texts.Drop_Files, 14, "Fg", FontWeights.Medium)),
        }.With(b => Motion.Shadow(b, 24));
        return new Grid { IsHitTestVisible = false, Margin = new Thickness(8), Children = { new Rectangle { RadiusX = 16, RadiusY = 16, Fill = Tokens.Brush("Accent", 0.035), Stroke = Tokens.Brush("Accent", 0.6), StrokeThickness = 2, StrokeDashArray = [3, 2] }, words } }.Shown(false).Named(Texts.Drop_Files, "fd.composer.drop");
    }

    private void TakeDrops()
    {
        AllowDrop = true;
        // The field would take a dropped text by itself, and a file as nothing.
        field.AllowDrop = false;
        DragOver += (_, e) =>
        {
            if (!e.DataView.Contains(StandardDataFormats.StorageItems) && !e.DataView.Contains(StandardDataFormats.Text)) return;
            e.AcceptedOperation = DataPackageOperation.Copy;
            e.DragUIOverride.IsCaptionVisible = false;
            e.Handled = true;
            if (drop.Visibility == Visibility.Visible) return;
            drop.Shown(true);
            if (!Motion.Reduced) Motion.FadeIn(drop);
        };
        DragLeave += (_, _) => drop.Shown(false);
        Drop += async (_, e) =>
        {
            drop.Shown(false);
            e.Handled = true;
            var wait = e.GetDeferral();
            IReadOnlyList<IStorageItem> items = e.DataView.Contains(StandardDataFormats.StorageItems) ? await e.DataView.GetStorageItemsAsync() : [];
            var text = items.Count == 0 && e.DataView.Contains(StandardDataFormats.Text) ? await e.DataView.GetTextAsync() : null;
            wait.Complete();
            await composer.DropAsync([.. items.Select(i => i.Path)], text);
            FocusField();
        };
    }
}

/// <summary>A passage put in the message: its words, a comment, a cross (ComposerCitationChip).</summary>
public sealed partial class CitationChip : UserControl
{
    public CitationChip(AppServices services, ComposerViewModel composer, Citation citation)
    {
        IsTabStop = false;
        var quote = new SoftButton { MinHeight = 22, Padding = new Thickness(4, 0, 4, 0), Content = Kit.Row(5, Kit.Icon(AppIcon.Quote, 10), Kit.Text(citation.Label, 12, "Fg").With(t => t.MaxWidth = 200)) }.Named(Texts.Cite_View.Fill(("label", citation.Label)), "fd.composer.citation");
        quote.Click += (_, _) => new Flyout { Placement = FlyoutPlacementMode.TopEdgeAlignedLeft, Content = new ScrollViewer { MaxHeight = 240, MaxWidth = 360, Content = Kit.Text(citation.Text, 13, "Fg", wrap: true).With(t => t.IsTextSelectionEnabled = true) } }.ShowAt(quote);
        var has = citation.Comment.Length > 0;
        var name = has ? Texts.Cite_EditComment : Texts.Cite_AddComment;
        var comment = SoftButton.OfIcon(AppIcon.Comment, name, null, 22, 11).Id("fd.composer.citation.comment");
        if (has) ((RoleIcon)comment.Content).IconVariant = FluentIcons.Common.IconVariant.Filled;
        comment.Click += (_, _) => Edit(composer, citation, comment);
        Content = Kit.Box(Kit.Row(2, quote, comment, SoftButton.OfIcon(AppIcon.Close, Texts.Cite_Remove, () => composer.RemoveCitation(citation), 22, 10)), "CardBg", "CardBorder", 7, new Thickness(4, 1, 4, 1));
        _ = services;
    }

    private static void Edit(ComposerViewModel composer, Citation citation, FrameworkElement at)
    {
        var flyout = new Flyout { Placement = FlyoutPlacementMode.TopEdgeAlignedLeft };
        var limit = (int)Rust.CitationCommentLimit();
        var box = Fields.Area(citation.Comment, Texts.Cite_Placeholder, 84, Texts.Cite_CommentLabel).With(b => { b.Width = 320; b.FontSize = 13; b.Padding = new Thickness(8, 6, 8, 6); }).Tip(Texts.Cite_CommentTip).Id("fd.composer.citation.field");
        var error = Kit.Text(Texts.Cite_TooLong.Fill(("max", limit)), 11, "Removed").Shown(false);
        var save = SoftButton.Action(Texts.Groups_Save, null, true);
        bool Fits() => box.Text.Trim().Length <= limit;
        void Save()
        {
            if (!Fits()) return;
            citation.Comment = box.Text.Trim().Replace('\r', '\n');
            flyout.Hide();
            composer.CitationChanged();
        }
        box.TextChanged += (_, _) =>
        {
            error.Shown(!Fits());
            save.IsEnabled = Fits();
            var words = Fits() ? Texts.Groups_Save : Texts.Cite_Shorten;
            ((TextBlock)((StackPanel)save.Content).Children[0]).Text = words;
            save.Named(words);
        };
        box.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Enter || RowSurface.Down(VirtualKey.Shift)) return;
            e.Handled = true;
            var send = RowSurface.Down(VirtualKey.Control) && Fits();
            Save();
            if (send) _ = composer.SubmitAsync();
        };
        save.Does(Save);
        flyout.Content = Kit.Column(8, box, error, Kit.Row(8, SoftButton.Action(Texts.Setting_Cancel, flyout.Hide), save).With(r => r.HorizontalAlignment = HorizontalAlignment.Right));
        flyout.Opened += (_, _) => box.Focus(FocusState.Programmatic);
        flyout.ShowAt(at);
    }
}
