using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Platform;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.SettingsPages;

/// <summary>
/// Settings > Computers (EnvironmentsSettingsPage): this machine and those it is linked with. The map of the links
/// is of the area issues, which sets <see cref="Map"/>.
/// </summary>
public sealed partial class EnvironmentsPage : UserControl
{
    private const string View = "pref.env.view";

    /// <summary>Draws the map with its tools. The area that has it sets it at the start.</summary>
    public static Func<AppServices, LinkedMachines, FrameworkElement>? Map { get; set; }

    private readonly AppServices services;
    private readonly Rows rows;
    private readonly LinkedMachines model;
    private FrameworkElement? drawn;

    public EnvironmentsPage(AppServices services)
    {
        this.services = services;
        rows = new Rows(services);
        model = new LinkedMachines(services);
        IsTabStop = false;
        void Told(CoreEvent e) { if (e is CoreEvent.ConnectionChanged) services.Post(() => { Draw(); _ = model.LoadAsync(); }); }
        this.While(() => { model.Changed += Draw; services.Core.Event += Told; _ = model.LoadAsync(); }, () => { model.Changed -= Draw; services.Core.Event -= Told; });
        rows.OnPref(this, MachineLook.Concerns, Draw);
        Draw();
    }

    private string ThisId => services.Facts.Machine?.Id ?? "local";
    private string ThisName => new MachineLook(services.Prefs, ThisId).Name(services.Core.Shell?.EnvironmentName is { Length: > 0 } n ? n : Texts.Daemon_ThisPc);
    private bool Online => services.Core.Connection == CoreConnection.Online;

    /// <summary>One map for the page: it keeps what is chosen on it when the rest is drawn again.</summary>
    private FrameworkElement Drawn()
    {
        drawn ??= Map!(services, model);
        (drawn.Parent as Panel)?.Children.Remove(drawn);
        return drawn;
    }

    private void Draw()
    {
        var map = rows.Advanced && Map is not null && services.Prefs.Text(View) != "list";
        var head = Kit.Line(10, ("Auto", Kit.Text(Texts.Env_Computers, 15, "SettingsStrong", FontWeights.SemiBold).Heading(2)),
            ("*", rows.Advanced && Map is not null ? new Segmented([("map", Texts.Env_Map), ("list", Texts.Env_List)], map ? "map" : "list", v => services.Prefs.Set(View, v), Texts.Env_ShowAs) : new Border()),
            ("Auto", SoftButton.Ghost(Texts.Env_Add, () => new AddMachine(services, model).Show(), AppIcon.Add, 13).Id("fd.settings.machines.add"))).Pad(12, 0, 12, 10);
        head.MinHeight = 28;
        var column = Kit.Column(0, head, map ? Drawn() : List());
        if (rows.Advanced)
        {
            column.Children.Add(new SavedMachines(services, model));
            if (model.List.Count > 0) { column.Children.Add(Balance()); column.Children.Add(Sharing()); }
        }
        else column.Children.Add(Usage());
        Content = column;
    }

    /// <summary>In the simple interface: the limit the most used, and the page that has them all.</summary>
    private SettingsSection Usage() => new(Texts.Settings_Usage)
    {
        new SettingsRow(Texts.Settings_Usage, Texts.Settings_UsageNone, SoftButton.Action(Texts.Settings_OpenButton, () =>
        {
            services.Shell.Overlays.Close(OverlayIds.Settings);
            services.Shell.Overlays.Show(OverlayIds.Usage);
        }).Id("fd.settings.usage")),
    };

    private SettingsSection List()
    {
        var section = new SettingsSection();
        section.Add(Row(ThisName, Online ? Texts.Env_InUse : Texts.Env_Offline, Texts.Daemon_ThisPc, null));
        foreach (var p in model.List)
        {
            var name = new MachineLook(services.Prefs, p.Id).Name(p.Name);
            section.Add(Row(name, p.Connected ? Texts.Env_InUse : p.Paired ? Texts.Env_Standby : Texts.Env_Offline, p.Route, () =>
            {
                var copy = new MenuFlyoutItem { Text = Texts.Env_CopyAddress };
                copy.Click += (_, _) => services.Copy(p.Endpoint, "");
                var unlink = new MenuFlyoutItem { Text = Texts.Env_Unlink.Fill(("name", name)), Foreground = Tokens.Brush("ToneDanger") };
                unlink.Click += async (_, _) => { if (await Dialogs.AskAsync(XamlRoot, Texts.Env_UnlinkTitle.Fill(("name", name)), Texts.Env_UnlinkMessage, Texts.Env_UnlinkButton, true)) await model.RemoveAsync(p.Id); };
                return new MenuFlyout { Items = { copy, new MenuFlyoutSeparator(), unlink } };
            }));
        }
        var n = model.List.Count + 1;
        section.Add(Kit.Text((n == 1 ? Texts.Env_One : Texts.Env_Many).Fill(("n", n)), 12, "SettingsMuted").Pad(12, 10, 12, 10));
        return section;
    }

