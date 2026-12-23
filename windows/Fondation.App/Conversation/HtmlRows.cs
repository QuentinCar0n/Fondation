using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Platform;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Conversation;

/// <summary>
/// A page that comes from a message, in a web view that keeps nothing: a private profile, no permission, no
/// download, no window, and it cannot leave its document.
/// </summary>
internal static class ClosedWebView
{
    private static Task<CoreWebView2Environment>? environment;

    /// <param name="html">The whole document.</param>
    /// <param name="services">For the log.</param>
    /// <param name="shim">A script that runs before those of the page; it may then speak to <paramref name="message"/>.</param>
    /// <param name="message">What the page says; the answer is a script to run in it.</param>
    /// <param name="left">The page tried to go elsewhere.</param>
    /// <param name="failed">There is no web view, or it could not load.</param>
    public static WebView2 Of(string html, AppServices services, string? shim = null, Func<string, Task<string?>>? message = null, Action? left = null, Action? failed = null)
    {
        var view = new WebView2 { DefaultBackgroundColor = Microsoft.UI.Colors.Transparent };
        var started = false;
        view.Loaded += async (_, _) =>
        {
            if (started) return;
            started = true;
            try
            {
                environment ??= CoreWebView2Environment.CreateWithOptionsAsync(null, Path.Combine(Settings.AppPaths.Root, "webview"), new CoreWebView2EnvironmentOptions()).AsTask();
                var made = await environment;
                var options = made.CreateCoreWebView2ControllerOptions();
                options.IsInPrivateModeEnabled = true;
                await view.EnsureCoreWebView2Async(made, options);
                var core = view.CoreWebView2;
                var s = core.Settings;
                (s.AreDevToolsEnabled, s.AreHostObjectsAllowed, s.IsStatusBarEnabled, s.AreBrowserAcceleratorKeysEnabled, s.IsPasswordAutosaveEnabled, s.IsGeneralAutofillEnabled) = (false, false, false, false, false, false);
                s.IsWebMessageEnabled = message is not null;
                core.PermissionRequested += (_, e) => { e.State = CoreWebView2PermissionState.Deny; e.Handled = true; };
                core.DownloadStarting += (_, e) => e.Cancel = true;
                core.NewWindowRequested += (_, e) => { e.Handled = true; left?.Invoke(); };
                core.ProcessFailed += (_, e) => { if (e.ProcessFailedKind == CoreWebView2ProcessFailedKind.RenderProcessExited) view.DispatcherQueue.TryEnqueue(() => core.NavigateToString(html)); };
                // The document itself comes as data: or about:, once for each load.
                core.NavigationStarting += (_, e) =>
                {
                    if (e.Uri.StartsWith("about:", StringComparison.OrdinalIgnoreCase) || e.Uri.StartsWith("data:text/html", StringComparison.OrdinalIgnoreCase)) return;
                    e.Cancel = true;
                    left?.Invoke();
                };
                core.NavigationCompleted += (_, e) => { if (!e.IsSuccess && e.WebErrorStatus != CoreWebView2WebErrorStatus.OperationCanceled) failed?.Invoke(); };
                if (message is not null)
                {
                    core.WebMessageReceived += async (_, e) =>
                    {
                        string said;
                        try { said = e.TryGetWebMessageAsString(); }
                        catch (ArgumentException) { return; }
                        if (await message(said) is { } reply && view.CoreWebView2 is { } now) await now.ExecuteScriptAsync(reply);
                    };
                }
                if (shim is not null) await core.AddScriptToExecuteOnDocumentCreatedAsync(shim);
                core.NavigateToString(html);
            }
            catch (Exception e) when (e is System.Runtime.InteropServices.COMException or FileNotFoundException or InvalidOperationException or ArgumentException)
            {
                services.Log($"web view: {e.GetType().Name} {e.HResult:X8}");
                environment = null;
                failed?.Invoke();
            }
        };
        return view;
    }
}

/// <summary>A page an agent drew (HtmlRenderBlock): at the height it asks for, or alone on the window.</summary>
internal sealed partial class HtmlBlock : UserControl
{
    public const string FullScreen = "html";
    internal sealed record Page(string Title, string Html);

    public HtmlBlock(RowContext c)
    {
        IsTabStop = false;
        var v = (TimelineCard.HtmlVisual)c.Item.Card!;
        var body = new Grid();
        body.Children.Add(ClosedWebView.Of(v.html, c.Services, failed: () => body.Children.Add(Kit.Text(Texts.Html_Unavailable, 13, "TextMuted", wrap: true).With(t => { t.HorizontalAlignment = HorizontalAlignment.Center; t.TextAlignment = TextAlignment.Center; }))));
        var card = new Border { Height = v.height, CornerRadius = new CornerRadius(10), BorderBrush = Tokens.Brush("SurfaceBorder"), BorderThickness = new Thickness(1), Child = body }.Named(v.title);
        var full = SoftButton.OfIcon(AppIcon.Maximize, Texts.Html_FullScreen, () => c.Services.Shell.Overlays.Show(FullScreen, new Page(v.title, v.html)), 24, 13);
        (full.Background, full.HorizontalAlignment, full.VerticalAlignment, full.Margin, full.CornerRadius) = (Glass.Brush(), HorizontalAlignment.Right, VerticalAlignment.Top, new Thickness(8), new CornerRadius(6));
        var all = new Grid { Children = { card, full } };
        _ = new ActionBar(all, full);
        Content = all;
    }

