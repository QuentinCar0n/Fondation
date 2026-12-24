using System.Text.Json;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;

namespace Fondation.App.SettingsPages;

/// <summary>
/// After the title of a setting that a project may replace (SInheritance): where the value of the project comes
/// from, or, for all projects, which ones have their own.
/// </summary>
public sealed partial class InheritanceMark : UserControl
{
    /// <param name="fileField">The field of fondation.json that sets it for the repository.</param>
    public InheritanceMark(AppServices services, ScopedValue value, string fileField = "")
    {
        IsTabStop = false;
        void Draw() => Content = services.Scope.IsAll || services.Scope.Project == "none" ? All(services, value) : One(services, value, fileField);
        this.While(() =>
        {
            services.Overrides.Changed += Draw;
            value.Changed += Draw;
            _ = services.Overrides.LoadAsync(value.Name);
        }, () => { services.Overrides.Changed -= Draw; value.Changed -= Draw; });
        Draw();
    }

    private static StackPanel One(AppServices services, ScopedValue value, string fileField)
    {
        var project = services.Scope.Project;
        var own = value.IsSet || services.Overrides.Of(value.Name).Any(p => p.Id == project);
        var summary = own ? Texts.Inherit_Overridden
            : fileField.Length > 0 && ProjectFile.Has(services.Core.Shell?.Projects.FirstOrDefault(p => p.Id == project), fileField) ? Texts.Inherit_File : Texts.Inherit_Machine;
        var layers = SoftButton.OfIcon(AppIcon.Layers, summary, null, 18, 12, own ? "Accent" : "SettingsMuted").Named(Texts.Inherit_Show.Fill(("summary", summary)), "fd.settings.inherit." + value.Name);
        layers.Click += (_, _) => new Flyout { Placement = FlyoutPlacementMode.Bottom, Content = Kit.Text(summary, 12, "SettingsStrong", wrap: true).With(t => t.Width = 216) }.ShowAt(layers);
        return Kit.Row(2, layers, !own ? null
            : SoftButton.OfIcon(AppIcon.Reset, Texts.Inherit_Reset, () => _ = value.ResetAsync(), 18, 12, "SettingsMuted").Named(Texts.Inherit_ResetName, "fd.settings.inherit.reset." + value.Name));
    }

    private static SoftButton? All(AppServices services, ScopedValue value)
    {
        var projects = services.Overrides.Of(value.Name);
        if (projects.Count == 0) return null;
        var summary = Texts.Inherit_By.Fill(("names", string.Join(", ", projects.Select(p => p.Name))));
        var b = new SoftButton
        {
            MinHeight = 18, Padding = new Thickness(5, 0, 5, 0), CornerRadius = new CornerRadius(5),
            Content = Kit.Row(3, Kit.Icon(AppIcon.Branch, 11, "Accent"), Kit.Text(projects.Count.ToString(), 11, "Accent", FontWeights.Medium)),
        }.Colors(null, "SettingsFill").Tip(summary).Named(summary, "fd.settings.overridden." + value.Name);
        b.Click += (_, _) =>
        {
            var menu = new MenuFlyout();
            menu.Items.Add(new MenuFlyoutItem { Text = Texts.Inherit_ByTitle, IsEnabled = false });
            foreach (var p in projects) menu.Items.Add(new MenuFlyoutItem { Text = p.Name, IsEnabled = false });
            menu.Items.Add(new MenuFlyoutSeparator());
            var reset = new MenuFlyoutItem { Text = projects.Count == 1 ? Texts.Inherit_ResetIt : Texts.Inherit_ResetAll };
            reset.Click += async (_, _) => { await services.Overrides.ResetAsync(value.Name); await value.LoadAsync(); };
            menu.Items.Add(reset);
            menu.ShowAt(b);
        };
        return b;
    }
}

/// <summary>The settings of a repository: <c>fondation.json</c>, or the older <c>t3.json</c>, when the project is on this PC.</summary>
public static class ProjectFile
{
    public static JsonElement? Read(ProjectInfo? project, string field)
    {
        if (project is null || project.RootPath.Length == 0) return null;
        foreach (var name in new[] { "fondation.json", "t3.json" })
        {
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(Path.Combine(project.RootPath, name)), new() { CommentHandling = JsonCommentHandling.Skip, AllowTrailingCommas = true });
                return doc.RootElement.ValueKind == JsonValueKind.Object && doc.RootElement.TryGetProperty(field, out var v) ? v.Clone() : null;
            }
            catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException) { }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException or ArgumentException or NotSupportedException) { return null; }
        }
        return null;
    }

    public static bool Has(ProjectInfo? project, string field) => Read(project, field) is not null;
}

/// <summary>Where a value comes from: kept on the machine, or the built-in one (SProvenanceButton).</summary>
public sealed partial class ProvenanceMark : UserControl
{
    /// <param name="value">What the machine keeps, or null.</param>
    /// <param name="usual">The built-in value.</param>
    public ProvenanceMark(string machine, string? value, string usual)
    {
        IsTabStop = false;
        var summary = value is null ? Texts.Inherit_BuiltIn : Texts.Inherit_OnMachine;
        var b = SoftButton.OfIcon(AppIcon.Layers, Texts.Inherit_Show.Fill(("summary", summary)), null, 18, 12, value is null ? "SettingsMuted" : "Accent").Id("fd.settings.provenance");
        Grid Line(string name, string text, bool wins) => Kit.Line(8, ("*", Kit.Text(name, 12, "SettingsMuted")),
            ("Auto", Kit.Text(text, 12, wins ? "SettingsStrong" : "SettingsMuted", wins ? FontWeights.SemiBold : null)));
        b.Click += (_, _) => new Flyout
        {
            Placement = FlyoutPlacementMode.Bottom,
            Content = Kit.Column(6, Kit.Text(machine, 12, "SettingsStrong", FontWeights.SemiBold), Line(Texts.Inherit_Environment, value ?? Texts.Inherit_Inherits, value is not null),
                Line(Texts.Inherit_Default, usual, value is null)).With(c => c.Width = 216),
        }.ShowAt(b);
        Content = b;
    }
}
