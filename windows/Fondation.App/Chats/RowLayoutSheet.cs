using Fondation.App.Chats;
using Fondation.App.Composer;
using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;
using Windows.ApplicationModel.DataTransfer;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.ChatViews;

/// <summary>"Sidebar thread rows": what each card shows, and where, with a preview (SidebarRowLayoutSheet).</summary>
internal sealed partial class RowLayoutSheet : UserControl
{
    private const string NewSpacer = "spacer-new", DragFormat = "row-item", LayoutKey = "pref.appearance.sidebarRowLayout";
    private static readonly string[] Lines = ["top", "middle", "bottom", "hidden"];
    private static readonly (string Title, string Project, string Branch, string PullRequest, int Issues, int Subagents, string Status)[] Samples =
    [
        (Texts.Layout_Sample1, "fondation", "fix/login-flake", "#18630", 1, 0, "35m"),
        (Texts.Layout_Sample2, "website", "feat/search", "", 0, 2, Texts.Layout_SampleWorking),
        (Texts.Layout_Sample3, "fondation", "voice-models", "#18660", 3, 0, Texts.Layout_SampleNeeds),
    ];
    private readonly ListContext context;
    private readonly List<SidebarRowItem> items = Rust.SidebarRowItems();
    private readonly StackPanel cards = Kit.Column(2).With(c => { c.Padding = new Thickness(6); c.HorizontalAlignment = HorizontalAlignment.Left; c.Width = 256; });
    private readonly Dictionary<string, WrapRow> lines = [];
    private readonly Dictionary<string, SoftButton> chips = [];
    private readonly SoftButton reset;
    private readonly Grid heights = new() { ColumnSpacing = 8, ColumnDefinitions = { new(), new() } };
    private SidebarRowLayout layout;
    private bool several;
    private int sample;

    public RowLayoutSheet(ListContext context, Action close)
    {
        this.context = context;
        IsTabStop = false;
        layout = Rust.SidebarRowLayout(context.Services.Prefs.Text(LayoutKey));
        static TextBlock Label(string words) => Kit.Text(words, 12, "SettingsMuted", FontWeights.Medium);
        var machines = new Segmented([("one", Texts.Layout_One), ("several", Texts.Layout_Several)], "one", v => { several = v == "several"; DrawPreview(); }, Texts.Layout_Preview).Id("fd.rowLayout.machines").With(s => s.Width = 350);
        var top = Kit.Line(8, ("*", Label(Texts.Layout_Preview)), ("Auto", machines), ("Auto", DialogCard.Button(Texts.Layout_Randomize, () => { sample = (sample + 1) % Samples.Length; DrawPreview(); }).Id("fd.rowLayout.randomize")));
        var width = Fields.Slider(256, 208, 560, v => cards.Width = v, Texts.Layout_Width).Id("fd.rowLayout.width");
        var preview = Kit.Box(Kit.Column(8, cards.Named(Texts.Layout_Preview, "fd.rowLayout.preview"), Kit.Row(8, Kit.Text(Texts.Layout_Width, 12, "SettingsMuted"), width)), "SettingsField", "SettingsFieldBorder", 8, new Thickness(10));
        var rows = Kit.Column(8);
        foreach (var line in Lines) rows.Children.Add(Row(line));
        reset = DialogCard.Button(Texts.Layout_Reset, () => Change(Rust.SidebarRowLayout(""))).With(r => r.HorizontalAlignment = HorizontalAlignment.Left).Id("fd.rowLayout.reset");
        var middle = new ScrollViewer
        {
            HorizontalScrollMode = ScrollMode.Disabled, Margin = new Thickness(0, 0, -14, 0), Padding = new Thickness(0, 0, 14, 0),
            Content = Kit.Column(14, top, preview, Kit.Line(8, ("*", Label(Texts.Layout_Drag)), ("Auto", Spacer())), rows, Kit.Text(Texts.Layout_Status, 12, "SettingsMuted", wrap: true), Kit.Column(6, Label(Texts.Layout_Height), heights)),
        };
        // In a low window the middle scrolls: the title and the buttons stay.
        void Fit() => middle.MaxHeight = Math.Max(160, XamlRoot.Size.Height - 210);
        void Resized(XamlRoot root, XamlRootChangedEventArgs e) => Fit();
        this.While(() => { Fit(); XamlRoot.Changed += Resized; }, () => { if (XamlRoot is { } root) root.Changed -= Resized; });
        var card = DialogCard.Of(Texts.Layout_Title, Texts.Layout_Subtitle, "fd.rowLayout", middle,
            DialogCard.Foot(reset, DialogCard.Button(Texts.Layout_Done, () => { Save(); close(); }, true).Id("fd.rowLayout.done")));
        card.Width = 680;
        ((StackPanel)card.Child).Spacing = 14;
        Content = card;
        Draw();
    }

    private void Save()
    {
        var text = Rust.SidebarRowLayoutJson(layout);
        if (text.Length == 0) context.Services.Prefs.Reset(LayoutKey); else context.Services.Prefs.Set(LayoutKey, text);
        context.List.Refresh();
    }

