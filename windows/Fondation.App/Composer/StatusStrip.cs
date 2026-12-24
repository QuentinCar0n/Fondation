using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;

namespace Fondation.App.Composer;

/// <summary>
/// One line on the state of the thread, over the composer: "Needs your OK · git push", "Failed · Provider error"
/// (ThreadStatusStrip). What it says and when is the core's; the page keeps quiet what a card already shows.
/// </summary>
internal sealed partial class StatusStrip : UserControl
{
    private readonly AppServices services;
    private ThreadStatusLine? drawn;
    private string said = "";

    public StatusStrip(AppServices services)
    {
        this.services = services;
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Center;
        this.Shown(false);
        var page = services.Conversation.Page;
        void Link(Core.CoreEvent e) { if (e is Core.CoreEvent.ConnectionChanged) services.Post(Draw); }
        this.While(() => { page.Updated += Draw; services.Conversation.Changed += Draw; services.Core.Event += Link; Draw(); },
            () => { page.Updated -= Draw; services.Conversation.Changed -= Draw; services.Core.Event -= Link; });
    }

    private void Draw()
    {
        var c = services.Conversation;
        var id = services.Shell.ThreadId;
        var status = id is not null && c.Page.ThreadId == id ? c.Page.Model.Status(false, c.Away) : null;
        // Said once for each state, never at each tick of a timer.
        var words = status?.line is { } line ? $"{id} {line.announcement}" : "";
        if (words != said)
        {
            if (words.Length > 0 && said.StartsWith(id + " ", StringComparison.Ordinal)) services.Reader.Say(status!.line!.announcement);
            said = words;
        }
        var strip = status?.strip;
        if (strip == drawn) return;
        var arrives = drawn is null;
        drawn = strip;
        this.Shown(strip is not null);
        Content = strip is null ? null : Capsule(strip);
        if (strip is not null && arrives) Motion.FadeIn(this);
    }

    private Border Capsule(ThreadStatusLine line)
    {
        var failed = line.kind == ThreadStatusKind.Failed;
        var fixedLine = line.kind == ThreadStatusKind.ReadOnly;
        FrameworkElement mark = line.kind switch
        {
            ThreadStatusKind.Working => Dot(6, "FgMuted"), ThreadStatusKind.Failed => Kit.Icon(AppIcon.Warning, 11, "Removed"), ThreadStatusKind.ReadOnly => Kit.Icon(AppIcon.Lock, 11), _ => Dot(7, "Amber"),
        };
        var words = Kit.Row(0, Kit.Text(line.title, 12, line.needsYou ? "Amber" : failed ? "Removed" : "Fg", FontWeights.SemiBold),
            line.detail is { Length: > 0 } detail ? Kit.Text(" · " + detail, 12, "Fg").With(t => { t.Opacity = 0.75; t.MaxWidth = 420; }) : null);
        var jump = new SoftButton { MinHeight = 32, Padding = new Thickness(0), HoverFill = Tokens.Clear, Content = Kit.Row(6, mark, words), IsHitTestVisible = !fixedLine, IsTabStop = !fixedLine }.Does(services.Conversation.Page.GoToEnd).Named(line.announcement, "fd.thread.statusLine");
        if (!fixedLine) AutomationProperties.SetHelpText(jump, Texts.Strip_Hint);
        var retry = failed && Failure() is { } again ? SoftButton.Ghost(Texts.Strip_Retry, text: "Accent").Does(() => _ = services.Conversation.RetryAsync(again)).Id("fd.thread.statusLine.retry") : null;
        return new Border
        {
            Height = 32, CornerRadius = new CornerRadius(16), Padding = new Thickness(12, 0, 12, 0), Background = Tokens.Fixed(Tokens.Dark ? 0x262626u : 0xF5F5F5u), BorderBrush = Tokens.Brush("Fg", Tokens.Dark ? 0.14 : 0.1), BorderThickness = new Thickness(0.5),
            Child = Kit.Row(8, jump, retry),
        };
    }

    private static Ellipse Dot(double size, string ink) => new() { Width = size, Height = size, Fill = Tokens.Brush(ink), VerticalAlignment = VerticalAlignment.Center };

    /// <summary>What the last failure of the page can try again.</summary>
    private TimelineRetry? Failure() => services.Conversation.Page.Rows.Reverse().Select(r => r.Item?.Card).OfType<TimelineCard.Failure>().FirstOrDefault()?.failure.retry;
}
