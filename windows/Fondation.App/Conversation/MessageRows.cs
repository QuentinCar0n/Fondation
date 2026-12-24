using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Markdown;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using uniffi.fondation_client_core;
using TimelineEntry = Fondation.App.Core.TimelineEntry;

namespace Fondation.App.Conversation;

/// <summary>
/// The actions of a message: there for the keyboard and a screen reader at any time, seen while the pointer is on
/// the row, while one has the focus, or always under the latest reply.
/// </summary>
internal sealed class ActionBar
{
    private readonly FrameworkElement bar;
    private bool over, focused;

    public ActionBar(FrameworkElement row, FrameworkElement bar)
    {
        this.bar = bar;
        bar.OpacityTransition = Motion.Reduced ? null : new ScalarTransition { Duration = TimeSpan.FromMilliseconds(120) };
        row.PointerEntered += (_, _) => { over = true; Show(); };
        row.PointerExited += (_, _) => { over = false; Show(); };
        row.PointerCanceled += (_, _) => { over = false; Show(); };
        bar.GotFocus += (_, _) => { focused = true; Show(); };
        bar.LostFocus += (_, _) => { focused = false; Show(); };
        Show();
    }

    public bool Pinned { get; set { field = value; Show(); } }

    private void Show() => bar.Opacity = over || focused || Pinned ? 1 : 0;
}

/// <summary>A message of the user (TimelineUserMessageRow): chips, the text in its bubble, files, where it comes from, actions.</summary>
internal sealed partial class UserRow : GroupView, ITimelineRow
{
    private readonly RowContext context;
    private readonly StackPanel column = new() { Spacing = 6, HorizontalAlignment = HorizontalAlignment.Right };
    private TimelineEntry item;
    private TimelineUserMessage? drawn;

    public UserRow(RowContext context)
    {
        this.context = context;
        item = context.Item;
        IsTabStop = false;
        Content = new Grid { Children = { column }, Padding = new Thickness(48, 0, 0, 0), Background = Tokens.Clear };
        ContextRequested += Menu;
        Update(context.Item);
    }

    private AppServices Services => context.Services;
    private TimelineUserMessage Message => ((TimelineCard.User)item.Card!).message;

    public void Update(TimelineEntry next)
    {
        item = next;
        if (drawn is not null && Same(drawn, Message)) return;
        drawn = Message;
        Draw(Message);
        this.Id("fd.message.user");
    }

    /// <summary>The records of the core compare their lists by reference: the words and the numbers say enough.</summary>
    private static bool Same(TimelineUserMessage a, TimelineUserMessage b) =>
        a.fullText == b.fullText && a.lineLimit == b.lineLimit && a.isLong == b.isLong && a.canEdit == b.canEdit && a.canRevertFiles == b.canRevertFiles && a.steer == b.steer
        && a.sender == b.sender && a.skills.Count == b.skills.Count && a.attachments.Count == b.attachments.Count;

    private void Draw(TimelineUserMessage m)
    {
        column.Children.Clear();
        if (m.sender is { } sender) column.Children.Add(Sender(sender));
        if (m.hasBubble) column.Children.Add(Bubble(m));
        if (m.healthSummary is { Length: > 0 }) column.Children.Add(Kit.Box(Kit.Row(6, Kit.Icon(AppIcon.Health, 12, "TextMuted"), Kit.Text(Texts.Message_Health, 12, "TextMuted", FontWeights.Medium)), "Fg06", radius: 8,
            padding: new Thickness(8, 4, 8, 4)).With(b => { b.HorizontalAlignment = HorizontalAlignment.Right; b.Tip(m.healthSummary); }));
        if (m.attachments.Count > 0) column.Children.Add(Attachments.Of(m.attachments, context));
        if (m.steer is { } steer)
        {
            column.Children.Add(Kit.Row(4, Kit.Icon(AppIcon.Delegated, 11, steer.unread ? "Amber" : "TextDim"), steer.label is { } words ? Kit.Text(words, 11, "TextMuted") : null)
                .With(r => r.HorizontalAlignment = HorizontalAlignment.Right).Tip(steer.help).Named(steer.accessibilityLabel));
        }
        if (m.sender is { threadId: { } thread }) column.Children.Add(Rows.Link(Texts.Message_OpenThread, () => Services.Conversation.OpenThread(thread, Rows.CtrlHeld)).With(b => b.HorizontalAlignment = HorizontalAlignment.Right));
        if (m.sender is { opensAutomation: true }) column.Children.Add(Rows.Link(Texts.Message_OpenAutomation, () => Services.OpenSettings("scheduled-tasks")).With(b => b.HorizontalAlignment = HorizontalAlignment.Right));
        if (context.ReadOnly) return;
        var edit = SoftButton.OfIcon(AppIcon.Reset, Texts.Message_Edit, AskEdit, 22, 14, "TextMuted");
        edit.IsEnabled = m.canEdit;
        edit.Opacity = m.canEdit ? 1 : 0.4;
        var bar = Kit.Row(2, CopyButton.Of(() => m.fullText, Texts.Message_Copy, Services), CopyButton.Of(() => m.link, Texts.Message_CopyLink, Services, icon: AppIcon.Link), edit);
        bar.HorizontalAlignment = HorizontalAlignment.Right;
        column.Children.Add(bar);
        _ = new ActionBar(this, bar);
    }