    private static Grid Row(string name, string status, string route, Func<MenuFlyout>? menu)
    {
        var label = status == Texts.Env_InUse ? Texts.Env_Connected : status;
        SoftButton? more = null;
        if (menu is not null)
        {
            more = SoftButton.OfIcon(AppIcon.More, Texts.Env_More.Fill(("name", name)), rest: "SettingsMuted");
            more.Click += (_, _) => menu().ShowAt(more);
        }
        var row = Kit.Line(12, ("Auto", Dot(status)), ("*", Kit.Column(0, Kit.Text(name, 14, "SettingsStrong", FontWeights.Medium), Kit.Text($"{label} · {route}", 12, "SettingsMuted")).With(c => c.VerticalAlignment = VerticalAlignment.Center)), ("Auto", more));
        row.MinHeight = 52;
        row.Padding = new Thickness(12, 0, 12, 0);
        row.Background = Tokens.Clear;
        row.ContextFlyout = menu?.Invoke();
        return row.Named($"{name}, {label}");
    }

    internal static Border Dot(string status) => new Border
    {
        Width = 7, Height = 7, CornerRadius = new CornerRadius(3.5),
        Background = status == Texts.Env_InUse || status == Texts.Env_Connected ? Tokens.Fixed(0x00BC7D) : status == Texts.Env_Standby ? Tokens.Brush("Amber") : Tokens.Brush("SettingsMuted", status == Texts.Env_OffState ? 0.5 : 1),
    }.Decorative();

    private IEnumerable<(string Id, string Name)> All => model.List.Select(p => (p.Id, new MachineLook(services.Prefs, p.Id).Name(p.Name))).Prepend((ThisId, ThisName));

    private SettingsSection Balance()
    {
        var prefs = services.Prefs;
        var on = prefs.Bool(MachineRules.Balance);
        var said = All.Select(m => MachineRules.Weight(prefs, m.Id) switch { 100 => Texts.Env_SaysPrefer, 25 => Texts.Env_SaysLess, 0 => Texts.Env_SaysManual, _ => "" } is { Length: > 0 } t ? t.Fill(("name", m.Name)) : "").Where(t => t.Length > 0);
        var section = new SettingsSection(Texts.Env_Balance) { new SettingsRow(Texts.Env_BalanceSwitch, on ? string.Join(" · ", said) : Texts.Env_Off, Fields.Switch(on, v => prefs.Set(MachineRules.Balance, v), Texts.Env_BalanceSwitch)), new SettingsRow(Texts.Env_BalanceNote) };
        foreach (var (id, name) in All)
        {
            var picker = Rows.Wide(Fields.Picker(MachineRules.Weight(prefs, id).ToString(), [new("100", Texts.Env_Prefer), new("50", Texts.Env_Normal), new("25", Texts.Env_Less), new("0", Texts.Env_Manual)],
                v => MachineRules.SetWeight(prefs, id, int.Parse(v)), Texts.Env_Preference.Fill(("name", name))), 128);
            ((Control)picker).IsEnabled = on;
            section.Add(new SettingsRow(name, "", picker));
        }
        return section;
    }

    private SettingsSection Sharing()
    {
        var prefs = services.Prefs;
        string Names(string right) => string.Join(", ", All.Where(m => MachineRules.Right(prefs, m.Id) == right).Select(m => m.Name));
        var parts = new[] { (Names("read-write"), Texts.Env_SaysAct), (Names("read"), Texts.Env_SaysRead) }.Where(p => p.Item1.Length > 0).Select(p => p.Item2.Fill(("names", p.Item1))).ToList();
        var section = new SettingsSection(Texts.Env_Sharing, parts.Count == 0 ? Texts.Env_Off : string.Join(" · ", parts)) { new SettingsRow(Texts.Env_SharingNote) };
        foreach (var (id, name) in All)
        {
            section.Add(new SettingsRow(name, "", Rows.Wide(Fields.Picker(MachineRules.Right(prefs, id), [new("off", Texts.Env_Off), new("read", Texts.Env_Read), new("read-write", Texts.Env_ReadAct)],
                v => MachineRules.SetRight(prefs, id, v), Texts.Env_Routing.Fill(("name", name)), false), 128)));
        }
        return section;
    }