    private void Change(SidebarRowLayout next)
    {
        layout = next;
        Draw();
    }

    private List<string> TokensOf(string line) => line switch { "top" => layout.top, "middle" => layout.middle, "bottom" => layout.bottom, _ => layout.hidden };

    private static string NameOf(string line) => line switch { "top" => Texts.Layout_Top, "middle" => Texts.Layout_Middle, "bottom" => Texts.Layout_Bottom, _ => Texts.Layout_Hidden };

    private SidebarRowItem Item(string id) => items.Find(i => i.id == id) ?? items[^1];

    /// <summary>A spacer has no name of its own: its place among those of the line.</summary>
    private List<(string Key, string Token)> Keys(string line)
    {
        var spacers = 0;
        return [.. TokensOf(line).Select(t => (t == "spacer" ? $"spacer-{line}-{spacers++}" : t.Split(':')[0], t))];
    }

    private void Draw()
    {
        DrawPreview();
        chips.Clear();
        foreach (var line in Lines)
        {
            var row = lines[line];
            row.Children.Clear();
            var keys = Keys(line);
            for (var i = 0; i < keys.Count; i++) row.Children.Add(chips[keys[i].Key] = Chip(keys[i].Key, keys[i].Token, line, i, keys.Count));
            if (line == "hidden" && keys.Count == 0) row.Children.Add(Kit.Text(Texts.Layout_DropHere, 11, "SettingsMuted").Pad(4, 5, 0, 0));
        }
        reset.IsEnabled = Rust.SidebarRowLayoutJson(layout).Length > 0;
        heights.Children.Clear();
        foreach (var (same, title) in new[] { (false, Texts.Layout_Fit), (true, Texts.Layout_Same) })
        {
            var on = layout.keep.Count > 0 == same;
            var b = new SoftButton
            {
                MinHeight = 38, CornerRadius = new CornerRadius(8), Padding = new Thickness(10), HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left,
                Content = Kit.Row(8, Circle(on), Kit.Text(title, 13, "SettingsStrong")),
            }.Colors(null, "Fg04", on ? "AccentBorder" : "SettingsFieldBorder").Does(() => Change(layout with { keep = same ? ["middle", "bottom"] : [] })).Named(title, "fd.rowLayout.height." + (same ? "same" : "fit")).State(on ? "selected" : "");
            Grid.SetColumn(b, same ? 1 : 0);
            heights.Children.Add(b);
        }
    }

