using System.Runtime.InteropServices;
using Fondation.App.Browser;
using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Media.Imaging;
using uniffi.fondation_client_core;
using Windows.Storage.Streams;
using Windows.System;

namespace Fondation.App.BrowserViews;

/// <summary>
/// The surface Browser: a tab that an agent drives in the machine's browser when there is one, else the browser of this PC
/// (ServerBrowserPanel).
/// </summary>
internal sealed partial class BrowserSurface : UserControl
{
    private readonly AppServices services;
    private readonly ServerBrowserModel server;
    private readonly Func<LocalBrowser> local;
    private string? shown = "?";

    public BrowserSurface(AppServices services, ServerBrowserModel server, Func<LocalBrowser> local)
    {
        (this.services, this.server, this.local) = (services, server, local);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        // A web view ends when it leaves the window: the next one is made anew.
        this.While(() => { server.Changed += Show; Show(); }, () => { server.Changed -= Show; (shown, Content) = ("?", null); });
    }

    private void Show()
    {
        var tab = services.Core.Native is null ? null : server.Shown;
        if (tab?.id == shown) { if (Content is ServerTab same && tab is not null) same.Take(tab); return; }
        shown = tab?.id;
        Content = tab is null ? local() : new ServerTab(services, server, tab);
    }
}