    /// <summary>A new name for a machine, on this device only.</summary>
    internal static void Rename(AppServices services, MachineLook look, string fallback) => Sheets.Show(services, close =>
    {
        var box = Fields.Text(look.Name(fallback), look.Name(fallback), 320, label: Texts.Env_MachineName).Id("fd.settings.machine.name");
        void Save() { look.Rename(box.Text, fallback); close(); }
        box.KeyDown += (_, e) => { if (e.Key == Windows.System.VirtualKey.Enter) { e.Handled = true; Save(); } };
        box.Loaded += (_, _) => { box.Focus(FocusState.Programmatic); box.SelectAll(); };
        return Sheets.Frame(380, Texts.Env_RenameTitle, "", Sheets.Field(Texts.Env_MachineName, box), SoftButton.Action(Texts.Setting_Cancel, close), SoftButton.Action(Texts.Servers_Save, Save, prominent: true).Id("fd.settings.machine.save"));
    });
}

/// <summary>The machines kept on this device, the pinned ones first (SavedEnvironmentsSection).</summary>
public sealed partial class SavedMachines : UserControl
{
    public SavedMachines(AppServices services, LinkedMachines model)
    {
        IsTabStop = false;
        var section = new SettingsSection(Texts.Env_Saved);
        Content = section.Pad(0, 24, 0, 24);
        if (model.List.Count == 0) section.Add(new SettingsRow(Texts.Env_SavedNone, Texts.Env_SavedNoneDetail));
        foreach (var (p, look, name) in model.List.Select(p => (P: p, Look: new MachineLook(services.Prefs, p.Id))).Select(x => (x.P, x.Look, x.Look.Name(x.P.Name))).OrderByDescending(x => x.Look.Pinned).ThenBy(x => x.Item3, StringComparer.CurrentCultureIgnoreCase))
        {
            var status = !look.Enabled ? Texts.Env_OffState : p.Connected ? Texts.Env_Connected : p.Paired ? Texts.Env_Standby : Texts.Env_Offline;
            MenuFlyout Menu()
            {
                var menu = new MenuFlyout();
                void Item(string text, Action run, bool danger = false)
                {
                    var i = new MenuFlyoutItem { Text = text };
                    if (danger) i.Foreground = Tokens.Brush("ToneDanger");
                    i.Click += (_, _) => run();
                    menu.Items.Add(i);
                }
                Item(look.Pinned ? Texts.Env_Unpin : Texts.Env_Pin, () => services.Prefs.Set(look.PinKey, !look.Pinned));
                Item(Texts.Env_Rename, () => EnvironmentsPage.Rename(services, look, p.Name));
                menu.Items.Add(new MenuFlyoutSeparator());
                Item(Texts.Env_CopyAddress, () => services.Copy(p.Endpoint, ""));
                Item(Texts.Env_CopyMcp, () => services.Copy(p.Endpoint.TrimEnd('/') + "/mcp", ""));
                Item(Texts.Env_CopyTrace, () => services.Copy(p.Id, ""));
                menu.Items.Add(new MenuFlyoutSeparator());
                Item(Texts.Env_Forget, async () => { if (await Dialogs.AskAsync(XamlRoot, Texts.Env_ForgetTitle.Fill(("name", name)), Texts.Env_ForgetMessage, Texts.Env_Remove, true)) await model.RemoveAsync(p.Id); }, true);
                return menu;
            }
            var more = SoftButton.OfIcon(AppIcon.More, Texts.Env_More.Fill(("name", name)), rest: "SettingsMuted");
            more.Click += (_, _) => Menu().ShowAt(more);
            var row = Kit.Line(12, ("Auto", EnvironmentsPage.Dot(status)), ("*", Kit.Column(0, Kit.Row(6, Kit.Text(name, 14, "SettingsStrong", FontWeights.Medium), look.Pinned ? Kit.Icon(AppIcon.Pin, 11, "SettingsMuted") : null),
                Kit.Text($"{status} · {p.Route}", 12, "SettingsMuted")).With(c => c.VerticalAlignment = VerticalAlignment.Center)),
                ("Auto", Fields.Switch(look.Enabled, v => services.Prefs.Set(look.EnabledKey, v), (look.Enabled ? Texts.Env_SwitchOff : Texts.Env_SwitchOn).Fill(("name", name)))), ("Auto", more));
            row.MinHeight = 52;
            row.Padding = new Thickness(12, 0, 12, 0);
            row.Background = Tokens.Clear;
            row.ContextFlyout = Menu();
            section.Add(row.Tip(p.Endpoint));
        }
    }
}

/// <summary>"Add computer": an address with a code, a link, or a tunnel over SSH first (AddEnvironmentSheet).</summary>
internal sealed class AddMachine(AppServices services, LinkedMachines model)
{
    public void Show() => Sheets.Show(services, Make);

