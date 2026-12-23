using Fondation.App.Commands;
using Fondation.App.Controls;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using uniffi.fondation_client_core;

namespace Fondation.App.SettingsPages;

/// <summary>Settings > Keybindings (SettingsKeybindings.swift).</summary>
public sealed partial class KeybindingsPage : UserControl
{
    private readonly AppServices services;
    private readonly KeybindingsViewModel model;
    private readonly StackPanel groups = new();
    private readonly TextBlock notice = Fields.Muted("").Pad(16, 0, 16, 12);
    private string scope = "";

    public KeybindingsPage(AppServices services)
    {
        this.services = services;
        model = new KeybindingsViewModel(services);
        IsTabStop = false;
        var search = Activity.Search(Texts.Keys_Search, t => model.Search = t, 32, autofocus: false).Id("fd.keys.search");
        search.Background = Tokens.Brush("SettingsFill");
        search.BorderBrush = Tokens.Clear;
        var add = SoftButton.Action(Texts.Keys_Add, height: 32, icon: AppIcon.Add).Id("fd.keys.add");
        add.Click += (_, _) => AddMenu().ShowAt(add);
        var open = SoftButton.OfIcon(AppIcon.File, Texts.Keys_OpenFile, model.OpenFile, 32, rest: "SettingsMuted").Colors("SettingsFill", "SettingsFillHover");
        Content = Kit.Column(0,
            Fields.ScopeBar(scope, [.. services.Shell.Projects.Select(p => (p.Id, p.Name))], Texts.Keys_AllEnvironments, s => scope = s),
            new SettingsSection(Texts.Keys_Title) { Kit.Line(8, ("*", Activity.WithGlass(search)), ("Auto", add), ("Auto", open)).With(g => g.Padding = new Thickness(16, 13, 16, 13)) },
            groups, notice);
        void Follow(object? _, System.ComponentModel.PropertyChangedEventArgs e) => Draw();
        this.While(() =>
        {
            model.Changed += Draw;
            model.PropertyChanged += Follow;
            services.KeyCapture = Capture;
            _ = services.Keys.SyncAsync(services.Core);
        }, () =>
        {
            model.Changed -= Draw;
            model.PropertyChanged -= Follow;
            model.StopRecording();
            services.KeyCapture = null;
        });
        Draw();
    }

    /// <summary>While a key is recorded every press comes here first. Escape gives up.</summary>
    private bool Capture(string? shortcut, bool escape)
    {
        if (model.Recording is null) return false;
        if (escape) { model.StopRecording(); return true; }
        return model.Pressed(shortcut);
    }

