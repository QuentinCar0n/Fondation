using Fondation.App.Approvals;
using Fondation.App.Composer;
using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.System;

namespace Fondation.App.Surfaces;

/// <summary>A chat beside the thread (SideChatView): its bar, its messages with the rows of the conversation, its own field.</summary>
internal sealed partial class SideChatSurface : GroupView
{
    private readonly AppServices services;
    private readonly SideChatModel model;
    private readonly TextBlock title = Kit.Text("", 12, "TextStrong", FontWeights.Medium).Id("fd.side.title");
    private readonly SoftButton add, main, delete, send;
    private readonly TextBox field;
    private readonly ProgressRing ring = new() { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0 };

    public SideChatSurface(AppServices services, SideChatModel model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        add = new SoftButton { MinHeight = 24, Padding = new Thickness(8, 0, 8, 0), CornerRadius = new CornerRadius(5), Content = Kit.Text(Texts.Media_AddToChat, 12, "Text", FontWeights.Medium) }
            .Colors(null, "Fg06").Does(model.AddToChat).Named(Texts.Media_AddToChat, "fd.side.add");
        main = SoftButton.OfIcon(AppIcon.Maximize, Texts.Panel_OpenInMain, model.OpenInMain, 24, 12, "TextMuted").Id("fd.side.main");
        delete = SoftButton.OfIcon(AppIcon.Delete, Texts.Side_Delete, () => _ = DeleteAsync(), 24, 12, "TextMuted").Id("fd.side.delete");
        var close = SoftButton.OfIcon(AppIcon.Close, Texts.Side_Close, () => services.Shell.Panel = services.Shell.Panel.CloseTab("sidechat"), 24, 12, "TextMuted").Id("fd.side.close");
        var bar = Kit.Line(4, ("*", title), ("Auto", add), ("Auto", main), ("Auto", delete), ("Auto", close)).With(g => { g.Height = 36; g.Padding = new Thickness(12, 0, 4, 0); });

        field = new TextBox
        {
            FontSize = 14, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, BorderThickness = new Thickness(0), Background = Tokens.Clear, MinHeight = 24, MaxHeight = 126, Padding = new Thickness(0, 2, 0, 2),
        };
        foreach (var key in new[] { "TextControlBackgroundPointerOver", "TextControlBackgroundFocused" }) field.Resources[key] = Tokens.Clear;
        field.TextChanged += (_, _) => { var text = field.Text.Replace("\r\n", "\n").Replace('\r', '\n'); if (text != model.Text) model.SetText(text); };
        field.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Enter || ChatViews.RowSurface.Down(VirtualKey.Shift)) return;
            e.Handled = true;
            _ = model.SendAsync();
        };
        var attach = SoftButton.OfIcon(AppIcon.Attach, Texts.Side_Attach, () => _ = AttachAsync(), 24, 14, "TextMuted").Id("fd.side.attach");
        send = new SoftButton { Width = 28, Height = 28, CornerRadius = new CornerRadius(14), Content = Kit.Icon(AppIcon.Send, 14, "TextStrong") }.Colors("Pill", "Fg06").Does(() => _ = model.SendAsync()).Tip(Texts.Side_Send).Named(Texts.Side_Send, "fd.side.send");
        var composer = Kit.Box(Kit.Column(8, field, new AttachmentChips(services, model.Files), Kit.Line(6, ("Auto", attach), ("Auto", ring), ("*", null), ("Auto", send))), "ComposerBg", "ComposerBorder", 14, new Thickness(12));

        var timeline = new TimelineView(services, model.Page) { BottomInset = 0 };
        timeline.SizeChanged += (_, e) => { timeline.ColumnLeft = 16; timeline.ColumnWidth = Math.Max(0, e.NewSize.Width - 32); };
        // The question stands on the field, as in the conversation.
        var foot = Kit.Column(0, new QuestionDrawer(services, model.Questions), composer.With(c => Canvas.SetZIndex(c, 1))).Pad(12, 0, 12, 12);
        Content = Kit.Stack(0, ("Auto", bar), ("Auto", Kit.Rule("Border")), ("*", timeline), ("Auto", foot)).With(g => g.Background = Tokens.Brush("Canvas"));
        this.Named(Texts.Side_Title, "fd.side");
        this.While(() => { model.Changed += Draw; Draw(); DispatcherQueue.TryEnqueue(() => { if (IsLoaded) field.Focus(FocusState.Programmatic); }); }, () => model.Changed -= Draw);
    }

    private void Draw()
    {
        title.Text = model.Title;
        field.PlaceholderText = model.Placeholder;
        field.Named(model.Placeholder, "fd.side.field");
        // The field writes its own line ends: only another text is put in it.
        if (field.Text.Replace("\r\n", "\n").Replace('\r', '\n') != model.Text) field.Text = model.Text;
        var ready = model.HasMessages && services.Conversation.Composer is not null;
        (add.IsEnabled, add.Opacity) = (ready, ready ? 1 : 0.5);
        ToolTipService.SetToolTip(add, model.HasMessages ? Texts.Side_AddTip : Texts.Panel_NeedsMessage);
        foreach (var b in new[] { main, delete }) (b.IsEnabled, b.Opacity) = (model.HasThread, model.HasThread ? 1 : 0.4);
        ring.Shown(model.Files.Uploads.Any(u => !u.Failed));
        (send.IsEnabled, send.Opacity) = (model.CanSend, model.CanSend ? 1 : 0.5);
    }

    private async Task AttachAsync()
    {
        var picker = new Windows.Storage.Pickers.FileOpenPicker();
        picker.FileTypeFilter.Add("*");
        WinRT.Interop.InitializeWithWindow.Initialize(picker, services.MainWindowHandle());
        var files = await picker.PickMultipleFilesAsync();
        if (files.Count > 0) await model.Files.AddAsync([.. files.Select(f => f.Path)]);
    }

    private async Task DeleteAsync()
    {
        if (await Dialogs.AskAsync(XamlRoot, Texts.Side_DeleteAsk.Fill(("title", model.Title)), Texts.Side_DeleteDetail, Texts.Delete_Confirm, destructive: true)) await model.DeleteAsync();
    }
}

/// <summary>"Context from" the open thread, over the messages of its side chat.</summary>
internal sealed partial class SideChatOrigin : UserControl
{
    public SideChatOrigin(AppServices services)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        void Draw()
        {
            var parent = services.Facts.Thread(services.Shell.ThreadId);
            Content = parent is null ? null : Dividers.Of(AppIcon.SideChat, Texts.Side_Context.Fill(("title", parent.title)), "").Pad(0, 0, 0, 14);
        }
        this.While(() => { services.Facts.Changed += Draw; Draw(); }, () => services.Facts.Changed -= Draw);
        Draw();
    }
}