    private static StackPanel Sender(TimelineSender s)
    {
        var ink = s.kind == TimelineSenderKind.Guest ? "Guest" : "TextMuted";
        return Kit.Row(4, s.symbol is { } symbol ? Rows.Symbol(symbol, 10, ink) : null, Kit.Text(s.label, 11, ink, s.kind == TimelineSenderKind.Guest ? FontWeights.Medium : null))
            .With(r => r.HorizontalAlignment = HorizontalAlignment.Right).Named(s.accessibilityLabel);
    }

    private Grid Bubble(TimelineUserMessage m)
    {
        var size = Services.Theme.TextSize(15);
        var inside = Kit.Column(6);
        foreach (var c in m.citations) inside.Children.Add(Chip(AppIcon.Quote, c.label, c.accessibilityLabel, () => _ = Services.Conversation.Page.JumpAsync(c.citation.messageId, top: true)));
        if (m.contexts.Count > 0) inside.Children.Add(new WrapRow(4).Fill(m.contexts.Select(r => (UIElement)Chip(AppIcon.Attach, r.label, r.label, null).With(b => b.Opacity = r.available ? 1 : 0.6))));
        if (m.showsText) inside.Children.Add(Words(m, size));
        if (m.isLong)
        {
            var more = SoftButton.Ghost(m.lineLimit is null ? Texts.Message_ShowLess : Texts.Message_ShowFull, () => (context.Page ?? Services.Conversation.Page).OpenMessage(item.Id, m.lineLimit is not null), text: "TextMuted");
            more.HorizontalAlignment = HorizontalAlignment.Left;
            more.Margin = new Thickness(-6, 0, 0, 0);
            inside.Children.Add(more);
        }
        var bubble = Kit.Box(inside, "Bubble", radius: 14, padding: new Thickness(12, 10, 12, 10));
        var tint = m.sender?.kind == TimelineSenderKind.Guest ? new Border { CornerRadius = new CornerRadius(14), Background = Tokens.Brush("Guest", 0.14), IsHitTestVisible = false } : null;
        return new Grid { HorizontalAlignment = HorizontalAlignment.Right }.Fill([bubble, tint]);
    }

    /// <summary>The text; a skill it names is a chip in the line.</summary>
    private RichTextBlock Words(TimelineUserMessage m, double size)
    {
        var text = new SelectableText(new TextLook(size) { Leading = 0.17, MaxLines = (int)(m.lineLimit ?? 0) }) { ItemId = item.Id };
        LinkMenus.Follow(text, new MarkdownContext(Services, context.ThreadId, item.Id));
        if (m.skills.Count == 0) return text.Set(m.text).View;
        var paragraph = new Paragraph();
        text.View.Blocks.Clear();
        text.View.Blocks.Add(paragraph);
        var at = 0;
        foreach (var skill in m.skills)
        {
            if (skill.start > at) paragraph.Inlines.Add(new Run { Text = m.text[at..(int)skill.start] });
            paragraph.Inlines.Add(new InlineUIContainer { Child = SkillChip(skill.name) });
            at = (int)skill.end;
        }
        if (at < m.text.Length) paragraph.Inlines.Add(new Run { Text = m.text[at..] });
        return text.View;
    }