    private static Grid Circle(bool on)
    {
        var grid = new Grid { VerticalAlignment = VerticalAlignment.Center, Children = { new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 13, Height = 13, StrokeThickness = 1.2, Stroke = Tokens.Brush("SettingsStrong") } } };
        if (on) grid.Children.Add(new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 7, Height = 7, Fill = Tokens.Brush("SettingsStrong") });
        return grid;
    }

    private void DrawPreview()
    {
        cards.Children.Clear();
        for (var i = 0; i < Samples.Length; i++)
        {
            var s = Samples[(sample + i) % Samples.Length];
            List<string> present = ["branch", "agents"];
            if (several) present.Add("environment");
            if (s.PullRequest.Length > 0) present.Add("pullRequest");
            if (s.Issues > 0) present.Add("issues");
            if (s.Subagents > 0) present.Add("subagents");
            var text = string.Join('\n', Rust.SidebarRowLines(layout, present).Select(l => $"{l.line} {string.Join(' ', l.tokens)}"));
            cards.Children.Add(new Border
            {
                CornerRadius = new CornerRadius(8), Padding = new Thickness(10, 6, 10, 6), Background = i == 0 ? Tokens.Brush("AccentSoft") : null,
                Child = RowLines.Of(text, new RowFacts(s.Project, true, several ? Texts.Layout_SampleMachine : "", s.Branch, s.Subagents, s.PullRequest, s.Issues), (id, form) => id switch
                {
                    "title" => new FadingText(s.Title, 13, "TextStrong", FontWeights.Medium, form == "wrap" ? 2 : 1),
                    "agents" => ProviderMark.Logo(ProviderBrand.Claude, "Claude", 12),
                    _ => Kit.Text(s.Status, 12, "TextMuted"),
                }),
            });
        }
    }

    // The lines

    private Grid Row(string line)
    {
        var row = lines[line] = new WrapRow(6);
        var place = Kit.Box(row, "SettingsField", "SettingsFieldBorder", 8, new Thickness(4)).With(b => { b.MinHeight = 34; b.AllowDrop = true; }).Named(NameOf(line), "fd.rowLayout." + line);
        place.DragOver += (_, e) =>
        {
            if (!e.DataView.Properties.ContainsKey(DragFormat)) return;
            e.AcceptedOperation = DataPackageOperation.Move;
            e.DragUIOverride.IsCaptionVisible = false;
            e.Handled = true;
        };
        place.Drop += (_, e) =>
        {
            if (!e.DataView.Properties.TryGetValue(DragFormat, out var dropped) || dropped is not string key) return;
            e.Handled = true;
            // Dropped on its own line it goes to its end, and is said to be back.
            if (Keys(line).Any(k => k.Key == key)) context.Services.Reader.Say(Texts.Layout_PutBack.Fill(("name", Item(key.Split('-')[0]).label)));
            Change(Rust.MoveSidebarRowItem(layout, key, line, null));
        };
        return Kit.Line(8, ("56", Kit.Text(NameOf(line), 12, "SettingsMuted", FontWeights.Medium)), ("*", place));
    }

    private void Drags(SoftButton chip, string key, string name)
    {
        chip.CanDrag = true;
        chip.DragStarting += (_, e) =>
        {
            e.Data.Properties[DragFormat] = key;
            e.Data.RequestedOperation = DataPackageOperation.Move;
            context.Services.Reader.Say(Texts.Layout_PickedUp.Fill(("name", name)));
        };
    }

    private SoftButton Spacer()
    {
        var b = new SoftButton { MinHeight = 22, Padding = new Thickness(6, 0, 6, 0), Content = Kit.Row(4, Kit.Icon(AppIcon.Add, 10, "SettingsMuted"), Kit.Text(Texts.Layout_Spacer, 12, "SettingsMuted", FontWeights.Medium)) }.Colors(null, "Fg06").Named(Texts.Layout_AddSpacer, "fd.rowLayout.spacer");
        b.Click += (_, _) => ChatMenuFlyout.Show(b, [.. Lines[..3].Select(l => new ChatMenuItem(Texts.Layout_AddTo.Fill(("line", NameOf(l))), "", () => Change(Rust.MoveSidebarRowItem(layout, NewSpacer, l, null))))]);
        Drags(b, NewSpacer, Texts.Layout_Spacer);
        return b;
    }

    private SoftButton Chip(string key, string token, string line, int at, int count)
    {
        var parts = token.Split(':');
        var item = Item(parts[0]);
        var form = parts.Length > 1 ? item.forms.Find(f => f.id == parts[1]) : null;
        void Move(string to, uint? index)
        {
            Change(Rust.MoveSidebarRowItem(layout, key, to, index));
            // The keyboard stays on what moved.
            if (chips.GetValueOrDefault(key) is { } moved) DispatcherQueue.TryEnqueue(() => moved.Focus(FocusState.Keyboard));
        }
        List<ChatMenuItem> menu = [];
        if (item.forms.Count > 0)
        {
            menu.Add(new ChatMenuItem(Texts.Layout_ShowAs.Fill(("name", item.label)), "", null) { Disabled = true });
            menu.AddRange(item.forms.Select(f => new ChatMenuItem(f.label, "", () => Change(Rust.SetSidebarRowForm(layout, item.id, f.id))) { Checked = f == form }));
        }
        var first = menu.Count > 0;
        foreach (var l in Lines[..3])
        {
            if (l == line) continue;
            menu.Add(new ChatMenuItem(Texts.Layout_MoveTo.Fill(("line", NameOf(l))), "", () => Move(l, null)) { SeparatorBefore = first });
            first = false;
        }
        var hidden = line == "hidden";
        var stays = item.id == "title";
        if (!hidden && !stays) menu.Add(new ChatMenuItem(item.id == "spacer" ? Texts.Layout_Remove : Texts.Layout_Hide, "", () => Move("hidden", null)));
        if (!hidden && at > 0) menu.Add(new ChatMenuItem(Texts.Layout_Left, "", () => Move(line, (uint)(at - 1))));
        if (!hidden && at < count - 1) menu.Add(new ChatMenuItem(Texts.Layout_Right, "", () => Move(line, (uint)(at + 1))));
        var chip = new SoftButton
        {
            MinHeight = 24, Height = 24, CornerRadius = new CornerRadius(6), Padding = new Thickness(8, 0, 8, 0),
            Content = Kit.Row(4, Kit.Text(item.label, 12, "SettingsStrong", FontWeights.Medium), form is null ? null : Kit.Text(form.label, 11, "SettingsMuted")),
        }.Colors("SettingsKbd", "Fg06").Named(Texts.Layout_Move.Fill(("name", item.label)), "fd.rowLayout.item." + key);
        AutomationProperties.SetHelpText(chip, Texts.Layout_Keys);
        chip.Click += (_, _) => ChatMenuFlyout.Show(chip, menu);
        chip.PreviewKeyDown += (_, e) =>
        {
            if (e.Key is not (VirtualKey.Left or VirtualKey.Right or VirtualKey.Up or VirtualKey.Down)) return;
            e.Handled = true;
            var here = Array.IndexOf(Lines, line);
            if (e.Key == VirtualKey.Left && at > 0) Move(line, (uint)(at - 1));
            if (e.Key == VirtualKey.Right && at < count - 1) Move(line, (uint)(at + 1));
            if (e.Key == VirtualKey.Up && here > 0) Move(Lines[here - 1], null);
            if (e.Key == VirtualKey.Down && here < Lines.Length - 1 && !(Lines[here + 1] == "hidden" && item.id is "title" or "spacer")) Move(Lines[here + 1], null);
        };
        Drags(chip, key, item.label);
        return chip;
    }
}