    /// <summary>The page alone: its title, and the way out.</summary>
    public static Grid Sheet(AppServices services, Page page) => Frame(page.Title, FontWeights.Medium, AppIcon.Restore, () => services.Shell.Overlays.Close(FullScreen), ClosedWebView.Of(page.Html, services));

    internal static Grid Frame(string title, Windows.UI.Text.FontWeight weight, AppIcon icon, Action close, UIElement view) => Kit.Stack(0,
        ("40", Kit.Line(8, ("*", Kit.Text(title, 13, "Text", weight)), ("Auto", SoftButton.OfIcon(icon, Texts.Html_ExitFullScreen, close, 26, 14))).Pad(14, 0, 10, 0)),
        ("Auto", Kit.Rule()), ("*", view)).With(g => { (g.MinWidth, g.MinHeight) = (600, 400); g.Background = Tokens.Brush("Popover"); });
}

/// <summary>The page of an MCP server (McpAppFrame): it asks, the user answers, the app does.</summary>
internal sealed partial class McpAppFrame : UserControl, IMcpHost
{
    public const string FullScreen = "mcpApp";
    private readonly RowContext context;
    private readonly string server, html;
    private readonly McpBridge bridge;
    private readonly Border card = new() { CornerRadius = new CornerRadius(8), BorderBrush = Tokens.Brush("SurfaceBorder"), BorderThickness = new Thickness(1) };
    private WebView2? view;

    public McpAppFrame(RowContext c)
    {
        context = c;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        (server, html) = ((TimelineCard.McpApp)c.Item.Card!).server is { Length: > 0 } s ? (s, ((TimelineCard.McpApp)c.Item.Card!).html) : ("MCP", ((TimelineCard.McpApp)c.Item.Card!).html);
        bridge = new McpBridge(this);
        Open();
    }

    private void Open()
    {
        if (html.Trim().Length == 0) { Say(Texts.Mcp_AppOld); return; }
        view = ClosedWebView.Of(html, context.Services, McpBridge.Shim, bridge.TakeAsync, () => Say(Texts.Mcp_AppLeft), () => Say(Texts.Mcp_AppFailed));
        card.Height = 320;
        card.Child = view;
        Content = card.Named(Texts.Mcp_App.Fill(("server", server)));
    }

    private void Say(string words)
    {
        End();
        Content = Kit.Box(Kit.Text(words.Fill(("server", server)), 13, "TextMuted", wrap: true).With(t => { t.HorizontalAlignment = HorizontalAlignment.Center; t.TextAlignment = TextAlignment.Center; }), border: "SurfaceBorder", radius: 8, padding: new Thickness(16))
            .With(b => b.MinHeight = 120);
    }

    private void End()
    {
        card.Child = null;
        view?.Close();
        view = null;
    }

    private Task<bool> Ask(string title, string detail, string yes, string no) => Dialogs.AskAsync(XamlRoot, title, detail, yes, cancel: no);

    public Task<bool> AllowToolAsync(string tool, string arguments) => Ask(Texts.Mcp_AllowTool.Fill(("server", server), ("tool", tool)), arguments, Texts.Mcp_Allow, Texts.Mcp_DontAllow);
    public Task<bool> AllowMessageAsync(string text) => Ask(Texts.Mcp_AllowMessage.Fill(("server", server)), text, Texts.Mcp_Allow, Texts.Mcp_DontAllow);
    public Task<bool> AllowLinkAsync(string url) => Ask(Texts.Mcp_AllowLink.Fill(("server", server)), url, Texts.Mcp_Open, Texts.Common_Cancel);
    public Task<bool> AllowFilesAsync(string names) => Ask(Texts.Mcp_AllowFile.Fill(("server", server)), names, Texts.Mcp_Save, Texts.Common_Cancel);
    public void SendMessage(string text) => _ = context.Services.Conversation.SendAsync(context.ThreadId, text);
    public void OpenLink(string url) => context.Services.OpenLink(url);

    public async Task SaveAsync(IReadOnlyList<McpDownload> files)
    {
        foreach (var f in files) await WindowsFiles.SaveAsync(context.Services, f.Name, f.Data!);
    }

    public void SetHeight(double height) => card.Height = height;

    /// <summary>The same view goes to the sheet and comes back: the page keeps what it shows.</summary>
    public void SetFullScreen(bool on)
    {
        var overlays = context.Services.Shell.Overlays;
        if (!on) { overlays.Close(FullScreen); return; }
        card.Child = null;
        Content = Kit.Text(Texts.Mcp_AppFull.Fill(("server", server)), 11, "TextMuted");
        void Back(string id)
        {
            if (id != FullScreen || overlays.IsOpen(FullScreen)) return;
            overlays.Changed -= Back;
            bridge.Inline();
            // The sheet lets the view go first.
            DispatcherQueue.TryEnqueue(() =>
            {
                if (view is null) return;
                if (view.Parent is Grid old) old.Children.Remove(view);
                card.Child = view;
                Content = card;
            });
        }
        overlays.Show(FullScreen, HtmlBlock.Frame(server, FontWeights.Normal, AppIcon.Close, () => overlays.Close(FullScreen), view!));
        overlays.Changed += Back;
    }

    public void Close()
    {
        if (bridge.FullScreen) { context.Services.Shell.Overlays.Close(FullScreen); return; }
        End();
        Content = Kit.Row(8, Kit.Text(Texts.Mcp_AppClosed.Fill(("server", server)), 11, "TextMuted"), Rows.Link(Texts.Mcp_ShowApp, Open, "Link", 11));
    }
}
