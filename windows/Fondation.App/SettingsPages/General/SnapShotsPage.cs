using System.Runtime.InteropServices;
using Fondation.App.Controls;
using Fondation.App.Platform;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.SettingsPages;

/// <summary>Settings > SnapShots (SnapshotsSettingsPage). Windows asks for no permission: the step "Access" is a test capture.</summary>
public sealed partial class SnapShotsPage : UserControl
{
    private readonly AppServices services;
    private readonly SnapShots snap;
    private readonly ContentPresenter setup = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private SnapShortcut? candidate;
    private string? check;
    private bool recording, removed, testing;
    private string testError = "";

    /// <summary>The step of the open setup: "", "access" or "shortcut".</summary>
    private string step = "";

    public SnapShotsPage(AppServices services)
    {
        this.services = services;
        snap = services.SnapShots!;
        IsTabStop = false;
        this.While(() => snap.Changed += Draw, () => { snap.Changed -= Draw; if (step.Length == 0) Stop(); });
        Draw();
    }

    private SnapShortcut Shown => candidate ?? snap.Shortcut;
    private bool Different => candidate is not null && candidate.Spec != snap.Shortcut.Spec;

    /// <summary>The command of the app that has this key already.</summary>
    private string? Conflict => candidate is null || candidate.IsPair || candidate.IsNone ? null
        : services.Keys.List.FirstOrDefault(k => k.shortcut == candidate.Spec) is { } hit ? Rust.KeybindingTitle(hit.command, []) : null;

    private string Status => !snap.IsOn ? Texts.Snap_TurnOn : snap.LastError.Length > 0 ? snap.LastError : !snap.IsVerified ? Texts.Snap_SetUp : snap.Ready ? Texts.Snap_Ready : Texts.Snap_FinishShortcut;

    private string ShortcutStatus => recording ? Texts.Snap_PressEsc : removed ? Texts.Snap_Removed
        : candidate is { IsNone: false } c && c.Spec == snap.Shortcut.Spec ? Texts.Snap_AlreadySet
        : Conflict is { } command ? Texts.Snap_Conflict.Fill(("command", command))
        : Different ? check ?? Texts.Snap_ReadyToSave
        : check ?? (snap.ShortcutError.Length > 0 ? snap.ShortcutError : !snap.IsOn ? Texts.Snap_EnableFirst : snap.Captured ? Texts.Snap_Ready : snap.Shortcut.IsNone ? "" : Texts.Snap_Use.Fill(("label", snap.Shortcut.Label)));

    private void Draw()
    {
        var rows = new Rows(services);
        var on = snap.IsOn;
        var toggle = Fields.Switch(on || step.Length > 0, v =>
        {
            if (!v) services.Prefs.Set(SnapShots.Enabled, false);
            else if (snap.IsVerified) services.Prefs.Set(SnapShots.Enabled, true);
            else Setup("access");
        }, Texts.Snap_Enable).Id("fd.settings.snap.enable");
        var section = new SettingsSection(Texts.Snap_Title)
        {
            Under(new SettingsRow(Texts.Snap_Title, Texts.Snap_Detail, Kit.Row(8, on && !snap.IsVerified ? SoftButton.Action(Texts.Snap_Manage, () => Setup("access"), height: 24).Id("fd.settings.snap.setup") : null, toggle)), Status),
        };
        if (on)
        {
            section.Add(rows.Switch(SnapShots.WithText, Texts.Snap_Text, Texts.Snap_TextDetail, Texts.Snap_TextName));
            section.Add(Under(new SettingsRow(Texts.Snap_Shortcut, Texts.Snap_ShortcutDetail, Kit.Row(6, Recorder(), Different
                ? Kit.Row(6, SoftButton.Action(Texts.Servers_Save, Save, prominent: true, height: 24).With(b => b.IsEnabled = Conflict is null && check is null).Id("fd.settings.snap.save"),
                    SoftButton.Action(Texts.Setting_Cancel, () => { Stop(); candidate = null; check = null; Draw(); }, height: 24))
                : snap.Shortcut.IsNone ? null : SoftButton.Action(Texts.Snap_RemoveShortcut, () => { removed = true; services.Prefs.Set(SnapShortcut.Key, SnapShortcut.None.Json); }, height: 24))), ShortcutStatus));
            section.Add(new SettingsRow(Texts.Snap_Sound, Texts.Snap_SoundDetail, Rows.Live(rows.Text(SnapShots.Sound), SoundMenu)));
            section.Add(rows.Switch(SnapShots.FlashKey, Texts.Snap_Flash, Texts.Snap_FlashDetail, Texts.Snap_FlashName));
            section.Add(rows.Switch(SnapShots.Animations, Texts.Snap_Animation, Texts.Snap_AnimationDetail, Texts.Snap_AnimationName));
        }
        Content = section.Id(SettingsSearch.Anchor("Capture a window"));
        if (step.Length > 0) setup.Content = Step();
    }

