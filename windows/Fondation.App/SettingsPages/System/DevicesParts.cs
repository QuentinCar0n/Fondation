using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using uniffi.fondation_client_core;

namespace Fondation.App.SettingsPages;

/// <summary>
/// Settings > Devices, its parts of this list: the hosts and the Macs over SSH. The area browser has the page and its
/// switches; it registers its own and puts these parts in it.
/// </summary>
public sealed partial class DevicesParts : UserControl
{
    public DevicesParts(AppServices services)
    {
        IsTabStop = false;
        Content = Kit.Column(0, new Rows(services).ScopeBar("devices"), new DeviceHostsSection(services));
    }
}

/// <summary>Simlock gateways and Expo accounts the machine takes devices from (SettingsDeviceHosts.swift).</summary>
public sealed partial class DeviceHostsSection : UserControl
{
    private readonly AppServices services;
    private readonly DeviceHostList model;

    public DeviceHostsSection(AppServices services)
    {
        this.services = services;
        model = new DeviceHostList(services);
        IsTabStop = false;
        this.While(() => { model.Changed += Draw; _ = model.LoadAsync(); }, () => model.Changed -= Draw);
        new Rows(services).OnPref(this, k => k == "pref.labs.simlock", Draw);
        Draw();
    }

    private string Machine => services.Core.Shell?.EnvironmentName is { Length: > 0 } n ? n : Texts.Daemon_ThisPc;

    private void Draw()
    {
        var lab = services.Prefs.Bool("pref.labs.simlock");
        var add = SoftButton.Action(Texts.DevHost_Add, height: 24, icon: AppIcon.Add, trailing: AppIcon.Expand).Named(Texts.DevHost_AddName, "fd.settings.hosts.add").Tip(lab ? "" : Texts.DevHost_LabTip);
        add.Click += (_, _) =>
        {
            var simlock = new MenuFlyoutItem { Text = Texts.DevHost_AddSimlock, IsEnabled = lab };
            simlock.Click += (_, _) => Edit(new("simlock"), true);
            var expo = new MenuFlyoutItem { Text = Texts.DevHost_AddExpo };
            expo.Click += (_, _) => Edit(new("expo"), true);
            new MenuFlyout { Items = { simlock, expo } }.ShowAt(add);
        };
        var section = new SettingsSection(Texts.DevHost_Title, accessory: add);
        if (model.List.Count == 0) section.Add(new SettingsRow(Texts.DevHost_None, Texts.DevHost_NoneDetail.Fill(("name", Machine))));
        foreach (var h in model.List)
        {
            section.Add(new SettingsRow(h.Title, (h.IsExpo ? Texts.DevHost_Expo : Texts.DevHost_Simlock).Fill(("summary", h.Summary)), Kit.Row(6,
                Fields.Switch(h.Enabled, v => _ = model.PutAsync(h with { Enabled = v }), Texts.DevHost_Use.Fill(("label", h.Title))),
                SoftButton.OfIcon(AppIcon.Edit, Texts.DevHost_Edit.Fill(("label", h.Title)), () => Edit(h, false), rest: "SettingsMuted"),
                SoftButton.OfIcon(AppIcon.Delete, Texts.DevHost_Remove.Fill(("label", h.Title)), rest: "ToneDanger")
                    .Confirm(Texts.DevHost_RemoveTitle.Fill(("label", h.Title)), Texts.DevHost_RemoveMessage, () => _ = model.RemoveAsync(h.Id), Texts.DevHost_RemoveButton, true))));
        }
        Content = section;
    }

    private static StackPanel Number(string title, int value, int least, int most, Action<int> set)
    {
        // What is out of range is told under the fields, not changed while it is typed.
        var box = Fields.Text(value.ToString(), "", 90, label: title);
        box.TextChanged += (_, _) => set(int.TryParse(box.Text.Trim(), out var n) ? n : -1);
        return Kit.Column(4, Kit.Text(title, 12, "SettingsMuted", FontWeights.Medium), box, Kit.Text($"{least}\u2013{most}", 11, "SettingsMuted"));
    }

    private void Edit(DeviceHostEntry start, bool isNew) => Sheets.Show(services, close => start.IsExpo ? Expo(start, isNew, close) : Simlock(start, isNew, close));

