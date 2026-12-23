using Fondation.App.Chats;
using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.ChatViews;

/// <summary>Add project: one field, a list under it that follows the step, and its keys at the foot (AddProjectSheet.swift).</summary>
public sealed partial class AddProjectView : UserControl
{
    private readonly AppServices services;
    private readonly AddProjectViewModel model;
    private readonly TextBox field;
    private readonly ContentPresenter body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Top }, foot = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Center };
    private readonly SoftButton back, chip;
    private readonly TextBlock chipText = Kit.Text("", 12, "Fg");
    private readonly ProgressRing ring = new() { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0 };
    private readonly TextBlock error = Kit.Text("", 12, "Removed", wrap: true).With(t => t.IsTextSelectionEnabled = true).Id("fd.addProject.error");
    private readonly List<SoftButton> sources = [];
    private int round;

    public AddProjectView(AppServices services, AddProjectRequest? request)
    {
        this.services = services;
        IsTabStop = false;
        model = new AddProjectViewModel(services, request);
        model.Closed += () => services.Shell.Overlays.Close(OverlayIds.AddProject);
        field = PaletteFrame.Field(model.Placeholder, Texts.Chats_AddProject, "fd.addProject.field");
        back = SoftButton.OfIcon(AppIcon.GoBack, Texts.AddProject_Back, () => { model.Back(); field.Focus(FocusState.Programmatic); }, 24, 14).Id("fd.addProject.back");
        chip = new SoftButton { MinHeight = 22, CornerRadius = new CornerRadius(6), Padding = new Thickness(6, 0, 4, 0), Content = Kit.Row(6, chipText, new KeyCaps([Texts.Palette_Enter], "PaletteKbd", "FgMuted")) }
            .Colors(null, "Fg06", "Border").Does(() => _ = model.AdvanceAsync()).Id("fd.addProject.go");
        AutomationProperties.SetLiveSetting(error, AutomationLiveSetting.Assertive);
        var top = Kit.Line(8, ("Auto", back), ("*", field), ("Auto", ring), ("Auto", chip));
        Content = PaletteFrame.Box(Texts.Chats_AddProject, top, Kit.Stack(0, ("*", body), ("Auto", error.Pad(16, 0, 16, 10))), foot).With(b => b.Height = double.NaN);

        field.TextChanged += (_, _) => { if (model.Input != field.Text) model.Input = field.Text; };
        model.Changed += Draw;
        PreviewKeyDown += (_, e) =>
        {
            e.Handled = true;
            switch (e.Key)
            {
                case VirtualKey.Down when model.Source is null: model.Move(1); break;
                case VirtualKey.Up when model.Source is null: model.Move(-1); break;
                case VirtualKey.Enter when ReferenceEquals(e.OriginalSource, field): _ = model.AdvanceAsync(); break;
                case VirtualKey.Escape: model.Close(); break;
                case VirtualKey.Back when field.Text.Length == 0 && ReferenceEquals(e.OriginalSource, field): model.Back(); break;
                default: e.Handled = false; break;
            }
        };
        Loaded += (_, _) => { field.Focus(FocusState.Programmatic); field.Select(field.Text.Length, 0); };
        Draw();
    }

    private void Draw()
    {
        if (field.Text != model.Input)
        {
            field.Text = model.Input;
            field.Select(field.Text.Length, 0);
        }
        field.PlaceholderText = model.Placeholder;
        back.Shown(model.Source is not null);
        ring.Shown(model.Busy);
        var action = model.Chip;
        chip.Shown(action.Length > 0);
        chipText.Text = action;
        chip.Tip(Texts.AddProject_Chip.Fill(("action", action))).Named(Texts.AddProject_Chip.Fill(("action", action)));
        error.Text = model.Error;
        error.Shown(model.Error.Length > 0);
        foot.Content = Foot(action);
        if (model.ChoosingPlace) body.Content = PlaceStep();
        else if (model.Source is null) body.Content = SourceStep();
        else if (model.Source == ProjectSource.LocalFolder) _ = FolderStep();
        else body.Content = model.Source == ProjectSource.GitHub ? RepositoryStep() : Hint(model.Source == ProjectSource.NewProject ? Texts.AddProject_NameHint : Texts.AddProject_UrlHint);
    }

    private static TextBlock Hint(string words) => Kit.Text(words, 14, "FgMuted", wrap: true).With(t => { t.HorizontalAlignment = HorizontalAlignment.Center; t.TextAlignment = TextAlignment.Center; }).Pad(24, 48, 24, 32);

    private static Border Label(string words, double above = 14) => new() { MinHeight = 28, Padding = new Thickness(8, 0, 8, 0), Margin = new Thickness(0, above, 0, 0), Child = Kit.Text(words, 12, "FgMuted").Heading(2) };

    private static StackPanel Listed(params UIElement?[] children) => Kit.Column(0, children).Pad(8, 0, 8, 10);

    private static SoftButton Line(AppIcon icon, string title, string subtitle, bool on, Action run, string id)
    {
        var row = SoftButton.OfRow(Kit.Line(8, ("Auto", Kit.Icon(icon, 14).With(i => i.Width = 16)), ("*", Kit.Column(1, Kit.Text(title, 14, "Fg"), subtitle.Length == 0 ? null : Kit.Text(subtitle, 12, "FgMuted")).With(c => c.VerticalAlignment = VerticalAlignment.Center)))
            .With(g => g.Padding = new Thickness(8, 0, 8, 0)), run, subtitle.Length == 0 ? 32 : 46, 4).Named(subtitle.Length == 0 ? title : $"{title}, {subtitle}", id);
        return row.Colors(on ? "RowHighlight" : null, "RowHighlight").State(on ? "selected" : "");
    }

    private StackPanel SourceStep()
    {
        sources.Clear();
        var all = model.Sources;
        for (var i = 0; i < all.Count; i++)
        {
            var s = all[i];
            sources.Add(Line(Enum.Parse<AppIcon>(s.Icon), s.Title, s.Subtitle, i == model.Highlighted, () => { model.Open(s.Source); field.Focus(FocusState.Programmatic); field.Select(field.Text.Length, 0); }, "fd.addProject." + s.Source));
        }
        return Listed([Label(Texts.AddProject_Sources), .. sources, all.Count == 0 ? Kit.Text(Texts.AddProject_NoResults, 14, "FgMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Center).Pad(0, 20, 0, 20) : null]);
    }

    /// <summary>The disk is read away from the window: a slow share must not stop the typing.</summary>
    private async Task FolderStep()
    {
        var mine = ++round;
        var path = field.Text;
        var (folders, above, exists) = await Task.Run(() => (model.Beside(path), model.Above(path), AddProjectViewModel.Exists(path)));
        if (mine != round || model.Source != ProjectSource.LocalFolder) return;
        if (!exists && folders.Count == 0 && path.Trim().Length > 0)
        {
            body.Content = Hint(Texts.AddProject_FolderHint);
            return;
        }
        body.Content = Listed(Label(Texts.AddProject_Directories), Directories(folders, above, f => Type(AddProjectViewModel.Abbreviate(f).TrimEnd('\\') + "\\"), 288));
    }

    private void Type(string path)
    {
        model.Input = path;
        field.Focus(FocusState.Programmatic);
        field.Select(field.Text.Length, 0);
    }

    private static ScrollViewer Directories(IReadOnlyList<(string Name, string Path)> folders, string? above, Action<string> enter, double most)
    {
        var list = new StackPanel();
        if (above is not null) list.Children.Add(Line(AppIcon.GoBack, "..", "", false, () => enter(above), "fd.addProject.up"));
        foreach (var (name, path) in folders) list.Children.Add(Line(AppIcon.Folder, name, "", false, () => enter(path), "fd.addProject.folder"));
        return new ScrollViewer { Content = list, MaxHeight = most, HorizontalScrollMode = ScrollMode.Disabled };
    }

    private UIElement RepositoryStep()
    {
        if (model.Loading) return new ProgressRing { Width = 20, Height = 20, Margin = new Thickness(0, 40, 0, 40) };
        var found = model.Repositories;
        if (found.Count == 0) return Hint(Texts.AddProject_RepoHint);
        var list = Kit.Column(0, [.. found.Take(200).Select(r => Line(r.Private ? AppIcon.Lock : AppIcon.Storage, r.Name, r.Detail, model.Repository == r.Name, () => _ = model.PickRepositoryAsync(r.Name), "fd.addProject.repo"))]);
        return Listed(Label(Texts.AddProject_Repositories), new ScrollViewer { Content = list, MaxHeight = 288, HorizontalScrollMode = ScrollMode.Disabled });
    }

    private StackPanel PlaceStep()
    {
        var made = model.Source == ProjectSource.NewProject;
        var above = Path.GetDirectoryName(model.Place.TrimEnd('\\') is { } p && p.EndsWith(':') ? p + "\\" : model.Place);
        return Listed(made ? null : Label(Texts.AddProject_Repository), made ? null : Line(AppIcon.Link, model.Address, model.Repository ?? "", false, () => { }, "fd.addProject.address").With(b => b.IsHitTestVisible = b.IsTabStop = false),
            Label(made ? Texts.AddProject_WhereCreate : Texts.AddProject_WhereClone, made ? 14 : 4), Directories(model.FoldersInside, above, model.Browse, 196).With(s => s.Height = 196));
    }

    private Grid Foot(string action)
    {
        var enter = model.Source is null ? Texts.AddProject_Select : action.Length > 0 && !model.ChoosingPlace && model.Source != ProjectSource.LocalFolder ? action : null;
        var keys = PaletteFrame.Keys((PaletteFrame.Arrows, Texts.AddProject_Navigate), enter is null ? null : ([Texts.Palette_Enter], enter), ([Texts.Palette_Backspace], Texts.AddProject_Back), ([Texts.Palette_Esc], Texts.AddProject_Close));
        var browse = model.ChoosingPlace || model.Source == ProjectSource.LocalFolder
            ? new SoftButton { MinHeight = 24, CornerRadius = new CornerRadius(6), Padding = new Thickness(8, 0, 8, 0), Content = Kit.Text(Texts.AddProject_Explorer, 12, "Fg", FontWeights.Medium) }
                .Colors(null, "Fg06", "Border").Does(async () =>
                {
                    if (await services.PickFolderAsync() is not { } folder) return;
                    if (model.ChoosingPlace) model.Browse(folder); else Type(AddProjectViewModel.Abbreviate(folder));
                }).Named(Texts.AddProject_Explorer, "fd.addProject.browse")
            : null;
        return Kit.Line(8, ("*", keys), ("Auto", browse));
    }
}