    private static StackPanel Under(SettingsRow row, string line) => Kit.Column(0, row, line.Length == 0 ? null
        : Kit.Text(line, 12.5, "SettingsMuted", wrap: true).Pad(12, 0, 12, 10).With(t => Microsoft.UI.Xaml.Automation.AutomationProperties.SetLiveSetting(t, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite)));

    private static SoftButton SoundMenu(string now, Action<string> set)
    {
        var name = now switch { "off" => Texts.Snap_Off, "camera-shutter" => Texts.Snap_Click, _ => Texts.Snap_Whoosh };
        var button = (SoftButton)Rows.Wide(Fields.Dropdown(Kit.Text(name, 14, "SettingsStrong"), Texts.Snap_SoundName.Fill(("name", now is "off" or "camera-shutter" ? name : Texts.Snap_WhooshName))), 170);
        button.Click += (_, _) =>
        {
            var menu = new MenuFlyout();
            foreach (var (id, title) in new[] { ("off", Texts.Snap_Off), ("soft-pop", Texts.Snap_Whoosh), ("camera-shutter", Texts.Snap_Click) })
            {
                var i = new ToggleMenuFlyoutItem { Text = title, IsChecked = id == now };
                i.Click += (_, _) => { now = id; set(id); ((TextBlock)((Grid)button.Content).Children[0]).Text = title; };
                menu.Items.Add(i);
            }
            menu.Items.Add(new MenuFlyoutSeparator());
            foreach (var (id, title) in new[] { ("soft-pop", Texts.Snap_PlayWhoosh), ("camera-shutter", Texts.Snap_PlayClick) })
            {
                var i = new MenuFlyoutItem { Text = title };
                i.Click += (_, _) => CaptureEffects.Play(id);
                menu.Items.Add(i);
            }
            menu.ShowAt(button);
        };
        return button;
    }

    // ---- The recording ----

    private SoftButton Recorder()
    {
        UIElement face = recording ? Kit.Text(Texts.Snap_Press, 13, "SettingsStrong") : Shown.IsNone ? Kit.Text(Texts.Snap_ChangeShortcut, 13, "SettingsStrong") : new KeyCaps(Shown.Caps);
        return new SoftButton { MinHeight = 28, Padding = new Thickness(8, 0, 8, 0), CornerRadius = new CornerRadius(8), Content = face }.Colors("SettingsFill", "SettingsFillHover")
            .Named(recording ? Texts.Snap_Press : Shown.IsNone ? Texts.Snap_ChangeName : Texts.Snap_RecordName.Fill(("label", Shown.Label)), "fd.settings.snap.record").Does(() => { if (recording) { Stop(); Draw(); } else Record(); });
    }

    private void Record()
    {
        (check, removed, recording) = (null, false, true);
        snap.Suspended = true;
        services.KeyCapture = (shortcut, escape) =>
        {
            if (escape) { candidate = null; Stop(); Draw(); return true; }
            if (GetAsyncKeyState(0xA0) < 0 && GetAsyncKeyState(0xA1) < 0) { Finish(SnapShortcut.BothShift); return true; }
            // A modifier alone: the rest of the combination comes.
            if (shortcut is null) return true;
            // Without a modifier the key would be lost for every program.
            if (!shortcut.Contains('+') || shortcut == "+") { check = Texts.Snap_NeedsModifier; Draw(); return true; }
            Finish(new SnapShortcut(shortcut));
            return true;
        };
        Draw();
    }

    private void Finish(SnapShortcut made)
    {
        Stop();
        candidate = made;
        check = snap.Check(made);
        Draw();
    }

    private void Stop()
    {
        if (!recording) return;
        recording = false;
        services.KeyCapture = null;
        snap.Suspended = false;
    }

