using Fondation.App.Controls;
using Fondation.App.Settings;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.SettingsPages;

/// <summary>
/// Where a row reads and writes: a preference of this device, a setting of the daemon, a value of the machine.
/// <paramref name="Follow"/> calls back when it changes elsewhere, while the element is on screen.
/// </summary>
internal sealed record Source<T>(Func<T> Get, Action<T> Set, Action<FrameworkElement, Action> Follow, Func<bool>? Changed = null, Action? Reset = null)
{
    public Source<TOut> As<TOut>(Func<T, TOut> to, Func<TOut, T> from) => new(() => to(Get()), v => Set(from(v)), Follow, Changed, Reset);
}

/// <summary>The rows of the settings, each bound to its source.</summary>
internal sealed class Rows(AppServices services)
{
    private Prefs Prefs => services.Prefs;

    /// <summary>The simple interface hides most of the rows.</summary>
    public bool Advanced { get; } = Rust.IsAdvancedMode(services.Prefs.State);

    public Source<bool> Bool(string key) => Pref(key, () => Prefs.Bool(key), v => Prefs.Set(key, v));
    public Source<string> Text(string key) => Pref(key, () => Prefs.Text(key), v => Prefs.Set(key, v));
    /// <param name="usual">For a setting whose usual value is not in the registry of the core.</param>
    public Source<int> Int(string key, int usual = 0)
    {
        int Get() => (int)Prefs.Number(key, usual);
        var pref = Pref(key, Get, v => Prefs.Set(key, v));
        return Rust.SettingSpec(key)?.defaultValue is null ? pref with { Changed = () => Get() != usual } : pref;
    }

    private Source<T> Pref<T>(string key, Func<T> get, Action<T> set)
    {
        var usual = Rust.SettingSpec(key)?.defaultValue;
        return new(get, set, (e, act) => OnPref(e, k => k == key, act), () => Prefs.State.Setting(key) is { } now && !now.Equals(usual), () => Prefs.Reset(key));
    }

    public void OnPref(FrameworkElement element, Func<string, bool> key, Action act)
    {
        void Told(string k) { if (key(k)) services.Post(act); }
        element.While(() => Prefs.Changed += Told, () => Prefs.Changed -= Told);
    }

    public Source<bool> Daemon(string field, bool usual) => Daemon(() => services.Daemon.Bool(field, usual), v => services.Daemon.SetAsync(field, v), usual);
    public Source<string> Daemon(string field, string usual) => Daemon(() => services.Daemon.Text(field, usual), v => services.Daemon.SetAsync(field, v), usual);
    public Source<int> Daemon(string field, int usual) => Daemon(() => services.Daemon.Number(field, usual), v => services.Daemon.SetAsync(field, v), usual);

    public Source<T> Daemon<T>(Func<T> get, Func<T, Task> set, T usual) => new(get, v => _ = set(v),
        (e, act) => e.While(() => services.Daemon.Changed += act, () => services.Daemon.Changed -= act), () => !Equals(get(), usual), () => _ = set(usual));

    /// <summary>A value of the machine: it is read when its row comes on screen, and again when the project changes.</summary>
    public Source<string> Machine(ScopedValue value) => new(() => value.Json, v => _ = value.SetAsync(v), (e, act) => e.While(() => value.Changed += act, () => value.Changed -= act), () => value.IsSet, () => _ = value.ResetAsync());

    /// <summary>A control that is made again when its value changes elsewhere, and only then: the keyboard stays where it is.</summary>
    public static Border Live<T>(Source<T> source, Func<T, Action<T>, FrameworkElement> make, string detail = "")
    {
        var shown = source.Get();
        var host = new Border { VerticalAlignment = VerticalAlignment.Center };
        void Draw() => host.Child = make(shown, v => { shown = v; source.Set(v); }).With(c =>
        {
            if (detail.Length > 0) Microsoft.UI.Xaml.Automation.AutomationProperties.SetHelpText(c, detail);
        });
        void Look()
        {
            var now = source.Get();
            if (Equals(now, shown)) return;
            shown = now;
            Draw();
        }
        Draw();
        source.Follow(host, Look);
        host.Loaded += (_, _) => Look();
        return host;
    }

    public SettingsRow Row<T>(Source<T> source, string title, string detail, FrameworkElement control, string reset = "", UIElement? extra = null)
    {
        var row = new SettingsRow(title, detail, control, extra: extra);
        return reset.Length == 0 || source.Changed is null ? row : row.WithReset(reset, source.Changed, source.Reset!, act => source.Follow(row, act));
    }

    public SettingsRow Switch(Source<bool> source, string title, string detail = "", string label = "", string reset = "", bool enabled = true, UIElement? extra = null) =>
        Row(source, title, detail, Live(source, (v, set) => Fields.Switch(v, set, label.Length == 0 ? title : label).With(s => s.IsEnabled = enabled), detail), reset, extra);

    public SettingsRow Switch(string key, string title, string detail = "", string label = "", string reset = "") => Switch(Bool(key), title, detail, label, reset);