/// <summary>A tab of the machine's browser: its picture comes over a socket, what is done here goes back (PreviewStreamView).</summary>
internal sealed partial class ServerTab : GroupView
{
    private readonly AppServices services;
    private readonly ServerBrowserModel server;
    private readonly PreviewStream stream;
    private readonly TextBox address, typing = new() { Width = 1, Height = 1, MinWidth = 0, MinHeight = 0, Opacity = 0.01, IsSpellCheckEnabled = false, IsTabStop = false, Padding = new Thickness(0), BorderThickness = new Thickness(0) };
    private readonly SoftButton back, forward, refresh, outside, port, close;
    private readonly TextBlock who = Kit.Text("", 11, "TextDim").Id("fd.server.who");
    private readonly ContentControl row = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false }, foot = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
    private readonly Image picture = new() { Stretch = Microsoft.UI.Xaml.Media.Stretch.Uniform };
    private readonly Pane pane;
    private readonly Border over = new();
    private PreviewTab tab;
    private PreviewView view;
    private bool drawn, decoding, choosing;
    private byte[]? next;
    private string shownRow = "", shownOver = "", shownFoot = "";
    private string typed = "";
    private string? uploadError;

    public ServerTab(AppServices services, ServerBrowserModel server, PreviewTab tab)
    {
        (this.services, this.server, this.tab) = (services, server, tab);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        stream = new PreviewStream(services.Core.Native!, server.Options(tab), new Observer(this));
        view = stream.View();
        back = LocalBrowser.Bar(AppIcon.GoBack, Texts.Browser_Back, stream.GoBack, "back");
        forward = LocalBrowser.Bar(AppIcon.GoForward, Texts.Browser_Forward, stream.GoForward, "forward");
        refresh = LocalBrowser.Bar(AppIcon.Refresh, services.Keys.WithHint(Texts.Browser_Refresh, "preview.refresh"), stream.Reload, "refresh");
        address = LocalBrowser.Address(() =>
        {
            var text = address!.Text.Trim();
            if (text.Length == 0) return;
            stream.Navigate(text.Contains("://", StringComparison.Ordinal) ? text : "https://" + text);
            Focus(FocusState.Programmatic);
        }, () => { address!.Text = this.tab.url; Focus(FocusState.Programmatic); });
        outside = LocalBrowser.Bar(AppIcon.Open, Texts.Browser_OpenHere, OpenHere, "outside");
        port = LocalBrowser.Bar(AppIcon.PlugConnected, "", () => { }, "port");
        port.Does(() => _ = ForwardAsync());
        close = LocalBrowser.Bar(AppIcon.CloseTab, "", () => { }, "closeAgents");
        close.Does(() => _ = CloseAsync());
        var bar = Kit.Line(4, ("Auto", Kit.Row(2, back, forward, refresh)), ("*", address), ("Auto", outside), ("Auto", port), ("Auto", close), ("Auto", who)).With(g => { g.Height = 40; g.Padding = new Thickness(8, 0, 8, 0); });

        var badge = new Border
        {
            CornerRadius = new CornerRadius(12), Padding = new Thickness(8, 4, 8, 4), Background = Glass.Brush(), BorderBrush = Tokens.Brush("GlassBorder"), BorderThickness = new Thickness(1), HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Bottom, Margin = new Thickness(10),
            Child = Kit.Row(4, Kit.Icon(AppIcon.Sparkle, 12, "Fg"), Kit.Text(Texts.Browser_Agent, 11, "Fg", FontWeights.SemiBold)),
        }.Tip(Texts.Browser_AgentTip).Named(Texts.Browser_AgentTab, "fd.server.agent");
        pane = new Pane(this);
        var room = new Grid { Background = Tokens.Brush("Fg04"), Children = { picture, typing, pane, over, badge } };
        room.SizeChanged += (_, _) => FitPane();
        typing.TextChanged += (_, _) => Type();
        typing.PreviewKeyDown += (_, e) => e.Handled = Press(e.Key);
        Content = Kit.Stack(0, ("Auto", bar), ("Auto", Kit.Rule("Fg08")), ("Auto", row), ("*", room), ("Auto", foot)).With(g => g.Background = Tokens.Brush("Canvas"));
        var started = false;
        void Forwards() => Bar();
        this.While(() =>
        {
            BrowserParts.Forwards.Changed += Forwards;
            services.DispatchLater(() =>
            {
                if (started || XamlRoot is null) return;
                started = true;
                var scale = XamlRoot.RasterizationScale;
                stream.Start((uint)Math.Max(1, room.ActualWidth * scale), (uint)Math.Max(1, room.ActualHeight * scale));
                FitPane();
            });
        }, () => { BrowserParts.Forwards.Changed -= Forwards; stream.Stop(); });
        Take(tab);
        Show();
    }

    private void FitPane()
    {
        if (XamlRoot is null || pane.ActualWidth < 1) return;
        stream.FitPane(new ViewSize(pane.ActualWidth, pane.ActualHeight), XamlRoot.RasterizationScale);
    }

    /// <summary>The list has something new of this tab.</summary>
    public void Take(PreviewTab now)
    {
        tab = now;
        this.Named(Uri.TryCreate(now.url, UriKind.Absolute, out var at) && at.AbsolutePath.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase) ? Texts.Browser_Pdf : Texts.Browser_Page, "fd.server");
        if (address.FocusState == FocusState.Unfocused) address.Text = now.url;
        Bar();
    }

    /// <summary>Told in order on a thread of the core; the view is held weakly, or it would never be freed.</summary>
    private sealed class Observer(ServerTab owner) : PreviewObserver
    {
        private readonly WeakReference<ServerTab> owner = new(owner);

        public void OnView(PreviewView view)
        {
            if (owner.TryGetTarget(out var t)) t.DispatcherQueue.TryEnqueue(() => { t.view = view; t.Show(); });
        }

        public void OnFrame(byte[] image)
        {
            if (!owner.TryGetTarget(out var t)) return;
            // Only the last picture counts: one that waits is replaced.
            Interlocked.Exchange(ref t.next, image);
            t.DispatcherQueue.TryEnqueue(() => _ = t.DrawAsync());
        }
    }

    private async Task DrawAsync()
    {
        if (decoding) return;
        decoding = true;
        try
        {
            while (Interlocked.Exchange(ref next, null) is { } data)
            {
                using var bytes = new InMemoryRandomAccessStream();
                using (var writer = new DataWriter(bytes.GetOutputStreamAt(0))) { writer.WriteBytes(data); await writer.StoreAsync(); writer.DetachStream(); }
                var image = new BitmapImage();
                await image.SetSourceAsync(bytes);
                picture.Source = image;
                if (drawn) continue;
                drawn = true;
                Show();
            }
        }
        catch (COMException e) { services.Log($"preview frame: {e.HResult:X8}"); }
        finally { decoding = false; }
    }

    private bool CanOperate => view.canOperate && view.controller != PreviewController.AnotherViewer;
    private bool Mine => view.controller == PreviewController.You;

    private void Bar()
    {
        foreach (var b in new[] { back, forward, refresh }) (b.IsEnabled, b.Opacity) = (CanOperate, CanOperate ? 1 : 0.4);
        address.IsEnabled = CanOperate;
        address.Tip(CanOperate ? tab.url : Texts.Browser_TakeFirst);
        outside.IsEnabled = tab.url.StartsWith("http", StringComparison.OrdinalIgnoreCase);
        var number = Rust.LocalhostPagePort(tab.url);
        port.Shown(number is not null);
        if (number is { } n)
        {
            var on = BrowserParts.Forwards.Is(n);
            var tip = (on ? Texts.Browser_Forwarding : Texts.Browser_ForwardPort).Fill(("port", n));
            port.Tip(tip).Named(tip);
            ((RoleIcon)port.Content).Foreground = Tokens.Brush(on ? "AccentText" : "TextMuted");
        }
        var count = server.OfAgent.Count;
        close.Shown(count > 0);
        var words = count == 1 ? Texts.Browser_CloseAgent : Texts.Browser_CloseAgents.Fill(("n", count));
        close.Tip(words).Named(words);
        who.Text = view.controller is null ? "" : view.drive.label;
    }

    private bool IsLocal => services.Core.BaseUrl is { IsLoopback: true };

    private void OpenHere()
    {
        // The localhost of another machine opens here only when it is forwarded.
        if (Rust.LocalhostPagePort(tab.url) is { } n && !IsLocal && !BrowserParts.Forwards.Is(n)) { services.Toasts.Show(ToastKind.Error, Texts.Browser_OpenHereFailed, PortForwards.Unavailable(n)); return; }
        services.OpenLink(tab.url);
    }

    private async Task ForwardAsync()
    {
        if (Rust.LocalhostPagePort(tab.url) is not { } n) return;
        if (BrowserParts.Forwards.Is(n)) { BrowserParts.Forwards.Stop(n); return; }
        string? said;
        if (IsLocal || services.Core.BaseUrl is not { } machine) said = Texts.Browser_SameMachine.Fill(("port", n));
        else
        {
            port.IsEnabled = false;
            said = await BrowserParts.Forwards.StartAsync(n, machine.Host);
            port.IsEnabled = true;
        }
        if (said is not null) new Flyout { Content = Kit.Text(said, 12, wrap: true).With(t => t.MaxWidth = 256).Id("fd.server.port.said") }.ShowAt(port);
    }

    private async Task CloseAsync()
    {
        var n = server.OfAgent.Count;
        if (n > 0 && await Dialogs.AskAsync(XamlRoot, n == 1 ? Texts.Browser_CloseAgentAsk : Texts.Browser_CloseAgentsAsk.Fill(("n", n)), Texts.Browser_CloseAgentDetail, Texts.Browser_Close, true)) await server.CloseAgentAsync();
    }

    private void Show()
    {
        Bar();
        Row();
        Over();
        Foot();
        if (view.keyboard && Mine && typing.FocusState == FocusState.Unfocused) typing.Focus(FocusState.Programmatic);
        if (view.selectMenu is { } menu && !choosing) _ = ChooseAsync(menu);
    }

    /// <summary>Who has control, and the button that takes it or gives it back.</summary>
    private void Row()
    {
        var d = view.drive;
        var now = $"{view.controller}{view.canOperate}";
        if (now == shownRow) return;
        shownRow = now;
        var agent = view.controller == PreviewController.Agent;
        FrameworkElement? mark = agent ? Kit.Icon(AppIcon.Sparkle, 13, "Working") : Mine ? Kit.Icon(AppIcon.Target, 13, "DoneGreen") : null;
        if (agent && mark is not null) Motion.Loop(mark, t => mark.Opacity = Motion.Reduced ? 1 : 0.7 + 0.3 * Math.Cos(t * Math.PI));
        SoftButton? button = !view.canOperate ? null : d.offersRelease ? SoftButton.Action(Texts.Browser_ReleaseControl, stream.ReleaseControl, height: 24).Id("fd.server.release")
            : SoftButton.Action(Texts.Browser_TakeControl, stream.TakeControl, prominent: true, height: 24).With(b => { b.IsEnabled = d.canTake; b.Opacity = d.canTake ? 1 : 0.5; }).Id("fd.server.take");
        row.Content = new Border { BorderBrush = Tokens.Brush("Fg08"), BorderThickness = new Thickness(0, 0, 0, 1), Padding = new Thickness(12, 8, 12, 8), Child = Kit.Line(8, ("Auto", mark), ("*", Kit.Text(d.label, 12, agent ? "Fg" : "FgMuted", agent ? FontWeights.Medium : FontWeights.Normal).Id("fd.server.control")), ("Auto", button)) };
    }

    private void Over()
    {
        var now = view.status switch
        {
            PreviewStatus.Failed f => $"f{f.message}{view.hostSetupCommand}{view.gone}",
            PreviewStatus.Connecting => drawn ? "again" : "connecting",
            _ => view.notDrawing && !drawn ? "blank" : "",
        };
        if (now == shownOver) return;
        shownOver = now;
        // While it comes back, the last picture shows through.
        over.IsHitTestVisible = now is not ("" or "again" or "blank");
        over.Background = now is "" or "blank" ? null : now == "again" ? Tokens.Brush("Canvas", 0.85) : Tokens.Brush("Canvas");
        static StackPanel Middle(double spacing, params UIElement?[] parts) => Kit.Column(spacing, parts).With(c => { c.VerticalAlignment = VerticalAlignment.Center; c.Padding = new Thickness(24); foreach (var e in c.Children.Cast<FrameworkElement>()) e.HorizontalAlignment = HorizontalAlignment.Center; });
        static TextBlock Say(string text, double size) => Kit.Text(text, size, "FgMuted", wrap: true).With(t => { t.TextAlignment = TextAlignment.Center; t.MaxWidth = 360; });
        over.Child = now switch
        {
            "" => null,
            "again" => Middle(0, Say(Texts.Browser_Reconnecting, 12)),
            "blank" => Middle(0, Say(Rust.PreviewNotDrawingText(), 13)),
            "connecting" => Middle(14, new ProgressRing { Width = 24, Height = 24 }, Say(Texts.Browser_Connecting, 14)),
            _ => Middle(14, Say(((PreviewStatus.Failed)view.status).message, 14).With(t => t.IsTextSelectionEnabled = true).Id("fd.server.failure"),
                view.hostSetupCommand is { } command ? new SoftButton { MinHeight = 40, Padding = new Thickness(12), CornerRadius = new CornerRadius(10), Content = Kit.Row(12, Kit.Text(command, 13, "Fg", mono: true, wrap: true).With(t => t.MaxWidth = 300), Kit.Text(Texts.Browser_Copy, 12, "FgMuted")) }.Colors("Fg06", "Fg08").Does(() => services.Copy(command, "")).Named(Texts.Browser_CopyCommand.Fill(("command", command))) : null,
                view.gone ? null : SoftButton.Action(view.hostSetupCommand is null ? Texts.Browser_Reconnect : Texts.Browser_TryAgain, () => { stream.Stop(); stream.Start(1280, 1280); FitPane(); }).Id("fd.server.reconnect")),
        };
    }

    // Dialogs, files, downloads: under the page

    private void Foot()
    {
        var (dialog, files, download) = (view.dialog, view.fileChooser, view.download);
        var now = $"{dialog}|{Mine}|{files}|{download?.fileName}|{uploadError}";
        if (now == shownFoot) return;
        shownFoot = now;
        static Border Part(UIElement content, double padding = 12) => new() { Child = content, Padding = new Thickness(padding), BorderBrush = Tokens.Brush("Fg08"), BorderThickness = new Thickness(0, 1, 0, 0) };
        foot.Content = Kit.Column(0, dialog is null ? null : Part(Dialog(dialog)), files is null ? null : Part(FileChooser(files)), download is null ? null : Part(Download(download), 8));
    }

    private StackPanel Dialog(PreviewDialog d)
    {
        var column = Kit.Column(10, Kit.Text(d.message, 14, "Fg", wrap: true).With(t => { t.IsTextSelectionEnabled = true; AutomationProperties.SetLiveSetting(t, AutomationLiveSetting.Assertive); }).Id("fd.server.dialog"));
        if (!Mine) { column.Children.Add(Kit.Text(Texts.Browser_TakeToRespond, 12, "FgMuted")); return column; }
        TextBox? text = null;
        PasswordBox? secret = null;
        if (d.kind != PreviewDialogKind.Message) column.Children.Add(text = Fields.Text(d.defaultText, d.kind == PreviewDialogKind.Auth ? Texts.Browser_Username : "", double.NaN, label: d.kind == PreviewDialogKind.Auth ? Texts.Browser_Username : d.message).Id("fd.server.dialog.text"));
        if (d.kind == PreviewDialogKind.Auth) column.Children.Add(secret = new PasswordBox { PlaceholderText = Texts.Browser_Password, CornerRadius = new CornerRadius(8) }.Named(Texts.Browser_Password));
        void Answer(bool accept)
        {
            stream.AnswerDialog(new PreviewDialogAnswer(accept, text?.Text ?? "", secret?.Password ?? ""));
            if (secret is not null) secret.Password = "";
        }
        column.Children.Add(Kit.Row(8, SoftButton.Ghost(Texts.Browser_DismissDialog, () => Answer(false), size: 13), SoftButton.Action(Texts.Browser_Accept, () => Answer(true)).Id("fd.server.dialog.accept")).With(r => r.HorizontalAlignment = HorizontalAlignment.Right));
        return column;
    }

    private StackPanel FileChooser(PreviewFileChooser f) => Kit.Column(10, Kit.Text(f.title, 14, "Fg", wrap: true), uploadError is null ? null : Kit.Text(uploadError, 12, "ToneDanger", wrap: true),
        Kit.Row(8, SoftButton.Ghost(Texts.Setting_Cancel, () => _ = UploadAsync([]), size: 13), SoftButton.Action(f.button, () => _ = PickAsync(f.multiple)).With(b => AutomationProperties.SetHelpText(b, Texts.Browser_ChooseFor)).Id("fd.server.files")).With(r => r.HorizontalAlignment = HorizontalAlignment.Right));

    private async Task PickAsync(bool several)
    {
        var picker = new Windows.Storage.Pickers.FileOpenPicker();
        picker.FileTypeFilter.Add("*");
        WinRT.Interop.InitializeWithWindow.Initialize(picker, services.MainWindowHandle());
        List<string> paths = several ? [.. (await picker.PickMultipleFilesAsync()).Select(f => f.Path)] : (await picker.PickSingleFileAsync())?.Path is { } one ? [one] : [];
        // Closing the dialog of Windows keeps the question of the page.
        if (paths.Count > 0) await UploadAsync(paths);
    }

    private async Task UploadAsync(List<string> paths)
    {
        uploadError = await stream.Upload(paths);
        view = stream.View();
        Show();
    }

    private Grid Download(PreviewDownload d)
    {
        var said = new TextBlock { FontSize = 12, Foreground = Tokens.Brush("FgMuted"), TextWrapping = TextWrapping.Wrap, MaxLines = 2, VerticalAlignment = VerticalAlignment.Center };
        if (d.host is { } host)
        {
            var words = Texts.Browser_Downloaded.Fill(("name", "\u0001"), ("host", host)).Split('\u0001');
            said.Inlines.Add(new Run { Text = words[0] });
            said.Inlines.Add(new Run { Text = d.fileName, FontWeight = FontWeights.Bold });
            said.Inlines.Add(new Run { Text = words[^1] });
        }
        return Kit.Line(8, ("*", said), ("Auto", SoftButton.Ghost(Texts.Browser_Download.Fill(("name", d.fileName)), () => _ = SaveAsync(d), AppIcon.Download, text: "AccentText").Id("fd.server.download")));
    }

    private async Task SaveAsync(PreviewDownload d)
    {
        if (await services.PickSaveAsync(Path.GetFileNameWithoutExtension(d.fileName), Path.GetExtension(d.fileName) is { Length: > 1 } e ? e : ".bin", Path.GetExtension(d.fileName).TrimStart('.').ToUpperInvariant() is { Length: > 0 } k ? k : "BIN") is not { } file) return;
        var query = string.Join('&', d.query.Select(q => $"{q.name}={Uri.EscapeDataString(q.value)}"));
        var got = await services.Core.BytesAsync($"{d.path}?{query}", "", TimeSpan.FromMinutes(5));
        try
        {
            if (got is { Status: 200, Data: { } data }) { await File.WriteAllBytesAsync(file, data); return; }
        }
        catch (Exception x) when (x is IOException or UnauthorizedAccessException) { services.Log($"download: {x.GetType().Name}"); }
        services.Toasts.Show(ToastKind.Error, Texts.Browser_DownloadFailed, d.fileName);
    }

    /// <summary>A list of the page: "Choose an option".</summary>
    private async Task ChooseAsync(PreviewSelectMenu menu)
    {
        choosing = true;
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = Texts.Browser_Choose, CloseButtonText = Texts.Setting_Cancel, RequestedTheme = ActualTheme };
        var list = new StackPanel();
        for (var i = 0; i < menu.options.Count; i++)
        {
            var (index, o) = ((uint)i, menu.options[i]);
            list.Children.Add(SoftButton.OfRow(Kit.Line(8, ("*", Kit.Text(o.label, 14)), ("Auto", menu.selectedIndex == index ? Kit.Icon(AppIcon.Check, 13, "Fg") : null)), () => { stream.AnswerSelect(index); dialog.Hide(); }, 34, 6)
                .With(b => { b.IsEnabled = !o.disabled; b.Opacity = o.disabled ? 0.5 : 1; b.Padding = new Thickness(8, 0, 8, 0); }).Named(o.label, "fd.server.option." + i));
        }
        dialog.Content = new ScrollViewer { Content = list, MaxHeight = 360, MinWidth = 280 }.Named(Texts.Browser_ChooseName);
        // The page closed it, or the control went.
        void Gone(object? _, object __) { if (view.selectMenu?.id != menu.id) dialog.Hide(); }
        var watch = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(300) };
        watch.Tick += Gone;
        watch.Start();
        try { await dialog.ShowAsync(); }
        catch (COMException) { }
        watch.Stop();
        stream.CloseSelect();
        choosing = false;
    }

    // The mouse and the keyboard

    /// <summary>Over the picture: clicks, drags and the wheel go to the page while the user has control.</summary>
    private sealed partial class Pane : GroupView
    {
        private Windows.Foundation.Point? from;

        public Pane(ServerTab tab)
        {
            IsTabStop = false;
            HorizontalContentAlignment = HorizontalAlignment.Stretch;
            VerticalContentAlignment = VerticalAlignment.Stretch;
            Content = new Border { Background = Tokens.Clear };
            ViewSize Size() => new(ActualWidth, ActualHeight);
            PointerPressed += (_, e) =>
            {
                if (!tab.Mine || !e.GetCurrentPoint(this).Properties.IsLeftButtonPressed || !CapturePointer(e.Pointer)) return;
                from = e.GetCurrentPoint(this).Position;
                e.Handled = true;
            };
            void Go(Microsoft.UI.Xaml.Input.PointerRoutedEventArgs e, bool ended)
            {
                if (from is not { } start) return;
                var p = e.GetCurrentPoint(this).Position;
                if (ended) { from = null; ReleasePointerCapture(e.Pointer); }
                tab.stream.MouseDrag(new(start.X, start.Y), new(p.X - start.X, p.Y - start.Y), Size(), ended);
                e.Handled = true;
            }
            PointerMoved += (_, e) => Go(e, false);
            PointerReleased += (_, e) => Go(e, true);
            PointerCaptureLost += (_, _) => from = null;
            // The Mac sends no wheel; the core has the same move of the page for a finger.
            PointerWheelChanged += (_, e) =>
            {
                if (!tab.Mine) return;
                var p = e.GetCurrentPoint(this);
                double by = p.Properties.MouseWheelDelta;
                var side = p.Properties.IsHorizontalMouseWheel || ChatViews.RowSurface.Down(VirtualKey.Shift);
                tab.stream.FingerPan(new PreviewPan.Began(new(p.Position.X, p.Position.Y), Size()));
                tab.stream.FingerPan(new PreviewPan.Moved(side ? new(p.Properties.IsHorizontalMouseWheel ? -by : by, 0) : new(0, by)));
                tab.stream.FingerPan(new PreviewPan.Canceled());
                e.Handled = true;
            };
        }

        protected override AutomationPeer OnCreateAutomationPeer() => base.OnCreateAutomationPeer();
    }

    /// <summary>The hidden field became another text: its new letters go to the page.</summary>
    private void Type()
    {
        var now = typing.Text;
        if (now == typed) return;
        var clear = stream.Typed(typed, now);
        typed = now;
        if (!clear) return;
        typed = "";
        typing.Text = "";
    }

    /// <summary>The keys that write no letter.</summary>
    private bool Press(VirtualKey key)
    {
        if (!Mine) return false;
        if (key == VirtualKey.Enter)
        {
            stream.Enter();
            typed = "";
            typing.Text = "";
            return true;
        }
        var name = key switch
        {
            VirtualKey.Left => "ArrowLeft", VirtualKey.Right => "ArrowRight", VirtualKey.Up => "ArrowUp", VirtualKey.Down => "ArrowDown", VirtualKey.Tab => "Tab", VirtualKey.Escape => "Escape", VirtualKey.Delete => "Delete",
            VirtualKey.Home => "Home", VirtualKey.End => "End", VirtualKey.PageUp => "PageUp", VirtualKey.PageDown => "PageDown", VirtualKey.Back when typing.Text.Length == 0 => "Backspace", _ => null,
        };
        if (name is null || ChatViews.RowSurface.Down(VirtualKey.Control) || ChatViews.RowSurface.Down(VirtualKey.Menu)) return false;
        // Shift+Escape gives the keyboard back to the app.
        if (key == VirtualKey.Escape && ChatViews.RowSurface.Down(VirtualKey.Shift)) { address.Focus(FocusState.Programmatic); return true; }
        stream.Press(name, name, (uint)key, ChatViews.RowSurface.Down(VirtualKey.Shift) ? 8u : 0u);
        // The caret of the page moved: the letters before it are not ours to erase.
        typed = "";
        typing.Text = "";
        return true;
    }
}