    private FrameworkElement Simlock(DeviceHostEntry h, bool isNew, Action close)
    {
        var typed = "";
        var problem = Sheets.Problem();
        var summary = DiagnosticsSheet.Muted(h.Summary);
        void Set(DeviceHostEntry next) { h = next; summary.Text = h.Summary; }
        var label = Fields.Text(h.Label, Texts.DevHost_LabelExample, double.NaN, label: Texts.DevHost_Label).Id("fd.settings.hosts.label").With(b => b.TextChanged += (_, _) => Set(h with { Label = b.Text }));
        var origin = Fields.Text(h.Origin, "https://gateway.example.ts.net:4700", double.NaN, mono: true, label: Texts.DevHost_Origin).Id("fd.settings.hosts.origin").With(b => b.TextChanged += (_, _) => Set(h with { Origin = b.Text }));
        var token = HostDetails.Secret(double.NaN, h.AgentToken.Length > 0 ? Texts.DevHost_TokenSaved : Texts.DevHost_Token, Texts.DevHost_Token);
        token.PasswordChanged += (_, _) => typed = token.Password.Trim();
        SoftButton? clear = null;
        clear = h.AgentToken.Length == 0 ? null : SoftButton.OfIcon(AppIcon.Close, Texts.DevHost_TokenClear, () => { h = h with { AgentToken = "" }; token.PlaceholderText = Texts.DevHost_Token; clear!.Shown(false); }, 24, 12, "SettingsMuted");
        return Sheets.Frame(460, isNew ? Texts.DevHost_AddSimlock : Texts.DevHost_EditSimlock, Texts.DevHost_SimlockHelp, Kit.Column(14, DiagnosticsSheet.Muted(Texts.DevHost_From.Fill(("name", Machine))),
            Sheets.Field(Texts.DevHost_Label, label), Sheets.Field(Texts.DevHost_Origin, origin), Sheets.Field(Texts.DevHost_Token, Kit.Line(6, ("*", token), ("Auto", clear))),
            Kit.Row(16, Number(Texts.DevHost_Devices, h.MaxLeases, 1, 20, n => Set(h with { MaxLeases = n })), Number(Texts.DevHost_Lease, h.MaxLeaseMinutes, 5, 480, n => Set(h with { MaxLeaseMinutes = n }))), summary, problem),
            SoftButton.Action(Texts.Setting_Cancel, close), SoftButton.Action(isNew ? Texts.DevHost_Add : Texts.DevHost_Save, () =>
            {
                if (h.Problem() is { } wrong) { problem.Say(wrong); return; }
                _ = model.PutAsync(h with { Label = h.Label.Trim(), Origin = h.Origin.Trim().TrimEnd('/'), AgentToken = typed.Length > 0 ? typed : h.AgentToken });
                close();
            }, prominent: true).Id("fd.settings.hosts.save"));
    }

    private FrameworkElement Expo(DeviceHostEntry h, bool isNew, Action close)
    {
        var typed = "";
        var problem = Sheets.Problem();
        var summary = DiagnosticsSheet.Muted(h.Summary);
        void Set(DeviceHostEntry next) { h = next; summary.Text = h.Summary; }
        var label = Fields.Text(h.Label, "Expo", double.NaN, label: Texts.DevHost_Label).With(b => b.TextChanged += (_, _) => Set(h with { Label = b.Text }));
        var token = HostDetails.Secret(double.NaN, h.ExpoToken.Length > 0 ? Texts.DevHost_TokenSaved : Texts.DevHost_Optional, Texts.DevHost_ExpoToken);
        token.PasswordChanged += (_, _) => typed = token.Password.Trim();
        var who = Kit.Text(Texts.DevHost_CheckFirst, 12, "SettingsMuted", wrap: true);
        var projects = new ContentPresenter { HorizontalAlignment = HorizontalAlignment.Left };
        void Projects(ExpoAccount? account)
        {
            List<PickerOption> options = [new("", Texts.DevHost_ThreadProject), .. (account?.Apps ?? []).Select(a => new PickerOption(a.Id, a.Name))];
            var picker = Rows.Wide(Fields.Picker(h.AppId ?? "", options, v => h = h with { AppId = v.Length == 0 ? null : v }, Texts.DevHost_Project, false), 300);
            ((Control)picker).IsEnabled = account is { Error.Length: 0 };
            projects.Content = picker;
        }
        Projects(null);
        SoftButton? check = null;
        check = SoftButton.Action(Texts.DevHost_Check, async () =>
        {
            check!.IsEnabled = false;
            (who.Text, who.Foreground) = (Texts.DevHost_Checking, Tokens.Brush("SettingsMuted"));
            var account = await ExpoAccount.CheckAsync(typed.Length > 0 ? typed : h.ExpoToken);
            check.IsEnabled = true;
            who.Text = account.Error.Length > 0 ? account.Error : account.Source switch
            {
                "settings" => Texts.DevHost_SignedHere.Fill(("name", account.Name)), "env" => Texts.DevHost_SignedEnv.Fill(("name", account.Name), ("machine", Machine)), _ => Texts.DevHost_SignedLogin.Fill(("name", account.Name), ("machine", Machine)),
            };
            if (account.Error.Length > 0) who.Foreground = Tokens.Brush("ErrorText");
            Projects(account);
        });
        return Sheets.Frame(500, isNew ? Texts.DevHost_AddExpo : Texts.DevHost_EditExpo, Texts.DevHost_ExpoHelp, Kit.Column(14, Sheets.Field(Texts.DevHost_Label, label),
            Sheets.Field(Texts.DevHost_Access, Kit.Line(8, ("*", token), ("Auto", check))), who, Sheets.Field(Texts.DevHost_Project, projects), DiagnosticsSheet.Muted(Texts.DevHost_Bill),
            Kit.Row(16, Number(Texts.DevHost_SessionsAtOnce, h.MaxConcurrentSessions, 1, 20, n => Set(h with { MaxConcurrentSessions = n })), Number(Texts.DevHost_SessionMinutes, h.MaxSessionMinutes, 5, 115, n => Set(h with { MaxSessionMinutes = n })),
                Number(Texts.DevHost_IdleMinutes, h.IdleMinutes, 1, 60, n => Set(h with { IdleMinutes = n }))), summary, problem),
            SoftButton.Action(Texts.Setting_Cancel, close), SoftButton.Action(isNew ? Texts.DevHost_Add : Texts.DevHost_Save, () =>
            {
                if (h.Problem() is { } wrong) { problem.Say(wrong); return; }
                _ = model.PutAsync(h with { Label = h.Label.Trim() is { Length: > 0 } l ? l : "Expo", ExpoToken = typed.Length > 0 ? typed : h.ExpoToken });
                close();
            }, prominent: true).Id("fd.settings.hosts.save"));
    }
}