    private UIElement Make(Action close)
    {
        string mode = "link", host = "", code = "", link = "", ssh = "", user = Environment.UserName, port = "22";
        var hosts = LinkedMachines.SshHosts(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));
        var stop = new CancellationTokenSource();
        var busy = false;
        var form = new ContentPresenter { HorizontalContentAlignment = HorizontalAlignment.Stretch };
        var problem = Sheets.Problem();
        var add = SoftButton.Action(Texts.Env_Add, prominent: true).Id("fd.settings.machines.go");
        var tabs = new Segmented([("link", Texts.Env_RemoteLink), ("ssh", Texts.Env_Ssh)], mode, m => { mode = m; Draw(); }, Texts.Env_Connection).With(s => s.Width = 240);
        void Look() => add.IsEnabled = !busy && (mode == "ssh" ? ssh.Trim().Length > 0 && !ssh.Trim().StartsWith('-') && ushort.TryParse(port, out _) : link.Trim().Length > 0 || (host.Trim().Length > 0 && code.Trim().Length > 0));
        TextBox Box(string value, string example, double width, Action<string> set, string label, string id, bool mono = true) =>
            Fields.Text(value, example, width, mono, label: label).Id("fd.settings.machines." + id).With(b => b.TextChanged += (_, _) => { set(b.Text); Look(); });
        TextBlock Hint(string text) => Kit.Text(text, 12, "SettingsMuted", wrap: true);

        void Draw()
        {
            if (mode == "link")
            {
                form.Content = Kit.Column(12, Hint(Texts.Env_Help), Sheets.Field(Texts.Env_Host, Box(host, "studio.local:7433", 320, v => host = v, Texts.Env_Host, "host")),
                    Sheets.Field(Texts.Env_Code, Box(code, "PAIRCODE", 200, v => code = v, Texts.Env_Code, "code")),
                    Sheets.Field(Texts.Env_OrLink, Box(link, "fondation://pair?env=…&endpoint=…&pk=…", 440, v => link = v, Texts.Env_Link, "link")), Hint(Texts.Env_Hint));
            }
            else
            {
                var found = new StackPanel();
                TextBox? search = null;
                void Fill()
                {
                    found.Children.Clear();
                    foreach (var h in hosts.Where(h => h != ssh && h.Contains(ssh.Trim(), StringComparison.OrdinalIgnoreCase)).Take(6)) found.Children.Add(SoftButton.OfRow(Kit.Text(h, 12, "SettingsStrong", mono: true).Pad(6, 0, 6, 0), () => search!.Text = h, 26, 5).Named(Texts.Env_SshHost.Fill(("alias", h))));
                }
                search = Box(ssh, Texts.Env_SshSearch, 320, v => { ssh = v; Fill(); }, Texts.Env_SshSearch, "ssh", false);
                Fill();
                form.Content = Kit.Column(12, search, found, Kit.Row(12, Sheets.Field(Texts.Env_User, Box(user, "user", 180, v => user = v, Texts.Env_User, "user", false)), Sheets.Field(Texts.Env_Port, Box(port, "22", 80, v => port = v, Texts.Env_Port, "port"))), Hint(Texts.Env_SshHint));
            }
            problem.Say(null);
            Look();
        }

        async Task Go()
        {
            problem.Say(null);
            if (mode == "ssh")
            {
                var target = user.Trim().Length == 0 ? ssh.Trim() : $"{user.Trim()}@{ssh.Trim()}";
                ConsoleProgram.Show("ssh", "-N", "-L", "17433:127.0.0.1:7433", "-p", port.Trim(), target);
                (host, mode) = ("127.0.0.1:17433", "link");
                tabs.Value = mode;
                Draw();
                return;
            }
            busy = true;
            Look();
            ((TextBlock)((StackPanel)add.Content).Children[^1]).Text = Texts.Env_Adding;
            var uri = link.Trim().Length > 0 ? link.Trim() : await LinkedMachines.RedeemAsync(host.Trim(), code.Trim());
            var error = uri is null ? Texts.Env_AddFailed : await model.AddAsync(uri, stop.Token);
            busy = false;
            ((TextBlock)((StackPanel)add.Content).Children[^1]).Text = Texts.Env_Add;
            Look();
            if (error is null) close(); else problem.Say(error);
        }
        add.Does(() => _ = Go());
        Draw();
        return Sheets.Frame(480, Texts.Env_Add, "", Kit.Column(14, tabs, form, problem), SoftButton.Action(Texts.Setting_Cancel, close), add).With(f => f.Unloaded += (_, _) => stop.Cancel());
    }
}