    private void Save()
    {
        if (candidate is not { } made || Conflict is not null) return;
        var before = snap.Shortcut;
        services.Prefs.Set(SnapShortcut.Key, made.Json);
        snap.Apply();
        if (snap.ShortcutError.Length > 0)
        {
            // The shortcut before stays in use.
            check = Texts.Snap_SaveFailed.Fill(("error", snap.ShortcutError));
            services.Prefs.Set(SnapShortcut.Key, before.Json);
        }
        else (candidate, check) = (null, null);
        Draw();
    }

    // ---- The setup ----

    private void Setup(string at)
    {
        step = at;
        testError = "";
        setup.Content = Step();
        Sheets.Show(services, close => new Border { Child = setup }.With(b => b.Unloaded += (_, _) =>
        {
            b.Child = null;
            step = "";
            Stop();
            Draw();
        }));
        Draw();
    }

    private void Close() => services.Shell.Overlays.Close("settings.sheet");

    private FrameworkElement Step()
    {
        var first = step == "access";
        Border Chip(string text, bool on) => Kit.Box(Kit.Text(text, 12, on ? "SettingsStrong" : "SettingsMuted", FontWeights.Medium), on ? "SettingsFillStrong" : null, radius: 11, padding: new Thickness(8, 3, 8, 3));
        var strip = Kit.Row(4, Chip(Texts.Snap_Access, first), Kit.Icon(AppIcon.Next, 12, "SettingsMuted"), Chip(Texts.Snap_Shortcut, !first));
        TextBlock Head(string text) => Kit.Text(text, 14, "SettingsStrong", FontWeights.Medium);
        TextBlock Words(string text, string brush = "SettingsMuted") => Kit.Text(text, 13, brush, wrap: true);
        UIElement body;
        SoftButton go;
        if (first)
        {
            var done = snap.IsVerified;
            body = Kit.Column(10, Head(done ? Texts.Snap_CaptureReady : Texts.Snap_Allow), Words(done ? Texts.Snap_Next : Texts.Snap_AllowDetail),
                Kit.Box(Kit.Line(8, ("*", Kit.Column(2, Kit.Text(Texts.Snap_WindowCapture, 14, "SettingsStrong"), Words(Texts.Snap_WindowCaptureDetail))),
                    ("Auto", done ? Kit.Icon(AppIcon.CheckCircle, 16, "Done").Named(Texts.Snap_Allowed.Fill(("title", Texts.Snap_WindowCapture))) : null)), "SettingsFill", radius: 8, padding: new Thickness(12)),
                testError.Length == 0 ? null : Kit.Column(2, Head(Texts.Snap_TryAgainTitle), Words(testError, "ErrorText")));
            go = SoftButton.Action(testing ? Texts.Snap_Working : testError.Length > 0 ? Texts.Snap_TryAgain : Texts.Snap_Test, () => _ = TestAsync(), prominent: true).With(b => b.IsEnabled = !testing);
        }
        else
        {
            body = Kit.Column(10, Head(Texts.Snap_Choose), Words(Texts.Snap_ChooseDetail), Recorder().With(r => r.HorizontalAlignment = HorizontalAlignment.Left), Words(ShortcutStatus), Words(Texts.Snap_ChooseHint));
            go = SoftButton.Action(Different ? Texts.Snap_SaveFinish : Texts.About_Done, () => { if (Different) Save(); if (check is null) Close(); }, prominent: true).With(b => b.IsEnabled = !Different || (Conflict is null && check is null));
        }
        return Sheets.Frame(480, Texts.Snap_SetupTitle, "", Kit.Column(16, strip, body), first ? null : SoftButton.Action(Texts.Snap_Back, () => { step = "access"; Draw(); }),
            SoftButton.Action(snap.IsVerified ? Texts.Snap_Close : Texts.Snap_Later, Close), go.Id("fd.settings.snap.go"));
    }

    private async Task TestAsync()
    {
        testing = true;
        Draw();
        var ok = await snap.CaptureAsync(own: true);
        testing = false;
        testError = ok ? "" : snap.LastError.Length > 0 ? Texts.Snap_TestFailed.Fill(("error", snap.LastError)) : Texts.Snap_TestFailedPlain;
        if (ok)
        {
            services.Prefs.Set(SnapShots.Enabled, true);
            step = "shortcut";
        }
        Draw();
    }

    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
}