/// <summary>Beside a source <c>ssh://</c>: its key, and a test of the connection (SettingsW3Devices.swift). For the list of the area browser.</summary>
public sealed partial class SshSourceCheck : UserControl
{
    public SshSourceCheck(AppServices services, string source)
    {
        IsTabStop = false;
        var key = DeviceSync.IdentityPref + source;
        var busy = false;
        string? error = null;
        var passed = false;
        void Draw()
        {
            var identity = services.Prefs.Text(key);
            var file = SoftButton.Action(identity.Length == 0 ? Texts.SshCheck_File : Path.GetFileName(identity), async () =>
            {
                if (await services.PickFileAsync() is not { } path) return;
                services.Prefs.Set(key, path);
                (error, passed) = (null, false);
                Draw();
            }, height: 24).Named(Texts.SshCheck_File).Tip(identity);
            UIElement? state = null;
            if (busy) state = Kit.Row(6, new ProgressRing { Width = 12, Height = 12, MinWidth = 0, MinHeight = 0 }, Kit.Text(Texts.SshCheck_Testing, 12, "SettingsMuted"));
            else if (passed) state = Kit.Text(Texts.SshCheck_Passed.Fill(("host", SshSource.Read(source)?.Host ?? source)), 12, "Done");
            else if (error is not null)
            {
                var show = SoftButton.Action(Texts.SshCheck_Show, destructive: true, height: 24);
                show.Click += (_, _) => new Flyout { Placement = FlyoutPlacementMode.Bottom, Content = Kit.Text(error, 11, "SettingsStrong", wrap: true, mono: true).With(t => { t.IsTextSelectionEnabled = true; t.MaxWidth = 420; }) }.ShowAt(show);
                state = show;
            }
            Content = Kit.Row(8, file, state, busy ? null : SoftButton.Action(Texts.SshCheck_Test, () => _ = Test(), height: 24));
        }
        async Task Test()
        {
            if (SshSource.Read(source) is not { } ssh) return;
            busy = true;
            Draw();
            var identity = services.Prefs.Text(key);
            error = await Task.Run(() => ssh.Check(identity));
            (busy, passed) = (false, error is null);
            Draw();
        }
        Draw();
    }
}

