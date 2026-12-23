using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.Conversation;

/// <summary>TimelineCardChrome and its buttons.</summary>
internal static class Cards
{
    public static Border Chrome(params UIElement?[] children) => Kit.Box(Kit.Column(10, children), "WarmCard", "SurfaceBorder", 10, new Thickness(12));

    public static TextBlock Title(string text) => Kit.Text(text, 13, "Text", FontWeights.SemiBold, wrap: true);

    public static TextBlock Words(string text, double size = 12, string brush = "TextMuted") => Kit.Text(text, size, brush, wrap: true);

    public static SoftButton Button(string title, Action click, bool primary = false)
    {
        var words = Kit.Text(title, 12, "Text", FontWeights.Medium);
        if (primary) words.Foreground = Tokens.Fixed(0xFFFFFF);
        var b = new SoftButton { Height = 26, CornerRadius = new CornerRadius(6), Padding = new Thickness(10, 0, 10, 0), Content = words };
        b.Colors(primary ? "Link" : "Fg06", primary ? "Fg06" : "Fg08").Does(click).Named(title);
        b.IsEnabledChanged += (_, _) => b.Opacity = b.IsEnabled ? 1 : 0.5;
        return b;
    }

    public static StackPanel End(params UIElement?[] buttons) => Kit.Row(8, buttons).With(r => r.HorizontalAlignment = HorizontalAlignment.Right);

    /// <summary>A button that shows a choice and opens the others.</summary>
    public static SoftButton Choice(string shown, string name, Action<MenuFlyout> fill)
    {
        SoftButton button = null!;
        button = new SoftButton { Height = 26, CornerRadius = new CornerRadius(6), Padding = new Thickness(8, 0, 8, 0), HorizontalAlignment = HorizontalAlignment.Left,
            Content = Kit.Row(4, Kit.Text(shown, 12, "Text", FontWeights.Medium), Kit.Icon(AppIcon.UpDown, 10)) }.Colors("Fg06", "Fg08").Named(name).Does(() =>
        {
            var menu = new MenuFlyout();
            fill(menu);
            menu.ShowAt(button);
        });
        return button;
    }

    /// <summary>LinkAccessPicker: "What agents here may do there".</summary>
    public static StackPanel Access(string chosen, bool writing, Action<string> pick)
    {
        var levels = Rust.LinkAccessLevels(writing);
        var now = levels.Find(l => l.id == chosen) ?? levels.Find(l => l.isDefault) ?? levels[0];
        return Kit.Column(4, Kit.Text(Texts.Machine_Access, 11, "Text", FontWeights.Medium), Choice(now.label, Texts.Machine_AccessIs.Fill(("label", now.label)), menu =>
        {
            foreach (var l in levels)
            {
                var item = new RadioMenuFlyoutItem { Text = l.label, IsChecked = l.id == now.id, GroupName = "access" };
                item.Click += (_, _) => pick(l.id);
                menu.Items.Add(item.Tip(l.detail));
                menu.Items.Add(new MenuFlyoutItem { Text = l.detail, IsEnabled = false, FontSize = 11 });
            }
        }));
    }
}

/// <summary>"Move this thread to another machine?" (HandoffRequestCard).</summary>
internal sealed partial class HandoffRequestCard : UserControl
{
    private readonly TimelineHandoffRequest request;
    private readonly RowContext context;
    private string? picked;
    private string access = "";
    private bool sent;

    public HandoffRequestCard(TimelineHandoffRequest request, RowContext context)
    {
        (this.request, this.context, picked) = (request, context, request.selected);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        Draw();
    }