    private MenuFlyout AddMenu()
    {
        var menu = new MenuFlyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedRight };
        var scripts = false;
        foreach (var c in model.Choices)
        {
            if (c.isScript && !scripts) menu.Items.Add(new MenuFlyoutSeparator());
            scripts |= c.isScript;
            var item = new MenuFlyoutItem { Text = c.title, KeyboardAcceleratorTextOverride = c.keys };
            item.Click += (_, _) => model.Add(c.command, c.when);
            menu.Items.Add(item);
        }
        return menu;
    }

    private void Draw()
    {
        groups.Children.Clear();
        foreach (var g in model.Groups)
        {
            var section = new SettingsSection(g.title).Id("fd.keys.group." + g.id);
            foreach (var r in g.rows) section.Add(Row(r));
            groups.Children.Add(section);
        }
        if (model.Groups.Count == 0) groups.Children.Add(new SettingsSection(Texts.Keys_Title) { new SettingsRow(Texts.Keys_NoMatch) });
        notice.Text = model.Notice;
        notice.Shown(notice.Text.Length > 0);
    }

    private Grid Row(KeybindingRow r)
    {
        var id = r.binding.id;
        var isNew = model.NewRow == id;
        var recording = model.Recording == id;
        var title = Kit.Row(6, Kit.Text(r.title, 14, "SettingsStrong", FontWeights.Medium), !r.custom ? null
            : Kit.Box(Kit.Text(Texts.Keys_Custom, 11, "SettingsMuted", FontWeights.Medium), null, "SettingsFieldBorder", 5, new Thickness(6, 0, 6, 0)).With(b => b.MinHeight = 18));
        UIElement when;
        if (r.binding.shortcut.Length == 0) when = Kit.Text(Texts.Keys_NoShortcut, 12, "SettingsMuted", wrap: true);
        else
        {
            var clause = new SoftButton
            {
                MinHeight = 20, CornerRadius = new CornerRadius(4), Padding = new Thickness(4, 0, 4, 0),
                Content = Kit.Row(4, Kit.Text(r.binding.when.Length == 0 ? Texts.Keys_Always : r.binding.when, 11, "SettingsMuted", FontWeights.Medium, mono: true).With(t => t.MaxWidth = 420), Kit.Icon(AppIcon.Expand, 11, "SettingsMuted")),
            }.Colors(null, "SettingsKbd").Named(Texts.Keys_EditWhen.Fill(("name", r.title)), "fd.keys.when." + r.binding.command);
            clause.Click += (_, _) =>
            {
                var editor = new WhenEditor(r.binding.when, model.Variables);
                var flyout = new Flyout { Content = editor, Placement = FlyoutPlacementMode.Bottom, FlyoutPresenterStyle = Wide };
                flyout.Closed += (_, _) => { if (editor.Result is { } next && next != r.binding.when) model.SetWhen(id, next); };
                flyout.ShowAt(clause);
            };
            when = Kit.Row(4, Kit.Text(Texts.Keys_When, 12, "SettingsMuted"), clause).With(l => l.MinHeight = 24);
        }

        UIElement? actions = null;
        if (isNew) actions = SoftButton.OfIcon(AppIcon.Close, Texts.Keys_CancelNew, model.CancelNew, 28, 14, "SettingsMuted").Tip(Texts.Keys_Cancel);
        else
        {
            var menu = new MenuFlyout();
            void Item(string text, Action run) { var i = new MenuFlyoutItem { Text = text }; i.Click += (_, _) => run(); menu.Items.Add(i); }
            if (r.custom && r.hasDefault) Item(Texts.Keys_Reset, () => model.Remove(id));
            if (!r.custom) Item(Texts.Keys_Unassign, () => model.Unassign(id));
            else if (r.binding.shortcut.Length > 0) Item(Texts.Keys_Remove, () => model.Remove(id));
            if (menu.Items.Count > 0)
            {
                var more = SoftButton.OfIcon(AppIcon.More, Texts.Keys_Actions.Fill(("name", r.title)), null, 28, 14, "SettingsMuted").Id("fd.keys.actions." + r.binding.command);
                more.Click += (_, _) => menu.ShowAt(more);
                actions = more;
            }
        }
        var face = recording ? Kit.Text(Texts.Keys_Press, 12, "SettingsSwitchOn", FontWeights.Medium)
            : r.caps.Count == 0 ? Kit.Text(Texts.Keys_Unassigned, 12, "SettingsMuted", FontWeights.Medium) : (UIElement)new KeyCaps(r.caps);
        var caps = new SoftButton { MinHeight = 28, CornerRadius = new CornerRadius(6), Padding = new Thickness(7, 0, 7, 0), Content = face }.Colors(null, "SettingsFill", recording ? "SettingsSwitchOn" : null)
            .Does(() => model.Record(id)).Named(Texts.Keys_Edit.Fill(("name", r.title), ("keys", r.caps.Count == 0 ? Texts.Keys_Unassigned : string.Join('+', r.caps))), "fd.keys.edit." + r.binding.command);

        var line = Kit.Line(6, ("*", Kit.Column(2, isNew ? Kit.Text(Texts.Keys_New, 11, "SettingsMuted", FontWeights.Medium) : null, title, when,
            r.conflict.Length == 0 ? null : Kit.Text(r.conflict, 12, "ErrorText", wrap: true).Tip(Texts.Keys_ConflictHelp),
            r.unknown.Length == 0 ? null : Kit.Text(r.unknown, 12, "CautionText", wrap: true).Tip(Texts.Keys_UnknownHelp))), ("Auto", actions), ("Auto", caps));
        line.Padding = new Thickness(16, 12, 16, 14);
        line.Background = Tokens.Clear;
        if (actions is SoftButton { } hidden && !isNew)
        {
            // On hover as on the Mac, and with the keyboard.
            hidden.Opacity = 0;
            line.PointerEntered += (_, _) => hidden.Opacity = 1;
            line.PointerExited += (_, _) => hidden.Opacity = 0;
            hidden.GotFocus += (_, _) => hidden.Opacity = 1;
            hidden.LostFocus += (_, _) => hidden.Opacity = 0;
        }
        return line.Id("fd.keys.row." + r.binding.command);
    }

    private static Style Wide => new(typeof(FlyoutPresenter)) { Setters = { new Setter(FrameworkElement.MaxWidthProperty, 600.0), new Setter(Control.PaddingProperty, new Thickness(0)), new Setter(Control.CornerRadiusProperty, new CornerRadius(8)) } };
}

/// <summary>A clause as a text and as a tree (WhenClauseEditor). The grammar is the core's.</summary>
internal sealed partial class WhenEditor : UserControl
{
    private readonly IReadOnlyList<string> variables;
    private readonly TextBox text;
    private readonly ContentPresenter tree = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private readonly TextBlock problem = Kit.Text(Texts.When_Help, 12, "ErrorText").Shown(false);
    private WhenItem? root;
    private bool valid = true, writing;

