using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;

namespace Fondation.App.ChatViews;

/// <summary>"From Studio" after the title of a thread that an agent of a linked machine started; in the advanced interface (ThreadLinkBadge).</summary>
internal sealed partial class OriginBadge : UserControl
{
    public OriginBadge(AppServices services)
    {
        IsTabStop = false;
        VerticalAlignment = VerticalAlignment.Center;
        void Draw()
        {
            var origin = Rust.IsAdvancedMode(services.Prefs.State) ? Rust.ThreadOriginLabel(services.Facts.Thread(services.Shell.ThreadId)?.linkOrigin) : null;
            this.Shown(origin is not null);
            if (origin is null) { Content = null; return; }
            var words = Texts.Origin_From.Fill(("origin", origin));
            Content = new Border { Height = 18, CornerRadius = new CornerRadius(4), Padding = new Thickness(6, 0, 6, 0), Background = Tokens.Brush("Working", 0.12), Child = Kit.Text(words, 11, "Working", FontWeights.Medium) };
            this.Tip(Texts.Origin_Tip.Fill(("origin", origin))).Named(words, "fd.thread.origin");
        }
        void Shell(object? _, System.ComponentModel.PropertyChangedEventArgs e) { if (e.PropertyName == nameof(services.Shell.ThreadId)) Draw(); }
        void Pref(string key) { if (key == SettingsNavViewModel.ModeKey) services.Post(Draw); }
        this.While(() => { services.Facts.Changed += Draw; services.Shell.PropertyChanged += Shell; services.Prefs.Changed += Pref; Draw(); },
            () => { services.Facts.Changed -= Draw; services.Shell.PropertyChanged -= Shell; services.Prefs.Changed -= Pref; });
        Draw();
    }
}

/// <summary>The account a thread runs on, when its provider has several or when it was deleted (ThreadAccountChip).</summary>
internal sealed partial class AccountChip : UserControl
{
    public AccountChip(ProviderBook book, string instanceId, string label)
    {
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Right;
        var dot = new Ellipse { Width = 6, Height = 6, VerticalAlignment = VerticalAlignment.Center, Fill = book.Account(instanceId)?.color is { } hex && Rust.ProviderColor(hex) is { } rgb ? Tokens.Fixed(rgb & 0xFFFFFF) : Tokens.Brush("FgMuted") };
        Content = new Border { Height = 20, CornerRadius = new CornerRadius(10), Padding = new Thickness(8, 0, 8, 0), BorderBrush = Tokens.Brush("Fg", 0.12), BorderThickness = new Thickness(1), Child = Kit.Row(4, dot, Kit.Text(label, 11, "FgMuted", FontWeights.Medium)) };
        this.Tip(Texts.Account_Tip.Fill(("label", label))).Named(Texts.Account_Label.Fill(("label", label)), "fd.thread.account");
    }
}
