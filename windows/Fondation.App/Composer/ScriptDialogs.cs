using Fondation.App.ChatViews;
using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;

namespace Fondation.App.Composer;

/// <summary>The dialogs of the composer, by their id in the overlays.</summary>
public static class ComposerDialogs
{
    /// <summary>Argument: the project and the action to change (<see cref="ScriptRequest"/>).</summary>
    public const string Action = "composer.action", Approval = "composer.approval";
}

/// <param name="Script">Null: a new one.</param>
public sealed record ScriptRequest(string ProjectId, ProjectScript? Script = null);

/// <summary>The commands of a project that wait for an answer.</summary>
internal sealed record ApprovalRequest(string Project, IReadOnlyList<string> Commands, TaskCompletionSource<bool> Answer);

/// <summary>"Add Action": a command of the project with its key and its preview (AddProjectScriptSheet).</summary>
internal sealed partial class ScriptDialog : UserControl
{
    public ScriptDialog(AppServices services, ProjectScripts scripts, ScriptRequest request, Action close)
    {
        IsTabStop = false;
        var before = request.Script;
        var name = Fields.Text(before?.Name ?? "", Texts.Script_NameHint, double.NaN, label: Texts.Script_Name).Id("fd.script.name");
        var command = Fields.Area(before?.Command ?? "", "", 90, Texts.Script_Command, mono: true).With(b => b.FontSize = 12.5).Id("fd.script.command");
        var preview = Fields.Text(before?.PreviewUrl ?? "", "http://localhost:3000", double.NaN, label: Texts.Script_Preview).Id("fd.script.preview");
        var keys = new ShortcutField(services, before?.Keybinding);
        var auto = new CheckBox { Content = Kit.Text(Texts.Script_OnWorktree, 13, "Fg"), IsChecked = before?.RunOnWorktreeCreate == true, MinHeight = 28 }.Id("fd.script.onWorktree");
        var save = DialogCard.Button(Texts.Script_Save, () => { }, true).Id("fd.script.save");
        bool Ready() => name.Text.Trim().Length > 0 && command.Text.Trim().Length > 0;
        void Save()
        {
            if (!Ready()) return;
            var url = preview.Text.Trim();
            scripts.Put(request.ProjectId, new ProjectScript(before?.Id ?? ProjectScript.NewId(), name.Text.Trim(), command.Text.Replace('\r', '\n'))
            {
                Keybinding = keys.Value, PreviewUrl = url.Length > 0 ? url : null, RunOnWorktreeCreate = auto.IsChecked == true,
            });
            close();
        }
        save.Does(Save);
        void Check() => save.IsEnabled = Ready();
        name.TextChanged += (_, _) => Check();
        command.TextChanged += (_, _) => Check();
        Check();
        var optional = Kit.Column(6, Kit.Row(4, Kit.Text(Texts.Script_Preview, 12.5, "Fg", FontWeights.Medium), Kit.Text(Texts.Script_Optional, 12, "FgMuted")), preview);
        StackPanel Field(string label, UIElement field) => Kit.Column(5, Kit.Text(label, 12.5, "Fg", FontWeights.Medium), field);
        var card = DialogCard.Of(before is null ? Texts.Script_Add : Texts.Script_Edit, "", "fd.script", Field(Texts.Script_Name, name), Field(Texts.Script_Keys, keys), Field(Texts.Script_Command, command), optional, auto,
            DialogCard.Foot(null, DialogCard.Button(Texts.Setting_Cancel, close), save));
        card.Width = 460;
        ((StackPanel)card.Child).Spacing = 14;
        // Enter makes a new line in the command.
        name.KeyDown += (_, e) => { if (e.Key == Windows.System.VirtualKey.Enter) { Save(); e.Handled = true; } };
        Content = card;
    }
}

/// <summary>A shortcut that is recorded: a click, then the keys. Escape gives up, Backspace and Delete clear it (KeybindingRecorderField).</summary>
internal sealed partial class ShortcutField : UserControl
{
    private readonly AppServices services;
    private readonly TextBlock words = Kit.Text("", 13, "FgMuted");
    private readonly SoftButton button, clear;
    private bool recording;