    private SoftButton SkillChip(string name)
    {
        var chip = new SoftButton
        {
            Height = 20, Padding = new Thickness(4, 0, 4, 0), CornerRadius = new CornerRadius(4), Margin = new Thickness(0, 0, 0, -5), HoverFill = Tokens.Fixed(0x346BF1, 0.10), Background = Tokens.Fixed(0x346BF1, 0.12),
            Content = Kit.Row(3, Kit.Icon(AppIcon.Sparkle, 10).With(i => i.Foreground = Tokens.Fixed(0x346BF1)), Kit.Text(name, 13, weight: FontWeights.Medium).With(t => t.Foreground = Tokens.Fixed(0x346BF1))),
        }.Named(Texts.Skill_Chip.Fill(("name", name)));
        return chip.Does(() =>
        {
            var skill = Services.Conversation.Page.Skill(name);
            var card = new Flyout { Placement = FlyoutPlacementMode.Top };
            var view = skill is { Path.Length: > 0 } s ? SoftButton.Action(Texts.Skill_View, () => { card.Hide(); Services.Conversation.OpenFile(s.Path); }, height: 24) : null;
            card.Content = Kit.Column(6, Kit.Text(name, 13, "Text", FontWeights.Medium), Kit.Text(skill?.Description is { Length: > 0 } d ? d : Texts.Skill_None, 13, "TextMuted", wrap: true), view)
                .With(p => p.Width = 260).Named(Texts.Skill_Card.Fill(("name", name)));
            card.ShowAt(chip);
        });
    }

    private static SoftButton Chip(AppIcon icon, string label, string name, Action? click)
    {
        var chip = new SoftButton
        {
            MinHeight = 24, Padding = new Thickness(8, 0, 8, 0), CornerRadius = new CornerRadius(6), HorizontalAlignment = HorizontalAlignment.Left, IsHitTestVisible = click is not null, IsTabStop = click is not null,
            Content = Kit.Row(5, Kit.Icon(icon, 11, "TextMuted"), Kit.Text(label, 12, "Text", FontWeights.Medium).With(t => t.MaxWidth = 420)),
        }.Colors("Fg06", "Fg08").Named(name);
        return click is null ? chip : chip.Does(click);
    }

    private void Menu(UIElement sender, ContextRequestedEventArgs e)
    {
        if (context.ReadOnly) return;
        e.Handled = true;
        var m = Message;
        Rows.ShowMenu(this, e, [new("copy", Texts.Message_Copy) { Run = () => Services.Copy(m.fullText, "") }, new("link", Texts.Message_CopyLink) { Run = () => Services.Copy(m.link, "") },
            new("edit", Texts.Message_EditMenu) { Run = AskEdit, Disabled = !m.canEdit }]);
    }

    /// <summary>"Edit from here?": Cancel, Revert files too, Revert and keep changes. It goes away when a turn starts.</summary>
    private async void AskEdit()
    {
        var asked = item;
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot, Title = Texts.Message_EditAsk, Content = Kit.Text(Texts.Message_EditDetail, 14, "FgMuted", wrap: true), CloseButtonText = Texts.Common_Cancel,
            SecondaryButtonText = Texts.Message_EditFiles, PrimaryButtonText = Texts.Message_EditKeep, IsSecondaryButtonEnabled = Message.canRevertFiles, DefaultButton = ContentDialogButton.Primary,
            RequestedTheme = ((FrameworkElement)XamlRoot.Content).ActualTheme,
        };
        // Three buttons share the width: the usual one cuts "Revert and keep changes".
        dialog.Resources["ContentDialogMinWidth"] = 660.0;
        dialog.Resources["ContentDialogMaxWidth"] = 660.0;
        void Turn() { if (!Message.canEdit) dialog.Hide(); }
        var page = Services.Conversation.Page;
        page.Updated += Turn;
        try
        {
            var answer = await dialog.ShowAsync();
            if (answer != ContentDialogResult.None) await Services.Conversation.EditFromHereAsync(asked, answer == ContentDialogResult.Secondary);
        }
        // Another dialog is open already.
        catch (System.Runtime.InteropServices.COMException) { }
        finally { page.Updated -= Turn; }
    }
}

/// <summary>A reply (TimelineAssistantMessageRow): its text, then its actions and its time.</summary>
internal sealed partial class AssistantRow : GroupView, ITimelineRow
{
    private readonly RowContext context;
    private readonly MarkdownView text;
    private readonly StackPanel column = new() { Spacing = 8 };
    private readonly ProgressRing writing = new() { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0, HorizontalAlignment = HorizontalAlignment.Left };
    private StackPanel? bar;
    private ActionBar? actions;
    private TimelineEntry item;

    public AssistantRow(RowContext context)
    {
        this.context = context;
        item = context.Item;
        IsTabStop = false;
        text = new MarkdownView(new MarkdownContext(context.Services, context.ThreadId, item.Id), context.Services.Theme.TextSize(15));
        column.Children.Add(text);
        Content = new Grid { Children = { column }, Background = Tokens.Clear };
        ContextRequested += Menu;
        this.Id("fd.message.assistant");
        Update(context.Item);
    }

    private AppServices Services => context.Services;
    private TimelineReply Reply => ((TimelineCard.Assistant)item.Card!).reply;

