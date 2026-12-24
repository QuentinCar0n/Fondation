using Fondation.App.ChatViews;
using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Platform;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Fondation.App.Conversation;

/// <summary>
/// The title of the open thread in the band of the window: project, "+", parent, title. A click on the title opens
/// the menu of the thread, a second one at once renames it (FondationMacApp.swift, chatColumn).
/// </summary>
internal sealed partial class ThreadTitle : UserControl, ITitleBarContent
{
    private readonly AppServices services;
    private readonly ShellViewModel shell;
    private readonly ProjectBadge badge = new() { Size = 14 };
    private readonly TextBlock project = Kit.Text("", 14, "FgMuted", FontWeights.Medium).Id("fd.thread.project"), title = Kit.Text("", 14, "Fg", FontWeights.Medium), parent = Kit.Text("", 14, "FgMuted", FontWeights.Medium);
    private readonly SoftButton projectButton, add, parentButton, titleButton, merge;
    private readonly StackPanel row;
    private readonly TextBlock slash = Slash(), parentSlash = Slash();
    private readonly TextBox box;
    private readonly ContentPresenter mergeMark = new();
    private string? parentId;
    private bool renaming, clicked;

    public ThreadTitle(AppServices services)
    {
        this.services = services;
        shell = services.Shell;
        IsTabStop = false;
        project.MaxWidth = 220;
        // A title made from the first words of a message may have several lines.
        title.MaxLines = 1;
        parent.MaxWidth = 220;
        projectButton = Plain(Kit.Row(6, badge, project)).Tip(Texts.Thread_ProjectSettings).Does(() => services.OpenSettings("projects")).Id("fd.thread.projectSettings");
        add = SoftButton.OfIcon(AppIcon.Add, "", () => shell.StartDraft(shell.CurrentProject?.Id), 20, 13).Id("fd.thread.newInProject");
        parentButton = Plain(parent).Does(() => { if (parentId is { } id) shell.Open(id); }).Id("fd.thread.parent");
        // The name says the title: a button "More thread actions" that reads its title to a screen reader.
        titleButton = Plain(title).Tip(Texts.Thread_More).Id("fd.thread.title");
        AutomationProperties.SetHelpText(titleButton, Texts.Thread_More);
        AutomationProperties.SetHeadingLevel(titleButton, Microsoft.UI.Xaml.Automation.Peers.AutomationHeadingLevel.Level1);
        titleButton.Click += (_, _) => Clicked();
        titleButton.DoubleTapped += (_, e) => { clicked = false; e.Handled = true; Rename(); };
        titleButton.ContextRequested += (_, e) => { e.Handled = true; ShowMenu(); };
        box = Fields.Text("", Texts.Thread_RenameField, 360, label: Texts.Thread_Rename);
        box.FontWeight = FontWeights.Medium;
        box.FontSize = 14;
        box.KeyDown += Key;
        box.LostFocus += (_, _) => { if (renaming) Save(); };
        merge = new SoftButton { Width = 24, Height = 24, Content = mergeMark }.Does(() => _ = MergeAsync()).Id("fd.thread.merge");
        row = Kit.Row(8, projectButton, add, slash, parentButton, parentSlash, titleButton, box.Shown(false), new ChatViews.OriginBadge(services), merge);
        Content = row;
        this.While(() =>
        {
            shell.PropertyChanged += Follow;
            services.Facts.Changed += Show;
            services.Conversation.Head.Changed += Show;
            services.Conversation.RenameAsked += Rename;
            Show();
        }, () =>
        {
            shell.PropertyChanged -= Follow;
            services.Facts.Changed -= Show;
            services.Conversation.Head.Changed -= Show;
            services.Conversation.RenameAsked -= Rename;
        });
        Show();
    }

    public IReadOnlyList<FrameworkElement> TitleBarControls => [row];

    private static TextBlock Slash() => Kit.Text("/", 14, "FgMuted").Pad(4, 0, 4, 0);

    private static SoftButton Plain(UIElement content) => new() { HoverFill = Tokens.Clear, Padding = new Thickness(0), MinHeight = 28, Content = content };