    public ShortcutField(AppServices services, string? value)
    {
        (this.services, Value) = (services, value);
        IsTabStop = false;
        button = new SoftButton { MinHeight = 28, CornerRadius = new CornerRadius(6), Padding = new Thickness(8, 0, 8, 0), HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left, Content = words }.Does(() => Record(!recording)).Id("fd.script.keys");
        clear = SoftButton.OfIcon(AppIcon.Close, Texts.Script_ClearKeys, () => { Value = null; Draw(); }, 24, 10).Id("fd.script.keys.clear");
        Content = Kit.Line(6, ("*", button), ("Auto", clear));
        Unloaded += (_, _) => Record(false);
        LostFocus += (_, _) => { if (recording && !button.FocusState.HasFlag(FocusState.Keyboard) && !button.FocusState.HasFlag(FocusState.Pointer) && !button.FocusState.HasFlag(FocusState.Programmatic)) Record(false); };
        // The key router gives a key without Ctrl or Alt no name: these two are read here, before it.
        button.PreviewKeyDown += (_, e) =>
        {
            if (!recording || e.Key is not (Windows.System.VirtualKey.Back or Windows.System.VirtualKey.Delete)) return;
            e.Handled = true;
            Value = null;
            Record(false);
        };
        Draw();
    }

    /// <summary>As the key map writes it, null without one.</summary>
    public string? Value { get; private set; }

    private void Record(bool on)
    {
        if (on == recording) return;
        recording = on;
        services.KeyCapture = on ? Capture : null;
        Draw();
    }

    private bool Capture(string? shortcut, bool escape)
    {
        if (escape) { Record(false); return true; }
        // Shift alone is no shortcut.
        if (shortcut is null || !(shortcut.Contains("ctrl+") || shortcut.Contains("alt+"))) return true;
        Value = shortcut;
        Record(false);
        return true;
    }

    private void Draw()
    {
        var label = Value is { } v ? Rust.KeybindingLabel(v) : Texts.Script_Record;
        words.Text = recording ? Texts.Script_Press : label;
        words.Foreground = Tokens.Brush(recording ? "Working" : Value is null ? "FgMuted" : "Fg");
        button.Colors("SettingsField", "Fg04", recording ? "Working" : "SettingsFieldBorder").Named($"{Texts.Script_Keys}: {words.Text}");
        clear.Shown(Value is not null && !recording);
    }
}

/// <summary>"Let this project run its worktree commands?" (WorktreeLayoutApprovalOverlay). Closed in any other way, it says no.</summary>
internal sealed partial class CommandApproval : UserControl
{
    public CommandApproval(ApprovalRequest request, Action close)
    {
        IsTabStop = false;
        void Answer(bool ok)
        {
            request.Answer.TrySetResult(ok);
            close();
        }
        var words = Kit.Text("", 13, "FgMuted", wrap: true);
        var (before, after) = (Texts.Approve_Detail.Split("{source}")[0], Texts.Approve_Detail.Split("{source}")[1]);
        words.Inlines.Add(new Run { Text = request.Project, FontWeight = FontWeights.Medium, Foreground = Tokens.Brush("Fg") });
        words.Inlines.Add(new Run { Text = before });
        words.Inlines.Add(new Run { Text = Texts.Approve_Source, FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Cascadia Mono, Consolas"), FontSize = 12.5 });
        words.Inlines.Add(new Run { Text = after });
        var commands = Kit.Column(8);
        foreach (var c in request.Commands)
        {
            commands.Children.Add(Kit.Box(Kit.Column(3, Kit.Text(Texts.Approve_When, 12, "FgMuted", wrap: true), Kit.Text(c, 12.5, "Fg", wrap: true, mono: true).With(t => t.IsTextSelectionEnabled = true)), "Fg04", radius: 8, padding: new Thickness(10)));
        }
        var card = DialogCard.Of(Texts.Approve_Title, "", "fd.approve", words, new ScrollViewer { Content = commands, MaxHeight = 320 },
            DialogCard.Foot(null, DialogCard.Button(Texts.Setting_Cancel, () => Answer(false)).Id("fd.approve.cancel"), DialogCard.Button(Texts.Approve_Yes, () => Answer(true), true).Id("fd.approve.yes")));
        card.Width = 560;
        ((StackPanel)card.Child).Spacing = 14;
        Content = card.Submits(() => Answer(true));
        Unloaded += (_, _) => request.Answer.TrySetResult(false);
    }
}
