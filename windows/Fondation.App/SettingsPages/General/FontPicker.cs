using Fondation.App.Controls;
using Fondation.App.Platform;
using Fondation.App.Shell;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;

namespace Fondation.App.SettingsPages;

/// <summary>A font with one width for all letters, or the usual one (FontFamilyPicker).</summary>
public sealed partial class FontPicker : UserControl
{
    internal FontPicker(AppServices services, Rows rows, string key, string usual, string label)
    {
        IsTabStop = false;
        var family = rows.Text(key);
        Content = Rows.Live(family, (now, _) =>
        {
            var shown = now.Length == 0 ? usual : now;
            var button = Rows.Wide(Fields.Dropdown(Kit.Text(shown, 14, "SettingsStrong"), $"{label}, {shown}"), 180).With(b => b.MaxWidth = 180).Id("fd.settings.font." + key.Split('.')[^1]);
            ((SoftButton)button).Click += async (_, _) =>
            {
                var fonts = await Task.Run(() => InstalledFonts.List);
                Open(button, fonts, now, usual, name =>
                {
                    if (name.Length > 0 && !fonts.Any(f => f.Name == name && f.Fixed))
                    {
                        services.Toasts.Show(ToastKind.Warning, name, Texts.Look_FixedWidth);
                        return;
                    }
                    // From outside of the row: it is drawn again with its new name.
                    family.Set(name);
                });
            };
            return button;
        });
    }

    private static void Open(FrameworkElement at, IReadOnlyList<(string Name, bool Fixed)> fonts, string now, string usual, Action<string> choose)
    {
        var flyout = new Flyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
        var list = new ListView { Height = 240, SelectionMode = ListViewSelectionMode.None, IsItemClickEnabled = true };
        var none = Kit.Text(Texts.Look_NoFonts, 12, "SettingsMuted").Pad(8, 8, 8, 8);
        var search = Fields.Text("", Texts.Look_SearchFonts, double.NaN).Id("fd.settings.font.search");
        void Fill()
        {
            list.Items.Clear();
            Entry(usual, "", now.Length == 0);
            var found = fonts.Where(f => f.Fixed && f.Name.Contains(search.Text.Trim(), StringComparison.CurrentCultureIgnoreCase)).ToList();
            foreach (var f in found) Entry(f.Name, f.Name, f.Name == now);
            none.Shown(found.Count == 0);
        }
        void Entry(string title, string value, bool on) => list.Items.Add(new ListViewItem
        {
            MinHeight = 26, Padding = new Thickness(8, 0, 8, 0), Tag = value, HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Content = Kit.Line(6, ("*", Kit.Text(title, 13, "SettingsStrong")), ("Auto", on ? Kit.Icon(AppIcon.Check, 12, "SettingsStrong") : null)),
        }.Named(title));
        void Take(string value) { flyout.Hide(); choose(value); }
        list.ItemClick += (_, e) =>
        {
            // The item gives its content; its place gives the value.
            var i = list.Items.Cast<ListViewItem>().First(x => ReferenceEquals(x.Content, e.ClickedItem) || ReferenceEquals(x, e.ClickedItem));
            Take((string)i.Tag);
        };
        search.TextChanged += (_, _) => Fill();
        search.KeyDown += (_, e) =>
        {
            // A name that is no font does nothing; one whose letters have several widths is refused with a word.
            if (e.Key != Windows.System.VirtualKey.Enter || fonts.FirstOrDefault(f => f.Name.Equals(search.Text.Trim(), StringComparison.CurrentCultureIgnoreCase)).Name is not { } name) return;
            e.Handled = true;
            Take(name);
        };
        Fill();
        flyout.Content = Kit.Column(6, search, none, list).With(c => c.Width = 240);
        flyout.ShowAt(at);
    }
}