    private void Draw()
    {
        var title = Cards.Title(Texts.Machine_Handoff);
        var detail = Cards.Words(Texts.Machine_HandoffDetail);
        if (!request.pending) { Content = Cards.Chrome(title, detail, Kit.Text(request.answer ?? "", 12, "TextMuted", FontWeights.Medium)); return; }
        var json = context.Services.Conversation.Page.Model.ItemJson(context.Item.Id);
        HandoffMove? move = null;
        try { if (json is not null) move = Rust.HandoffMove(json, picked); }
        catch (LogicException e) { context.Services.Log($"handoff not read: {e.GetType().Name}"); }
        var label = request.options.Find(o => o.environmentId == picked)?.title ?? Texts.Machine_Choose;
        var choice = Kit.Row(8, Kit.Text(Texts.Machine_ContinueOn, 12, "TextMuted"), Cards.Choice(label, Texts.Machine_ContinueOnIs.Fill(("label", label)), menu =>
        {
            foreach (var o in request.options)
            {
                var item = new RadioMenuFlyoutItem { Text = o.title, IsEnabled = o.selectable, IsChecked = o.environmentId == picked, GroupName = "machine" };
                item.Click += (_, _) => { picked = o.environmentId; Draw(); };
                menu.Items.Add(item);
            }
        }));
        var links = move?.action == "link_move";
        var go = Cards.Button(move?.title ?? Texts.Machine_Move, () => Send(move!.action, move.environmentId), primary: true);
        go.IsEnabled = move?.environmentId is not null && !sent && !context.ReadOnly;
        var no = Cards.Button(Texts.Machine_NotNow, () => Send("decline", null));
        no.IsEnabled = !sent && !context.ReadOnly;
        Content = Cards.Chrome(title, detail, choice, move?.action == "clone_move" ? Cards.Words(Texts.Machine_NoProject, 11) : null,
            links ? Cards.Words(Texts.Machine_NotLinked.Fill(("label", label)), 11) : null, links ? Cards.Access(access, true, id => { access = id; Draw(); }) : null,
            Cards.Words(Texts.Machine_WhoCan, 11, "TextDim"), Cards.End(no, go));
    }

    private async void Send(string action, string? machine)
    {
        if (request.requestId is not { } id) return;
        sent = true;
        Draw();
        if (await context.Services.Conversation.AnswerAsync(id, "handoff", new { action, target_env_id = machine })) return;
        sent = false;
        Draw();
    }
}

/// <summary>"Link a machine?" and the sheet that reviews it (LinkRequestCard, LinkReviewSheet).</summary>
internal sealed partial class LinkRequestCard : UserControl
{
    public LinkRequestCard(TimelineLinkRequest request, RowContext context)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var hint = request.hint is { Length: > 0 } words ? Cards.Words(words) : null;
        if (request.approved is { } approved)
        {
            Content = Cards.Chrome(Cards.Title(Texts.Machine_LinkAsk), hint, Kit.Text(approved ? Texts.Machine_Linked : Texts.Machine_Declined, 12, "TextMuted", FontWeights.Medium));
            return;
        }
        async void Answer(bool yes) { if (request.requestId is { } id) await context.Services.Conversation.AnswerAsync(id, "link", new { approved = yes }); }
        var buttons = context.ReadOnly ? null : Cards.End(Cards.Button(Texts.Machine_Decline, () => Answer(false)), Cards.Button(Texts.Machine_Review, async () =>
        {
            if (await new LinkReview(XamlRoot, context.Services, request).AskAsync()) Answer(true);
        }, primary: true));
        Content = Cards.Chrome(Cards.Title(Texts.Machine_LinkAsk), hint, buttons);
    }
}

/// <summary>
/// Which machine to link, then its code and what agents may do there. What is typed stays here, as on the Mac: the
/// answer to the daemon is only yes.
/// </summary>
internal sealed class LinkReview(XamlRoot root, AppServices services, TimelineLinkRequest request)
{
    private const string Another = "__another__";
    private readonly ContentDialog dialog = new() { XamlRoot = root, RequestedTheme = ((FrameworkElement)root.Content).ActualTheme };
    private LinkSheetInput input = new(request.url, null, "", "", "", null);
    private string access = "";
    private bool second;

    public async Task<bool> AskAsync()
    {
        dialog.PrimaryButtonClick += (_, e) =>
        {
            var sheet = Sheet();
            if (second || sheet.usesExisting) return;
            e.Cancel = true;
            second = true;
            Draw();
        };
        dialog.SecondaryButtonClick += (_, e) =>
        {
            if (!second) return;
            e.Cancel = true;
            second = false;
            Draw();
        };
        Draw();
        try { return await dialog.ShowAsync() == ContentDialogResult.Primary; }
        catch (System.Runtime.InteropServices.COMException) { return false; }
    }

    private LinkSheet Sheet() => Rust.LinkSheet(services.Conversation.Machines(), [], input);

