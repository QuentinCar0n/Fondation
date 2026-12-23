using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.ChatViews;

/// <summary>The project whose icon is chosen: the argument of the overlay <c>ChatDialogs.ProjectIcon</c>.</summary>
public sealed record ProjectIconRequest(string ProjectId, string Name);

/// <summary>"Choose project icon": an icon, an emoji or one or two letters, and a color (ProjectIconPickerSheet).</summary>
internal sealed partial class ProjectIconSheet : UserControl
{
    private const double Cell = 34, Gap = 5.6;
    private readonly ProjectIconRequest project;
    private readonly ContentPresenter glyph = new() { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    private readonly ContentPresenter tabs = new() { Height = 256, HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Top };
    private readonly TextBlock caption = Kit.Text("", 12, "SettingsMuted");
    private readonly List<(string Value, Ellipse Ring, SoftButton Button)> colors = [];
    private readonly Dictionary<string, SoftButton> cells = [];

    /// <summary>The ink of every icon of the grid: a new color draws nothing again.</summary>
    private readonly SolidColorBrush ink = new();
    private readonly SoftButton save;
    private readonly StackPanel colorRow;
    private string tab = "icons", color = "gray", query = "", pasted = "", letters;
    private string? icon, emoji;

    public ProjectIconSheet(ProjectIconRequest project, ProjectIcons icons, Action close)
    {
        this.project = project;
        IsTabStop = false;
        letters = Rust.Monogram(project.Name);
        switch (Rust.ProjectIconChoice(icons.ChoiceOf(project.Name)))
        {
            case ProjectIconChoice.Lucide l: (icon, color) = (l.name, l.color); break;
            case ProjectIconChoice.Emoji e: (tab, emoji) = ("emoji", e.emoji); break;
            case ProjectIconChoice.Monogram m: (tab, letters, color) = ("monogram", m.letters, m.color); break;
        }
        save = DialogCard.Button(Texts.Icon_Save, () =>
        {
            if (Draft() is not { } d) return;
            icons.Choose(project.ProjectId, project.Name, Rust.ProjectIconChoiceText(d));
            close();
        }, true).Id("fd.projectIcon.save");
        var tile = Kit.Box(glyph, "Canvas", "CardBorder", 10).With(b => b.Width = b.Height = 44);
        var preview = Kit.Box(Kit.Line(12, ("Auto", tile), ("*", Kit.Column(1, Kit.Text(project.Name, 13, "Fg", FontWeights.Medium), caption).With(c => c.VerticalAlignment = VerticalAlignment.Center))), "CardBg", radius: 12, padding: new Thickness(12));
        colorRow = Kit.Row(8, Kit.Text(Texts.Icon_Color, 12, "SettingsMuted", FontWeights.Medium), Kit.Row(2, [.. Rust.ProjectIconColors().Select(Dot)]).Named(Texts.Icon_ColorLabel));
        var card = DialogCard.Of(Texts.Icon_Title, Texts.Icon_Subtitle, "fd.projectIcon", preview,
            new Segmented([("icons", Texts.Icon_Icons), ("emoji", Texts.Icon_Emoji), ("monogram", Texts.Icon_Monogram)], tab, t => { tab = t; ShowTab(); }, Texts.Icon_Type).Id("fd.projectIcon.type"),
            colorRow, tabs, DialogCard.Foot(null, DialogCard.Button(Texts.Setting_Cancel, close), save));
        card.Width = 512;
        Content = card;
        ShowTab();
    }

    private ProjectIconChoice? Draft()
    {
        if (tab == "icons") return icon is null ? null : new ProjectIconChoice.Lucide(icon, color);
        if (tab == "monogram") return Rust.ProjectIconLetters(letters) is { } l ? new ProjectIconChoice.Monogram(l, color) : null;
        var typed = pasted.Trim().Length > 0 ? Rust.ProjectIconEmoji(pasted) : emoji;
        return typed is null ? null : new ProjectIconChoice.Emoji(typed);
    }

    private UIElement Dot(ProjectIconColor c)
    {
        var ring = new Ellipse { Width = 22, Height = 22, StrokeThickness = 2, Stroke = Tokens.Brush("SettingsStrong") };
        var face = new Grid { Children = { ring, new Ellipse { Width = 16, Height = 16, Fill = Tokens.Fixed(c.color) } } };
        var b = new SoftButton { Width = 24, Height = 24, MinHeight = 24, Padding = new Thickness(0), CornerRadius = new CornerRadius(12), Content = face }
            .Does(() => { color = c.value; Draw(); }).Tip(c.label).Named(c.label, "fd.projectIcon.color." + c.value);
        colors.Add((c.value, ring, b));
        return b;
    }

    private void Draw()
    {
        var draft = Draft();
        ink.Color = Tokens.Fixed(ProjectIcons.ColorOf(color)).Color;
        glyph.Content = ProjectIcons.Glyph(draft ?? new ProjectIconChoice.Monogram(Rust.Monogram(project.Name), color), 30);
        caption.Text = tab == "icons" ? icon ?? Texts.Icon_Icons : tab == "emoji" ? Texts.Icon_Emoji : Texts.Icon_Monogram;
        foreach (var (value, ring, button) in colors)
        {
            ring.Opacity = value == color ? 1 : 0;
            button.State(value == color ? "selected" : "");
        }
        var chosen = tab == "icons" ? icon : pasted.Trim().Length == 0 ? emoji : null;
        foreach (var (id, cell) in cells) cell.Colors(id == chosen ? "AccentSoft" : "Fg04", "Fg08").State(id == chosen ? "selected" : "");
        save.IsEnabled = draft is not null;
        colorRow.Shown(tab != "emoji");
    }

    private SoftButton Square(string id, string name, UIElement face, Action choose) => cells[id] = new SoftButton
    {
        Width = Cell, Height = Cell, MinHeight = Cell, Padding = new Thickness(0), CornerRadius = new CornerRadius(7), Content = face,
    }.Does(() => { choose(); Draw(); }).Tip(name).Named(name, "fd.projectIcon.item");

    private void ShowTab()
    {
        cells.Clear();
        tabs.Content = tab switch { "icons" => Icons(), "emoji" => Emoji(), _ => (UIElement)Letters() };
        Draw();
    }

    private Grid Icons()
    {
        var grid = new WrapRow(Gap);
        var none = Kit.Text(Texts.Icon_None, 13, "SettingsMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Center).Pad(0, 40, 0, 40);
        var search = Fields.Text(query, Texts.Icon_Search, double.NaN, label: Texts.Icon_SearchLabel).Id("fd.projectIcon.search");
        List<(string Name, SoftButton Cell)> all = [.. LucideSet.Paths.Keys.Select(n => (n, Square(n, n, new LucideIcon(n, 16, ink), () => icon = n)))];
        void Filter()
        {
            query = search.Text;
            var q = query.Trim().ToLowerInvariant();
            grid.Children.Clear();
            foreach (var (name, cell) in all) if (name.Contains(q, StringComparison.Ordinal)) grid.Children.Add(cell);
            none.Shown(grid.Children.Count == 0);
        }
        search.TextChanged += (_, _) => Filter();
        // Escape empties the search first, then closes the card.
        search.KeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Escape || search.Text.Length == 0) return;
            search.Text = "";
            e.Handled = true;
        };
        Filter();
        return Kit.Stack(8, ("Auto", search), ("*", new ScrollViewer { Content = new Grid { Children = { grid, none } }, HorizontalScrollMode = ScrollMode.Disabled })).With(g => g.Height = 256);
    }

