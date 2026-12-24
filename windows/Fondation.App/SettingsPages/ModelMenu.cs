using Fondation.App.Composer;
using Fondation.App.Controls;
using Fondation.App.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using uniffi.fondation_client_core;

namespace Fondation.App.SettingsPages;

/// <summary>
/// A model of a provider: "instance/model", "instance" for its usual one. The choices before the providers
/// ("None", "Same as the thread", "Off") are given with their value.
/// </summary>
internal static class ModelMenu
{
    public static Border Make(AppServices services, Source<string> source, string label, IReadOnlyList<(string Value, string Title)>? first = null, Func<ProviderInfo, bool>? only = null, double width = 0)
    {
        first ??= [];
        var book = services.Providers;
        // The names of the models come after the page: the whole field is drawn again then.
        var count = 0;
        var seen = new Source<(string Value, int Lists)>(() => (source.Get(), count), v => source.Set(v.Value), (e, act) =>
        {
            source.Follow(e, act);
            void Told() { count++; act(); }
            e.While(() => book.Changed += Told, () => book.Changed -= Told);
        });
        return Rows.Live(seen, (now, _) =>
        {
            var value = now.Value;
            var fixedOne = first.FirstOrDefault(f => f.Value == value).Title;
            var title = fixedOne ?? NameOf(book, value);
            var face = Kit.Row(6, fixedOne is null ? new ProviderMark(book, value.Split('/')[0], 16) : null, Kit.Text(title, 14, "SettingsStrong").With(t => t.MaxWidth = 260));
            var button = (SoftButton)Rows.Wide(Fields.Dropdown(face, $"{label}, {title}"), width);
            button.Click += (_, _) =>
            {
                var menu = new MenuFlyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
                void Item(string text, string v)
                {
                    var i = new ToggleMenuFlyoutItem { Text = text, IsChecked = v == value };
                    i.Click += (_, _) => source.Set(v);
                    menu.Items.Add(i);
                }
                foreach (var f in first) Item(f.Title, f.Value);
                foreach (var p in book.List.Where(p => only?.Invoke(p) ?? true))
                {
                    if (menu.Items.Count > 0) menu.Items.Add(new MenuFlyoutSeparator());
                    menu.Items.Add(new MenuFlyoutItem { Text = p.label, IsEnabled = false });
                    foreach (var m in p.models) Item(p.available ? m.label : Texts.Defaults_Unavailable.Fill(("model", m.label)), $"{p.instanceId}/{m.id}");
                    if (p.models.Count == 0) Item(p.label, p.instanceId);
                }
                if (menu.Items.Count == 0) menu.Items.Add(new MenuFlyoutItem { Text = Texts.Setting_NoModels, IsEnabled = false });
                menu.ShowAt(button);
            };
            return button;
        });
    }

    internal static string NameOf(ProviderBook book, string selection)
    {
        var cut = selection.IndexOf('/');
        var instance = cut < 0 ? selection : selection[..cut];
        var p = book.Of(instance);
        if (cut >= 0) return p?.models.Find(m => m.id == selection[(cut + 1)..])?.label ?? selection[(cut + 1)..];
        return p is null ? Texts.Defaults_Unknown.Fill(("id", instance)) : p.models.Find(m => m.id == p.defaultModel)?.label ?? p.label;
    }
}