    private void Draw()
    {
        var sheet = Sheet();
        dialog.Title = sheet.title;
        var column = Kit.Column(14, Cards.Words(Texts.Machine_LinkDetail)).With(c => c.Width = 400);
        if (!second)
        {
            column.Children.Add(Kit.Text(Texts.Machine_Machine, 11, "Text", FontWeights.Medium));
            foreach (var m in sheet.machines) column.Children.Add(Machine(m.label, m.linked ? Texts.Machine_Linked : Texts.Machine_NotConnected, m.id == sheet.selected, () => Pick(m.id)));
            column.Children.Add(Machine(Texts.Machine_Another, "", input.choice == Another, () => Pick(Another)));
            if (sheet.needsAddress)
            {
                var box = Fields.Text(input.address, "https://", double.NaN, label: Texts.Machine_Address);
                box.TextChanged += (_, _) => { input = input with { address = box.Text }; Buttons(); };
                column.Children.Add(Kit.Column(4, Kit.Text(Texts.Machine_Address, 11, "Text", FontWeights.Medium), box, Cards.Words(Texts.Machine_NoAddress, 11)));
            }
            if (sheet.usesExisting) column.Children.Add(Cards.Words(Texts.Machine_Already.Fill(("label", sheet.targetName ?? "")), 11));
        }
        else
        {
            var code = Fields.Text(input.code, Texts.Machine_Paste, double.NaN, label: Texts.Machine_Code);
            code.TextChanged += (_, _) => { input = input with { code = code.Text, codeFor = Sheet().targetKey }; Buttons(); };
            var name = sheet.targetName is { Length: > 0 } t ? t : input.address.Trim() is { Length: > 0 } a ? a : Texts.Machine_TheMachine;
            column.Children.Add(Kit.Column(4, Kit.Text(Texts.Machine_Code, 11, "Text", FontWeights.Medium), code, Cards.Words(Texts.Machine_CreateLink.Fill(("name", name)), 11)));
            column.Children.Add(Cards.Access(access, false, id => { access = id; Draw(); }));
        }
        dialog.Content = column;
        Buttons();
    }

    private void Buttons()
    {
        var sheet = Sheet();
        dialog.PrimaryButtonText = second ? Texts.Machine_Link : sheet.usesExisting ? Texts.Machine_UseLink : Texts.Machine_Continue;
        dialog.IsPrimaryButtonEnabled = second ? input.code.Trim().Length > 0 : sheet.usesExisting || (sheet.needsAddress ? input.address.Trim().Length > 0 : sheet.selected is not null);
        dialog.SecondaryButtonText = second ? Texts.Machine_Back : "";
        dialog.CloseButtonText = Texts.Common_Cancel;
        dialog.DefaultButton = ContentDialogButton.Primary;
    }

    private void Pick(string id)
    {
        input = input with { choice = id };
        Draw();
    }

    private static SoftButton Machine(string title, string detail, bool chosen, Action pick)
    {
        var row = SoftButton.OfRow(Kit.Line(8, ("Auto", new RadioButton { IsChecked = chosen, IsHitTestVisible = false, IsTabStop = false, MinWidth = 0, MinHeight = 0, Padding = new Thickness(0) }),
            ("*", Kit.Text(title, 13, "Text", FontWeights.Medium)), ("Auto", Kit.Text(detail, 11, "TextMuted"))), pick, 34).Named(title).State(chosen ? Texts.Markdown_Selected : "");
        (row.Padding, row.BorderBrush, row.BorderThickness) = (new Thickness(10, 3, 10, 3), Tokens.Brush("Fg", 0.12), new Thickness(1));
        return row;
    }
}

/// <summary>"Sign in to {server}", in the conversation (McpSignInCard).</summary>
internal sealed partial class McpSignInCard : UserControl
{
    private readonly AppServices services;
    private readonly TimelineCard.McpSignIn card;
    private readonly bool readOnly;

    public McpSignInCard(RowContext c)
    {
        (services, card, readOnly) = (c.Services, (TimelineCard.McpSignIn)c.Item.Card!, c.ReadOnly);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        this.While(() => { services.Conversation.Mcp.Changed += Draw; Draw(); }, () => services.Conversation.Mcp.Changed -= Draw);
        Draw();
    }

