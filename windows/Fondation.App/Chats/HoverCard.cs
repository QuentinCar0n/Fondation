using Fondation.App.Chats;
using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;

namespace Fondation.App.ChatViews;

/// <summary>
/// The card beside a row the pointer rests on for 0.8 s (ThreadHoverCard): title, project, status, the last two
/// messages, the size of the changes. Its messages are asked for after 0.05 s.
/// </summary>
public sealed class HoverCard
{
    private static readonly TimeSpan Before = TimeSpan.FromMilliseconds(50), After = TimeSpan.FromMilliseconds(750);
    private readonly ChatsViewModel chats;
    private readonly DispatcherQueueTimer timer;
    private readonly Popup popup = new() { ShouldConstrainToRootBounds = false, IsHitTestVisible = false };
    private (FrameworkElement Row, string Id, ThreadFace Face)? at;
    private Task<IReadOnlyList<string>>? messages;

    public HoverCard(ChatsViewModel chats)
    {
        this.chats = chats;
        timer = DispatcherQueue.GetForCurrentThread().CreateTimer();
        timer.IsRepeating = false;
        timer.Tick += async (_, _) => await StepAsync();
    }

    public void Rest(FrameworkElement row, string id, ThreadFace face)
    {
        Close();
        at = (row, id, face);
        messages = null;
        timer.Interval = Before;
        timer.Start();
    }

    public void Leave(string id)
    {
        if (at?.Id == id) Close();
    }

    public void Close()
    {
        timer.Stop();
        at = null;
        popup.IsOpen = false;
    }

    private async Task StepAsync()
    {
        if (at is not { } now) return;
        if (messages is null)
        {
            messages = chats.PreviewAsync(now.Id);
            timer.Interval = After;
            timer.Start();
            return;
        }
        var words = Kit.Column(8);
        Show(now.Row, now.Id, now.Face, words);
        var lines = await messages;
        if (at?.Id != now.Id || lines.Count == 0) return;
        words.Children.Add(Kit.Rule());
        foreach (var l in lines) words.Children.Add(Kit.Text(l, 12, wrap: true).With(t => { t.MaxLines = 3; t.TextTrimming = TextTrimming.CharacterEllipsis; }));
    }

    private void Show(FrameworkElement row, string id, ThreadFace face, StackPanel words)
    {
        if (chats.List.Thread(id) is not { } t || row.XamlRoot is null) return;
        var branch = t.branch is { Length: > 0 } b ? Kit.Text("· " + b, 12, "FgMuted").With(x => x.MaxWidth = 90) : null;
        var changes = t.diffAdded + t.diffRemoved > 0 ? Kit.Row(10, Kit.Text($"+{t.diffAdded}", 11, "Done", mono: true), Kit.Text($"-{t.diffRemoved}", 11, "Removed", mono: true)) : null;
        var card = Kit.Box(Kit.Column(8,
            Kit.Text(t.title, 13, "TextStrong", FontWeights.SemiBold, wrap: true).With(x => { x.MaxLines = 2; x.TextTrimming = TextTrimming.CharacterEllipsis; }),
            Kit.Line(6, ("Auto", new ProjectBadge { ProjectName = face.ProjectName, HasProject = face.HasProject, Size = 14 }), ("Auto", Kit.Text(face.ProjectName, 12, "FgMuted").With(x => x.MaxWidth = 110)),
                ("*", branch ?? (UIElement)new Border()), ("Auto", new StatusLabel { Status = face.Status, Text = face.StatusText })),
            words,
            Kit.Line(10, ("*", changes ?? new StackPanel()), ("Auto", Kit.Text(Texts.Row_Updated.Fill(("age", ThreadStatuses.Age(t.updatedAtMs, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()))), 11, "FgMuted", mono: true)))),
            "Popover", "Hairline", 10, new Thickness(12)).With(x => x.Width = 300).Named(Texts.Row_Preview.Fill(("title", t.title)), "fd.sidebar.preview");
        Motion.Shadow(card, 40);
        popup.XamlRoot = row.XamlRoot;
        popup.Child = card;
        var place = row.TransformToVisual(null).TransformPoint(new(row.ActualWidth + 12, 0));
        popup.HorizontalOffset = place.X;
        popup.VerticalOffset = Math.Max(8, Math.Min(place.Y, row.XamlRoot.Size.Height - 220));
        popup.RequestedTheme = row.ActualTheme;
        popup.IsOpen = true;
    }
}