    private ScrollViewer Emoji()
    {
        var column = Kit.Column(10);
        foreach (var s in Rust.ProjectIconEmojis())
        {
            var grid = new WrapRow(Gap).Fill(s.items.Select(e => Square(e.emoji, e.label, new TextBlock { Text = e.emoji, FontSize = 18, IsTextScaleFactorEnabled = false }, () =>
            {
                emoji = e.emoji;
                if (pasted.Length == 0) return;
                pasted = "";
                ShowTab();
            })));
            column.Children.Add(Kit.Column(6, Kit.Text(s.title, 11, "SettingsMuted", FontWeights.Medium), grid));
        }
        var field = Fields.Text(pasted, Texts.Icon_PasteHint, 140, label: Texts.Icon_PasteLabel).With(f => f.HorizontalAlignment = HorizontalAlignment.Left).Id("fd.projectIcon.paste");
        field.TextChanged += (_, _) => { pasted = field.Text; Draw(); };
        column.Children.Add(Kit.Column(6, Kit.Text(Texts.Icon_Paste, 11, "SettingsMuted", FontWeights.Medium), field));
        return new ScrollViewer { Content = column, Height = 256, HorizontalScrollMode = ScrollMode.Disabled };
    }

    private StackPanel Letters()
    {
        var field = Fields.Text(letters, "", 120, label: Texts.Icon_Letters).With(f => { f.MaxLength = 2; f.HorizontalAlignment = HorizontalAlignment.Left; }).Id("fd.projectIcon.letters");
        field.TextChanged += (_, _) => { letters = field.Text; Draw(); };
        return Kit.Column(6, Kit.Text(Texts.Icon_Letters, 12, "SettingsMuted", FontWeights.Medium), field, Kit.Text(Texts.Icon_LettersHelp, 12, "SettingsMuted"));
    }
}