    public void Update(TimelineEntry next)
    {
        item = next;
        var r = Reply;
        if (r.proactive && column.Children[0] is MarkdownView) column.Children.Insert(0, new Pill(Texts.Timeline_Proactive, Tone.Proactive, AppIcon.Sparkle));
        text.Set(r.text, r.streaming);
        Put(writing, r.streaming);
        var shows = r.showsActions && !context.ReadOnly;
        if (shows && bar is null)
        {
            bar = Bar();
            actions = new ActionBar(this, bar);
        }
        if (bar is not null) Put(bar, shows);
        if (actions is not null) actions.Pinned = r.pinsActions;
    }

    private void Put(UIElement element, bool shown)
    {
        var at = column.Children.IndexOf(element);
        if (shown && at < 0) column.Children.Add(element);
        else if (!shown && at >= 0) column.Children.RemoveAt(at);
    }

    private StackPanel Bar()
    {
        var c = Services.Conversation;
        var time = item.CreatedAtMs > 0 ? Kit.Text(Services.Clock.Time(item.CreatedAtMs), 11, "TextDim").Pad(6, 0, 0, 0).Tip(Services.Clock.Full(item.CreatedAtMs)) : null;
        var reply = SoftButton.OfIcon(AppIcon.Reply, Texts.Message_Reply, () => c.Composer?.Quote(Reply.text, item.Id), 22, 14, "TextMuted");
        void Follow() => reply.Shown(c.Composer is not null);
        reply.While(() => { c.Changed += Follow; Follow(); }, () => c.Changed -= Follow);
        Follow();
        return Kit.Row(2, CopyButton.Of(() => Reply.text, Texts.Message_CopyReply, Services), new ReadAloudButton(Services, () => Reply.text),
            SoftButton.OfIcon(AppIcon.Branch, Texts.Message_Fork, () => _ = c.ForkAsync(item), 22, 14, "TextMuted"), reply, time).With(b => b.Margin = new Thickness(-4, 0, 0, 0));
    }

    private void Menu(UIElement sender, ContextRequestedEventArgs e)
    {
        if (Reply.streaming || context.ReadOnly) return;
        e.Handled = true;
        var c = Services.Conversation;
        Rows.ShowMenu(this, e,
        [
            new("copy", Texts.Message_CopyReply) { Run = () => Services.Copy(Reply.text, "") }, new("read", Texts.Message_ReadAloud) { Run = () => ReadAloudButton.Read(Services, Reply.text, XamlRoot) },
            new("fork", Texts.Message_Fork) { Run = () => _ = c.ForkAsync(item) }, new("reply", Texts.Message_Reply) { Run = () => c.Composer?.Quote(Reply.text, item.Id), Disabled = c.Composer is null },
        ]);
    }
}

/// <summary>"Read aloud" of a reply: the voice reads it, stops, or goes on.</summary>
internal sealed partial class ReadAloudButton : UserControl
{
    public ReadAloudButton(AppServices services, Func<string> text)
    {
        IsTabStop = false;
        var reader = services.Conversation.Reader;
        var button = SoftButton.OfIcon(AppIcon.Speaker, Texts.Message_ReadAloud, null, 22, 14, "TextMuted");
        Content = button;
        if (reader is null) { this.Shown(false); return; }
        bool Mine() => reader.Current == text();
        button.Does(() =>
        {
            if (!Mine()) Read(services, text(), XamlRoot);
            else if (reader.Paused) reader.Resume();
            else reader.Stop();
        });
        void Say()
        {
            var words = !Mine() ? Texts.Message_ReadAloud : reader.Preparing ? Texts.Read_Cancel : reader.Paused ? Texts.Read_Resume : Texts.Read_Stop;
            button.Tip(words).Named(words);
            ((RoleIcon)button.Content).IconVariant = Mine() ? FluentIcons.Common.IconVariant.Filled : FluentIcons.Common.IconVariant.Regular;
        }
        this.While(() => { reader.Changed += Say; Say(); }, () => reader.Changed -= Say);
    }

    /// <summary>Says so when there is nothing to read once the code is left out.</summary>
    public static async void Read(AppServices services, string text, XamlRoot root)
    {
        if (services.Conversation.Reader?.Read(text) != false) return;
        var dialog = new ContentDialog
        {
            XamlRoot = root, Title = Texts.Read_Failed, Content = Kit.Text(Texts.Read_Nothing, 14, "FgMuted", wrap: true), CloseButtonText = Texts.Read_Ok,
            RequestedTheme = ((FrameworkElement)root.Content).ActualTheme,
        };
        try { await dialog.ShowAsync(); }
        catch (System.Runtime.InteropServices.COMException) { }
    }
}