    private void Draw()
    {
        var (model, server) = (services.Conversation.Mcp, card.server);
        string With(string text) => text.Fill(("server", server));
        var state = model.StateOf(server);
        if (state != McpCardState.Asks)
        {
            Content = Kit.Row(8, Kit.Icon(AppIcon.Server, 12, "TextMuted"), Kit.Text(With(state switch { McpCardState.SignedIn => Texts.Mcp_SignedIn, McpCardState.TurnedOff => Texts.Mcp_IsOff, _ => Texts.Mcp_Needs }), 13, "TextMuted"),
                state == McpCardState.SignedIn ? Kit.Icon(AppIcon.Check, 12, "DoneGreen") : null).Pad(0, 3, 0, 3);
            return;
        }
        var tile = Kit.Box(Kit.Icon(AppIcon.Server, 16), "WarmCard", "SurfaceBorder").With(b => (b.Width, b.Height) = (36, 36));
        var signIn = SoftButton.Action(Texts.Mcp_SignIn, () => _ = McpSignInDialog.ShowAsync(XamlRoot, services, server), height: 24).Named(With(Texts.Mcp_SignInTo));
        signIn.IsEnabled = !readOnly;
        var head = Kit.Line(12, ("Auto", tile), ("*", Kit.Column(1, Kit.Text(With(Texts.Mcp_SignInTo), 13, "Text", FontWeights.Medium), card.summary is { Length: > 0 } s ? Kit.Text(s, 11, "TextMuted") : null)
            .With(p => p.VerticalAlignment = VerticalAlignment.Center)), ("Auto", signIn));
        Content = Kit.Box(Kit.Column(12, head, Cards.Words(Texts.Mcp_Why, 13), readOnly ? null : Kit.Row(12, Rows.Link(Texts.Mcp_DontAsk, () => model.Mute(server)), Rows.Link(With(Texts.Mcp_TurnOff), () => _ = model.TurnOffAsync(server)))),
            "WarmCard", "SurfaceBorder", 12, new Thickness(16));
    }
}

/// <summary>The sign-in itself: the browser, then the address it came back with. The settings open it too.</summary>
internal static class McpSignInDialog
{
    public static async Task ShowAsync(XamlRoot root, AppServices services, string server)
    {
        var model = services.Conversation.Mcp;
        Uri? page = null;
        var state = new ContentPresenter { HorizontalContentAlignment = HorizontalAlignment.Stretch };
        var problem = Cards.Words("", 13, "Removed").Shown(false);
        var box = Fields.Text("", "", double.NaN, label: Texts.Mcp_Address);
        var dialog = new ContentDialog
        {
            XamlRoot = root, Title = Texts.Mcp_SignInTo.Fill(("server", server)), RequestedTheme = ((FrameworkElement)root.Content).ActualTheme, CloseButtonText = Texts.Common_Cancel, DefaultButton = ContentDialogButton.Primary,
            Content = Kit.Column(14, Cards.Words(Texts.Mcp_Approve, 13), state, problem).With(c => c.Width = 460), PrimaryButtonText = Texts.Mcp_Finish, IsPrimaryButtonEnabled = false,
        };
        void Say(string words) { problem.Text = words; problem.Shown(words.Length > 0); }
        box.TextChanged += (_, _) => dialog.IsPrimaryButtonEnabled = page is not null && box.Text.Trim().Length > 0;
        async Task StartAsync()
        {
            Say("");
            dialog.IsPrimaryButtonEnabled = false;
            state.Content = Kit.Text(Texts.Mcp_Starting, 13, "TextMuted");
            (page, var why) = await model.StartAsync(server);
            if (page is null)
            {
                state.Content = null;
                Say(why);
                (dialog.PrimaryButtonText, dialog.IsPrimaryButtonEnabled) = (Texts.Mcp_TryAgain, true);
                return;
            }
            dialog.PrimaryButtonText = Texts.Mcp_Finish;
            var url = page.AbsoluteUri;
            state.Content = Kit.Column(10, Kit.Row(8, SoftButton.Action(Texts.Mcp_OpenPage, () => services.OpenLink(url), icon: AppIcon.Globe), Markdown.CopyButton.Of(() => url, Texts.Mcp_CopyLink, services, 28)),
                Kit.Text(Texts.Mcp_Address, 13, "Text"), box);
        }
        dialog.PrimaryButtonClick += async (_, e) =>
        {
            var wait = e.GetDeferral();
            e.Cancel = true;
            if (page is null) await StartAsync();
            else
            {
                (box.IsEnabled, dialog.IsPrimaryButtonEnabled) = (false, false);
                var why = await model.FinishAsync(server, box.Text);
                (box.IsEnabled, dialog.IsPrimaryButtonEnabled) = (true, true);
                Say(why);
                e.Cancel = why.Length > 0;
            }
            wait.Complete();
        };
        dialog.Opened += (_, _) => _ = StartAsync();
        try { await dialog.ShowAsync(); }
        catch (System.Runtime.InteropServices.COMException) { }
    }
}
