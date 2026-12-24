using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Surfaces;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Fondation.App.Shell;

/// <summary>
/// "Open a surface" (PanelSurfaceLauncher): one row for each surface with its key. The arrows, Enter and the letter of a
/// surface open one; one that cannot be opened now says why.
/// </summary>
internal sealed partial class SurfaceLauncher : GroupView
{
    private readonly AppServices services;
    private readonly StackPanel list = Kit.Column(2);
    private readonly Dictionary<string, SoftButton> rows = [];
    private List<(SurfaceSpec Surface, string? Reason)> shown = [];
    private string? highlight;

    public SurfaceLauncher(AppServices services)
    {
        this.services = services;
        IsTabStop = false;
        this.Named(Texts.Panel_Surface, "fd.panel.launcher");
        var title = Kit.Text(Texts.Panel_Surface, 13, "Fg", FontWeights.Medium).Heading(2).With(t => t.HorizontalAlignment = HorizontalAlignment.Center);
        Content = new ScrollViewer
        {
            VerticalContentAlignment = VerticalAlignment.Center, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, IsTabStop = false,
            // A scroll viewer misplaces a content with a width of its own: a grid fills it.
            Content = new Grid { Children = { Kit.Column(12, title, list).With(c => { c.MaxWidth = 368; c.Padding = new Thickness(24); c.VerticalAlignment = VerticalAlignment.Center; }) } },
        };
        PreviewKeyDown += Pressed;
        void Pref(string key) => services.Post(Draw);
        this.While(() =>
        {
            if (services.Offer is { } offer)
            {
                offer.Changed += Draw;
                _ = offer.ReadAsync();
            }
            services.Prefs.Changed += Pref;
            services.Keys.Changed += Later;
            Draw();
            TakeFocus();
        }, () =>
        {
            if (services.Offer is { } offer) offer.Changed -= Draw;
            services.Prefs.Changed -= Pref;
            services.Keys.Changed -= Later;
        });
    }

    private void Later() => services.Post(Draw);

    private IEnumerable<string> Available => shown.Where(s => s.Reason is null).Select(s => s.Surface.Id);

    /// <summary>One tick later: the view that was closed may still hold the keyboard.</summary>
    public void TakeFocus() => DispatcherQueue.TryEnqueue(() => { if (highlight is { } id && rows.TryGetValue(id, out var row)) row.Focus(FocusState.Programmatic); });

    private void Draw()
    {
        var next = services.Offered().Select(s => (s, services.Offer?.Reason(s.Id))).ToList();
        if (list.Children.Count > 0 && next.SequenceEqual(shown)) return;
        var focused = rows.Values.Any(r => r.FocusState != FocusState.Unfocused);
        shown = next;
        if (highlight is null || !Available.Contains(highlight)) highlight = Available.FirstOrDefault();
        rows.Clear();
        list.Children.Clear();
        foreach (var (s, reason) in shown) list.Children.Add(rows[s.Id] = Row(s, reason));
        Light();
        if (focused) TakeFocus();
    }

    private SoftButton Row(SurfaceSpec s, string? reason)
    {
        var key = services.SurfaceKey(s);
        var line = Kit.Line(10, ("Auto", Kit.Icon(s.Icon, 16)), ("*", Kit.Text(s.Title, 13, "Fg")), ("Auto", Kit.Text(key, 12, "FgMuted").Digits().With(t => t.Opacity = 0.8)));
        line.Padding = new Thickness(10, 0, 10, 0);
        var row = SoftButton.OfRow(line, () => Open(s.Id), 32, 7).Named(s.Title, "fd.panel.launcher." + s.Id);
        // Not disabled for good: its reason must reach the pointer and the screen reader.
        row.Opacity = reason is null ? 1 : 0.5;
        row.IsTabStop = reason is null;
        row.Tip(reason ?? $"{s.Title} ({key})");
        if (reason is null) row.PointerEntered += (_, _) => { highlight = s.Id; Light(); };
        else row.HoverFill = Tokens.Clear;
        AutomationProperties.SetHelpText(row, reason ?? Texts.Panel_LauncherHint.Fill(("shortcut", key), ("letter", s.Letter)));
        row.GotFocus += (_, _) => { if (reason is null && highlight != s.Id) { highlight = s.Id; Light(); } };
        return row;
    }

    private void Light()
    {
        foreach (var (id, row) in rows) row.Chosen(id == highlight).Background = id == highlight ? Tokens.Brush("Fg", 0.07) : Tokens.Clear;
    }

    private void Open(string id)
    {
        if (Available.Contains(id)) services.Shell.Panel = services.Shell.Panel.OpenTab(id);
    }

    private void Pressed(object sender, KeyRoutedEventArgs e)
    {
        static bool Down(VirtualKey key) => ChatViews.RowSurface.Down(key);
        if (Down(VirtualKey.Control) || Down(VirtualKey.Menu) || Down(VirtualKey.Shift)) return;
        var open = Available.ToList();
        if (open.Count == 0) return;
        switch (e.Key)
        {
            case VirtualKey.Down or VirtualKey.Up:
                var step = e.Key == VirtualKey.Down ? 1 : -1;
                var at = highlight is { } h && open.IndexOf(h) is >= 0 and var i ? i : step > 0 ? -1 : open.Count;
                highlight = open[(at + step + open.Count) % open.Count];
                Light();
                rows[highlight].Focus(FocusState.Keyboard);
                break;
            case VirtualKey.Enter when highlight is not null: Open(highlight); break;
            case >= VirtualKey.A and <= VirtualKey.Z when shown.Find(s => s.Reason is null && char.ToUpperInvariant(s.Surface.Letter) == (char)e.Key).Surface is { } s: Open(s.Id); break;
            default: return;
        }
        e.Handled = true;
    }
}