/// <summary>The devices other machines list, seen only (DeviceHosts.swift). For the panel of the devices, of the area browser.</summary>
internal sealed partial class RemoteDeviceList : UserControl
{
    public RemoteDeviceList(IReadOnlyList<DeviceHost> hosts, Action<DeviceHost> retry)
    {
        IsTabStop = false;
        var column = new StackPanel { Spacing = 14, Padding = new Thickness(0, 14, 0, 0) };
        foreach (var h in hosts)
        {
            var list = new StackPanel();
            foreach (var d in h.devices)
            {
                if (list.Children.Count > 0) list.Children.Add(Kit.Rule("SettingsRowDivider"));
                var state = d.state == "Booted" ? Texts.DevHost_Running : Texts.DevHost_Stopped;
                list.Children.Add(Kit.Line(12, ("Auto", Kit.Box(Kit.Icon(AppIcon.Device, 15, "SettingsMuted"), null, "SettingsHairline", 7).With(b => { b.Width = b.Height = 30; })),
                    ("*", Kit.Column(1, Kit.Text(d.name, 14, "SettingsStrong"), Kit.Text($"{h.label} · {d.runtime} · {state}", 12, "SettingsMuted")).With(c => c.VerticalAlignment = VerticalAlignment.Center)),
                    ("Auto", Kit.Text(Texts.DevHost_ViewThere, 12, "SettingsMuted").Tip(Texts.DevHost_ViewTip.Fill(("label", h.label))))).With(g => { g.MinHeight = 60; g.Padding = new Thickness(14, 0, 14, 0); }));
            }
            column.Children.Add(Kit.Column(8, Kit.Line(8, ("Auto", Kit.Icon(h.kind == "ssh" ? AppIcon.Server : AppIcon.Globe, 14, "SettingsMuted")), ("Auto", Kit.Text(h.label, 14, "SettingsStrong")),
                ("*", Kit.Box(Kit.Text(h.kindTitle, 11, "SettingsMuted", FontWeights.Medium), "SettingsFill", radius: 9, padding: new Thickness(7, 1, 7, 1)).With(b => b.HorizontalAlignment = HorizontalAlignment.Left)),
                ("Auto", Kit.Row(5, new Border { Width = 6, Height = 6, CornerRadius = new CornerRadius(3), Background = Tokens.Brush(h.reachable ? "Done" : "Amber") }, Kit.Text(h.statusLabel, 12, "SettingsMuted")))),
                list.Children.Count == 0 ? null : Kit.Box(list, "GroupFill", "GroupBorder", 10),
                h.message is not { Length: > 0 } said ? null : Kit.Line(8, ("*", Kit.Text(said, 12, "SettingsMuted", wrap: true)), ("Auto", h.reachable ? null : SoftButton.Action(Texts.DevHost_Retry, () => retry(h), height: 24).Named(Texts.DevHost_RetryName.Fill(("label", h.label)))))));
        }
        Content = column;
    }
}

/// <summary>Which checkout of the project the settings speak of (SettingsCheckoutScope.swift).</summary>
public sealed partial class CheckoutScope : UserControl
{
    public CheckoutScope(AppServices services, ProjectInfo project)
    {
        IsTabStop = false;
        IReadOnlyList<Checkout> all = [];
        void Draw()
        {
            var chosen = Checkouts.Chosen(services.Prefs, project.Id);
            var title = chosen is null ? Texts.Checkout_All : all.FirstOrDefault(c => c.Path == chosen)?.Title ?? Path.GetFileName(chosen);
            var chip = Fields.Dropdown(Kit.Row(6, Kit.Icon(AppIcon.Branch, 14, "SettingsNavMuted"), Kit.Text(title, 14, "SettingsStrong", FontWeights.Medium))).Named(Texts.Checkout_Scope.Fill(("title", title)), "fd.settings.checkout");
            chip.Click += (_, _) => Open(chip, chosen);
            Content = chip;
        }
        void Open(FrameworkElement at, string? chosen)
        {
            var flyout = new Flyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
            var list = new StackPanel();
            var search = Fields.Text("", Texts.Checkout_Search, 240);
            void Choose(string? path) { flyout.Hide(); Checkouts.Choose(services.Prefs, project.Id, path); }
            void Item(string title, string detail, bool on, string? path) => list.Children.Add(SoftButton.OfRow(Kit.Line(6, ("16", on ? Kit.Icon(AppIcon.Check, 12, "SettingsStrong") : new Border()),
                ("*", Kit.Column(0, Kit.Text(title, 13, "SettingsStrong"), detail.Length == 0 ? null : Kit.Text(detail, 11, "SettingsMuted").Tip(detail)))).With(g => g.Padding = new Thickness(4, 3, 4, 3)), () => Choose(path), 30, 5).Named(title));
            void Fill()
            {
                list.Children.Clear();
                var q = search.Text.Trim();
                if (q.Length == 0) Item(Texts.Checkout_All, "", chosen is null, null);
                foreach (var c in all.Where(c => q.Length == 0 || c.Title.Contains(q, StringComparison.CurrentCultureIgnoreCase) || c.Path.Contains(q, StringComparison.CurrentCultureIgnoreCase))) Item(c.Title, c.IsMain ? Texts.Checkout_Main : c.Path, c.Path == chosen, c.Path);
                if (list.Children.Count == 0) list.Children.Add(Kit.Text(Texts.Checkout_None, 12, "SettingsMuted").Pad(4, 6, 4, 6));
            }
            search.TextChanged += (_, _) => Fill();
            Fill();
            flyout.Content = Kit.Column(8, search, list).With(c => c.Width = 240);
            flyout.ShowAt(at);
        }
        async Task Load() { all = await Task.Run(() => Checkouts.List(project.RootPath)); Draw(); }
        new Rows(services).OnPref(this, k => k == "pref.settings.scopeCheckout", Draw);
        Loaded += (_, _) => _ = Load();
        Draw();
    }
}