    public WhenEditor(string clause, IReadOnlyList<string> variables)
    {
        this.variables = variables;
        IsTabStop = false;
        text = Fields.Text(clause, Texts.Keys_Always, double.NaN, mono: true, label: Texts.When_Expression).Id("fd.when.text");
        text.FontSize = 12;
        text.TextChanged += (_, _) => { if (!writing) Read(); };
        Content = Kit.Column(12,
            Kit.Line(6, ("*", Kit.Text(Texts.Keys_When, 14, "SettingsStrong", FontWeights.Medium).Heading(2)), ("Auto", Small(Texts.When_Condition, () => Add(Condition()))), ("Auto", Small(Texts.When_Group, () => Add(Group(Condition()))))),
            Kit.Column(4, text, problem), tree).With(c => { c.Width = 544; c.Padding = new Thickness(16); });
        Read();
    }

    /// <summary>The clause in its normal form, or null while the text is not one.</summary>
    public string? Result => valid ? Rust.WhenParse(text.Text).text : null;

    private WhenItem Condition() => new(false, variables.Count > 0 ? variables[0] : "terminalFocus", false, "and", []);

    private static WhenItem Group(params WhenItem[] children) => new(false, "", true, "and", [.. children]);

    private void Read()
    {
        var c = Rust.WhenParse(text.Text);
        valid = c.valid;
        problem.Shown(!valid);
        if (valid) root = c.root;
        Draw();
    }

    /// <summary>The tree changed: its text follows.</summary>
    private void Set(WhenItem? next)
    {
        root = next;
        writing = true;
        text.Text = Rust.WhenText(root);
        writing = false;
        valid = true;
        problem.Shown(false);
        Draw();
    }

    private void Add(WhenItem item) => Set(root is null ? item : root is { isGroup: true, negated: false } ? root with { children = [.. root.children, item] } : Group(root, item));

    private void Draw() => tree.Content = !valid ? Kit.Text(Texts.When_FixFirst, 12, "SettingsMuted", wrap: true) : root is null ? null : Item(root, true, Set);

    /// <param name="put">Puts the changed item in its place; null takes it out.</param>
    private FrameworkElement Item(WhenItem item, bool top, Action<WhenItem?> put)
    {
        var not = new SoftButton { MinHeight = 24, CornerRadius = new CornerRadius(6), Padding = new Thickness(7, 0, 7, 0), Content = Kit.Text(Texts.When_Not, 12, "SettingsStrong", FontWeights.Medium) }
            .Colors(item.negated ? "SettingsSwitchOnSoft" : "SettingsKbd", "Fg06").Does(() => put(item with { negated = !item.negated }))
            .Named(item.isGroup ? Texts.When_NegateGroup : Texts.When_Negate.Fill(("name", item.name))).State(item.negated ? Texts.Contents_On : Texts.Contents_Off);
        var remove = SoftButton.OfIcon(AppIcon.Minus, top ? Texts.When_Clear : item.isGroup ? Texts.When_RemoveGroup : Texts.When_RemoveCondition, () => put(null), 24, 14, "SettingsMuted");
        if (!item.isGroup)
        {
            var names = variables.Contains(item.name) ? variables : [.. variables, item.name];
            var pick = Fields.Picker(item.name, [.. names.Select(v => new PickerOption(v, v))], v => put(item with { name = v }), Texts.When_Condition, segmented: false);
            pick.MinWidth = 300;
            return Kit.Box(Kit.Line(6, ("Auto", not), ("*", pick), ("Auto", remove)), "SettingsKbdHalf", radius: 8, padding: new Thickness(6));
        }
        var op = Fields.Picker(item.op, [new("and", Texts.When_And), new("or", Texts.When_Or)], v => put(item with { op = v }), segmented: false);
        var body = Kit.Column(8, Kit.Line(6, ("Auto", not), ("Auto", op), ("Auto", Small(Texts.When_Condition, () => put(item with { children = [.. item.children, Condition()] }))),
            ("Auto", Small(Texts.When_Group, () => put(item with { children = [.. item.children, Group(Condition())] }))), ("*", remove.With(b => b.HorizontalAlignment = HorizontalAlignment.Right))));
        for (var i = 0; i < item.children.Count; i++)
        {
            var at = i;
            body.Children.Add(Item(item.children[i], false, next =>
            {
                var list = item.children.ToList();
                if (next is null) list.RemoveAt(at); else list[at] = next;
                put(item with { children = list });
            }).Pad(10, 0, 0, 0));
        }
        return Kit.Box(body, "SettingsKbdHalf", "SettingsFieldBorder", 8, new Thickness(8));
    }

    private static SoftButton Small(string title, Action click) => SoftButton.Action(title, click, height: 24, icon: AppIcon.Add);
}