    public SettingsRow Pick(Source<string> source, string title, string detail, IReadOnlyList<PickerOption> options, string label = "", string reset = "", double width = 0, bool? segmented = null, UIElement? extra = null) =>
        Row(source, title, detail, Live(source, (v, set) => Wide(Fields.Picker(v, options, set, label.Length == 0 ? title : label, segmented), width), detail), reset, extra);

    public SettingsRow Pick(string key, string title, string detail, IReadOnlyList<PickerOption> options, string label = "", string reset = "", double width = 0) =>
        Pick(Text(key), title, detail, options, label, reset, width);

    /// <summary>A menu keeps the width the Mac gives it; a choice shown whole has its own.</summary>
    public static FrameworkElement Wide(FrameworkElement picker, double width)
    {
        if (width > 0 && picker is SoftButton b)
        {
            b.MinWidth = width;
            b.HorizontalContentAlignment = HorizontalAlignment.Stretch;
            // The arrow at the end of the field.
            if (b.Content is StackPanel { Children.Count: 2 } line)
            {
                var (face, arrow) = (line.Children[0], line.Children[1]);
                line.Children.Clear();
                b.Content = Kit.Line(6, ("*", face), ("Auto", arrow));
            }
        }
        return picker;
    }

    /// <summary>SIntPicker.</summary>
    public FrameworkElement Numbers(string key, int from, int to, string text, string label, double width = 110, int usual = 0) =>
        Live(Int(key, usual), (v, set) => Wide(Fields.Picker(v.ToString(), [.. Enumerable.Range(from, to - from + 1).Select(n => new PickerOption(n.ToString(), text.Fill(("n", n))))], s => set(int.Parse(s)), label, false), width));

    /// <summary>A slider with its value beside it.</summary>
    public FrameworkElement Slider(string key, double from, double to, double step, string text, string label, double width = 148)
    {
        var chip = Kit.Text("", 12, "SettingsStrong", Microsoft.UI.Text.FontWeights.Medium, mono: true).With(t => t.HorizontalAlignment = HorizontalAlignment.Center);
        var pref = Prefs.Number(key);
        void Say(double v) => chip.Text = text.Fill(("n", (int)v));
        Say(pref);
        var number = Pref(key, () => Prefs.Number(key), v => { Prefs.Set(key, v); });
        var slider = Live(number, (v, set) => { Say(v); return Fields.Slider(v, from, to, n => { Say(n); set(n); }, label, step, width); });
        return Kit.Row(12, Kit.Box(chip, "SettingsFill", radius: 6).With(b => { b.MinWidth = 48; b.MinHeight = 24; b.Padding = new Thickness(4, 0, 4, 0); }), slider);
    }

    /// <summary>Shows an element only while <paramref name="shown"/> says so.</summary>
    public static T When<T, TValue>(T element, Source<TValue> source, Func<bool> shown) where T : FrameworkElement
    {
        element.Shown(shown());
        source.Follow(element, () => element.Shown(shown()));
        // What is hidden is loaded too: it hears the change that shows it.
        return element;
    }

    /// <summary>"Applying settings for", on the first page of the open place that has one, and only in the advanced interface.</summary>
    public FrameworkElement? ScopeBar(string slug, bool on = false)
    {
        if (!Advanced) return null;
        var place = SettingsMap.Places.First(p => p.Full.Contains(slug));
        if (place.Full.First(g => SettingsMap.Group(g)!.HasScopeBar) != slug) return null;
        var projects = (services.Core.Shell?.Projects ?? []).Where(p => p.Id != Core.ProjectInfo.NoProjectId && !Core.ProjectInfo.IsBotProject(p.Id)).Select(p => (p.Id, p.Name)).ToList();
        var bar = Fields.ScopeBar(services.Scope.Project, projects, on ? Texts.Daemon_ThisPc : Texts.Scope_AllEnvironments, services.Scope.Set, on).Id("fd.settings.scope");
        // On the pages of a project, which of its checkouts.
        if (slug is "projects" or "source-control" or "threads" && services.Core.Shell?.Projects.FirstOrDefault(p => p.Id == services.Scope.Project) is { } one && bar is StackPanel line) line.Children.Add(new CheckoutScope(services, one));
        return bar;
    }

    /// <summary>A page made again when the project of the settings changes.</summary>
    public FrameworkElement Scoped(Func<FrameworkElement> make)
    {
        var host = new Border { Child = make() };
        void Again() => host.Child = make();
        return host.While(() => services.Scope.Changed += Again, () => services.Scope.Changed -= Again);
    }

    /// <summary>"Saved on this device": what the page keeps does not depend on the project (SDeviceScopeNote).</summary>
    public FrameworkElement? DeviceNote() => !Advanced || services.Scope.IsAll ? null
        : Kit.Row(6, Kit.Icon(AppIcon.Device, 12, "SettingsMuted"), Kit.Text(Texts.Scope_DeviceNote, 12, "SettingsMuted")).Pad(16, 10, 16, 14);
}