    private void Follow(object? _, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(ShellViewModel.Title) or nameof(ShellViewModel.ProjectName) or nameof(ShellViewModel.HasThread) or nameof(ShellViewModel.DraftProject)) Show();
        if (e.PropertyName == nameof(ShellViewModel.HasThread)) Stop();
    }

    private void Show()
    {
        var at = shell.HasThread ? shell.CurrentProject : shell.DraftProject;
        foreach (var e in new UIElement[] { projectButton, slash }) e.Shown(at is not null);
        add.Shown(at is not null && shell.HasThread);
        project.Text = badge.ProjectName = at?.Name ?? "";
        projectButton.Named(Texts.Thread_ProjectSettingsFor.Fill(("name", project.Text)));
        var words = Texts.Thread_NewIn.Fill(("name", project.Text));
        add.Tip(words).Named(words);

        var facts = services.Facts.Thread(shell.ThreadId);
        var above = services.Facts.Thread(facts?.parentThreadId);
        parentId = above?.id;
        parentButton.Shown(above is not null);
        parentSlash.Shown(above is not null);
        parent.Text = above?.title ?? "";
        parentButton.Tip(Texts.Thread_OpenParent.Fill(("title", parent.Text))).Named(Texts.Thread_OpenParent.Fill(("title", parent.Text)));

        if (title.Text != shell.Title)
        {
            // A title the model wrote, or a new one, fades in.
            var same = titleButton.Tag as string == (shell.ThreadId ?? "") && title.Text.Length > 0;
            title.Text = shell.Title;
            if (same && !Motion.Reduced) Motion.To(title, "Opacity", 1, TimeSpan.FromMilliseconds(350), 0);
        }
        titleButton.Tag = shell.ThreadId ?? "";
        titleButton.Named(shell.Title);
        titleButton.IsHitTestVisible = shell.HasThread;

        var head = services.Conversation.Head;
        merge.Shown(facts?.linkOrigin == "fork" && !renaming);
        var ready = head.Merge?.Available == true && !head.Merging;
        merge.IsEnabled = ready;
        mergeMark.Content = head.Merging ? new ProgressRing { Width = 13, Height = 13, MinWidth = 0, MinHeight = 0 } : Kit.Icon(AppIcon.Merge, 14, ready ? "Fg" : "FgMuted");
        ToolTipService.SetToolTip(merge, head.Merge?.Available == true ? head.ParentTitle is { } p ? Texts.Merge_Into.Fill(("parent", p)) : Texts.Merge_IntoSource : Texts.Merge_NotReady);
        merge.Named(head.ParentTitle is { } to ? Texts.Merge_BackTo.Fill(("parent", to)) : Texts.Merge_BackToSource);
    }

    // A click waits for the time of a double click, as on the Mac: the menu would hide the second one.

    private async void Clicked()
    {
        if (clicked) return;
        clicked = true;
        await Task.Delay((int)new Windows.UI.ViewManagement.UISettings().DoubleClickTime);
        if (!clicked || renaming) return;
        clicked = false;
        ShowMenu();
    }

    private void ShowMenu()
    {
        clicked = false;
        if (shell.ThreadId is not { } id) return;
        // A settled thread is not in the list of the sidebar: it has no menu there either.
        if (services.Chats?.Menus.OfThread(id) is { Count: > 0 } items) ChatMenuFlyout.Show(titleButton, items);
    }

    private void Rename()
    {
        if (!shell.HasThread || shell.Page is not null) return;
        renaming = true;
        box.Text = shell.Title;
        titleButton.Shown(false);
        merge.Shown(false);
        box.Shown(true);
        DispatcherQueue.TryEnqueue(() => { box.Focus(FocusState.Programmatic); box.SelectAll(); });
    }

    private void Key(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Escape) Stop();
        else if (e.Key == VirtualKey.Enter)
        {
            if (box.Text.Trim().Length == 0) { WindowsFiles.Beep(); return; }
            Save();
        }
        else return;
        e.Handled = true;
    }

    private void Save()
    {
        var (id, next) = (shell.ThreadId, box.Text.Trim());
        Stop();
        if (id is not null && next.Length > 0 && next != shell.Title) _ = services.Threads.RenameAsync(id, next);
    }

    private void Stop()
    {
        if (!renaming) return;
        renaming = false;
        box.Shown(false);
        titleButton.Shown(true);
        Show();
    }

    private async Task MergeAsync()
    {
        var to = services.Conversation.Head.ParentTitle;
        if (await Dialogs.AskAsync(XamlRoot, to is null ? Texts.Merge_AskSource : Texts.Merge_Ask.Fill(("parent", to)), Texts.Merge_Detail, Texts.Merge_Button)) await services.Conversation.Head.MergeAsync();
    }
}
