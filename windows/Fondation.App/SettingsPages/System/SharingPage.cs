using System.Diagnostics;
using System.Text.Json;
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

/// <summary>Settings > Security and login (SharingSettingsPage): how this machine is reached, and by whom.</summary>
public sealed partial class SharingPage : UserControl
{
    private const string Tunnel = "pref.sharing.previewTunnel", Default = "pref.access.defaultEndpoint", Hidden = "pref.access.hiddenEndpoints", Showing = "pref.access.showingFor",
        Https = "pref.access.tailscaleHttps", HttpsPort = "pref.access.tailscalePort", Local = "pref.localEnvironment";

    private static readonly (string Id, AppIcon Icon, string Title)[] Icons =
    [
        ("laptop", AppIcon.Laptop, Texts.Env_IconLaptop), ("desktop", AppIcon.Desktop, Texts.Env_IconDesktop), ("mini", AppIcon.Storage, Texts.Env_IconMini), ("studio", AppIcon.Memory, Texts.Env_IconStudio),
        ("server", AppIcon.Server, Texts.Env_IconServer), ("cloud", AppIcon.Globe, Texts.Env_IconCloud), ("vm", AppIcon.Layers, Texts.Env_IconVm),
    ];

    private readonly AppServices services;
    private readonly LinkedMachines model;
    private readonly Rows rows;
    private bool open;

    public SharingPage(AppServices services)
    {
        this.services = services;
        rows = new Rows(services);
        model = new LinkedMachines(services);
        IsTabStop = false;
        this.While(() => { model.Changed += Draw; services.Policy.Changed += Draw; _ = model.LoadAsync(); _ = services.Policy.LoadAsync(); }, () => { model.Changed -= Draw; services.Policy.Changed -= Draw; });
        rows.OnPref(this, k => k is Default or Hidden or Showing or Https or HttpsPort || MachineLook.Concerns(k), Draw);
        Draw();
    }

    private string ThisId => services.Facts.Machine?.Id ?? "local";
    private string OwnName => services.Core.Shell?.EnvironmentName is { Length: > 0 } n ? n : Texts.Daemon_ThisPc;
    private MachineLook Look => new(services.Prefs, ThisId);
    private string BaseUrl => services.Core.BaseUrl?.GetLeftPart(UriPartial.Authority) ?? "";
    private int Port => services.Core.BaseUrl?.Port ?? 7433;

    private void Draw()
    {
        var look = Look;
        var name = look.Name(OwnName);
        var icon = Icons.FirstOrDefault(i => i.Id == look.Icon);
        Content = Kit.Column(0, new PolicyNote(services, "remoteClients"), new PolicyNote(services, "previewTunnel"),
            Machine(name, icon.Icon == AppIcon.None ? AppIcon.Laptop : icon.Icon), Clients());
    }

    private SettingsSection Machine(string name, AppIcon icon)
    {
        var online = services.Core.Connection == CoreConnection.Online;
        var mcp = BaseUrl + "/mcp";
        var denial = services.Policy.Denial("previewTunnel");
        var section = new SettingsSection(name, icon: icon, accessory: ThisMenu())
        {
            new SettingsRow(Texts.Share_Version, Texts.Share_VersionDetail.Fill(("version", services.Facts.Machine?.Version ?? "?"), ("url", BaseUrl)), Kit.Text(online ? Texts.Share_UpToDate : Texts.Env_Offline, 14, "SettingsMuted")),
            new SettingsRow(Texts.Share_Mcp, Texts.Share_McpDetail.Fill(("url", mcp)), CopyButton(services, Texts.Share_Copy, mcp).Id("fd.settings.share.mcp")),
            rows.Switch(rows.Bool(Tunnel), Texts.Share_Tunnel, denial ?? Texts.Share_TunnelDetail, Texts.Share_TunnelName, enabled: denial is null),
            rows.Pick(rows.Daemon("device_approval_mode", "always"), Texts.Share_Approve, Texts.Share_ApproveDetail,
                [new("always", Texts.Share_Always), new("outside_local_network", Texts.Share_Outside, Texts.Share_OutsideDetail), new("never", Texts.Share_Never, Texts.Share_NeverDetail)], width: 240, segmented: false),
        };
        foreach (var row in Access()) section.Add(row);
        return section;
    }

    internal static SoftButton CopyButton(AppServices services, string text, string value, AppIcon icon = AppIcon.None, double height = 28)
    {
        var button = SoftButton.Action(text, height: height, icon: icon);
        button.Does(() => { if (services.Copy(value, "")) ((TextBlock)((StackPanel)button.Content).Children[^1]).Text = Texts.Share_Copied; });
        return button;
    }

    private SoftButton ThisMenu()
    {
        var look = Look;
        var more = SoftButton.OfIcon(AppIcon.More, Texts.Env_ThisMore, size: 24, iconSize: 14, rest: "SettingsMuted").Id("fd.settings.share.more");
        more.Click += (_, _) =>
        {
            var pin = new MenuFlyoutItem { Text = look.Pinned ? Texts.Env_Unpin : Texts.Env_Pin };
            pin.Click += (_, _) => services.Prefs.Set(look.PinKey, !look.Pinned);
            var icons = new MenuFlyoutSubItem { Text = Texts.Env_Icon };
            foreach (var (id, icon, title) in Icons)
            {
                var i = new ToggleMenuFlyoutItem { Text = title, IsChecked = id == look.Icon, Icon = Kit.Icon(icon) };
                i.Click += (_, _) => services.Prefs.Set(look.IconKey, id);
                icons.Items.Add(i);
            }
            var rename = new MenuFlyoutItem { Text = Texts.Env_Rename };
            rename.Click += (_, _) => EnvironmentsPage.Rename(services, look, OwnName);
            new MenuFlyout { Items = { pin, icons, rename } }.ShowAt(more);
        };
        return more;
    }

    // ---- How it is reached (SharingAccessRows) ----

    private List<string> Endpoints() => [.. model.Routes.Append($"http://127.0.0.1:{Port}").Distinct()];

    private IEnumerable<UIElement> Access()
    {
        var prefs = services.Prefs;
        var look = Look;
        yield return new SettingsRow(Texts.Env_IconRow, Texts.Env_IconRowDetail, Rows.Wide(Fields.Picker(look.Icon, [.. Icons.Select(i => new PickerOption(i.Id, i.Title, Icon: i.Icon))], v => prefs.Set(look.IconKey, v), Texts.Env_IconRow, false), 176));
        var shown = prefs.Text(Showing) is { Length: > 0 } s ? s : "local";
        yield return new SettingsRow(Texts.Share_Showing, Texts.Share_ShowingDetail, Rows.Wide(Fields.Picker(shown,
            [new("local", look.Name(OwnName)), .. model.List.Select(p => new PickerOption(p.Id, p.Name))], v => prefs.Set(Showing, v), Texts.Share_Showing, false), 200));
        if (shown != "local") yield return new SettingsRow(Texts.Share_ShowingNote);

        var all = Endpoints();
        var hidden = prefs.Text(Hidden).Split(',', StringSplitOptions.RemoveEmptyEntries).ToHashSet();
        var kept = prefs.Text(Default);
        var now = all.Contains(kept) && !hidden.Contains(kept) ? kept : all.FirstOrDefault(e => !hidden.Contains(e)) ?? all[0];
        void Hide(string endpoint, bool on)
        {
            if (on) hidden.Add(endpoint); else hidden.Remove(endpoint);
            prefs.Set(Hidden, string.Join(',', hidden.Order(StringComparer.Ordinal)));
        }
        var reach = (SoftButton)Rows.Wide(Fields.Dropdown(Kit.Text(now, 14, "SettingsStrong"), $"{Texts.Share_Reach}, {now}"), 240);
        reach.Click += (_, _) =>
        {
            var menu = new MenuFlyout();
            foreach (var e in all)
            {
                var sub = new MenuFlyoutSubItem { Text = e + (e == now ? Texts.Share_DefaultMark : "") + (hidden.Contains(e) ? Texts.Share_HiddenMark : "") };
                var use = new MenuFlyoutItem { Text = Texts.Share_SetDefault };
                use.Click += (_, _) => { Hide(e, false); prefs.Set(Default, e); };
                var hide = new MenuFlyoutItem { Text = hidden.Contains(e) ? Texts.Share_Show : Texts.Share_Hide };
                hide.Click += (_, _) => Hide(e, !hidden.Contains(e));
                sub.Items.Add(use);
                sub.Items.Add(hide);
                menu.Items.Add(sub);
            }
            menu.ShowAt(reach);
        };
        yield return new SettingsRow(Texts.Share_Reach, Texts.Share_ReachDetail, reach);

        var routes = Kit.Column(0, new SettingsRow(Texts.Share_Routes, Texts.Share_RoutesDetail));
        foreach (var e in all)
        {
            var loop = Uri.TryCreate(e, UriKind.Absolute, out var u) && u.IsLoopback;
            routes.Children.Add(Kit.Line(8, ("Auto", Kit.Icon(loop ? AppIcon.Laptop : AppIcon.Globe, 13, "SettingsMuted")), ("Auto", Kit.Text(e, 12, hidden.Contains(e) ? "SettingsMuted" : "SettingsStrong", mono: true)),
                ("*", e == now ? Kit.Text(Texts.Share_Default, 11, "SettingsMuted") : new Border()), ("Auto", CopyButton(services, Texts.Share_Copy, e, AppIcon.Copy, 24).Named(Texts.Share_CopyRoute.Fill(("endpoint", e))))).With(g => { g.MinHeight = 28; g.Padding = new Thickness(12, 0, 12, 4); }));
        }
        yield return routes;
        yield return Tailscale();
        yield return LocalRow();
    }

    private SettingsRow Tailscale()
    {
        var prefs = services.Prefs;
        var on = prefs.Bool(Https);
        var port = prefs.Text(HttpsPort) is { Length: > 0 } p ? p : "443";
        ToggleSwitch? toggle = null;
        toggle = Fields.Switch(on, v =>
        {
            // The switch follows what is done, not the click.
            if (v == prefs.Bool(Https)) return;
            if (v) Enable(); else _ = Disable();
            toggle!.IsOn = prefs.Bool(Https);
        }, Texts.Share_TailscaleName).Id("fd.settings.share.tailscale");
        return new SettingsRow(Texts.Share_Tailscale, on ? Texts.Share_TailscaleOn.Fill(("port", port)) : Texts.Share_TailscaleOff, toggle);

        async Task Disable()
        {
            if (!await Dialogs.AskAsync(XamlRoot, Texts.Share_TailscaleDisable, "", Texts.Share_Disable, true)) return;
            ConsoleProgram.Show("tailscale", "serve", $"--https={port}", "off");
            prefs.Set(Https, false);
        }
        void Enable() => Sheets.Show(services, close =>
        {
            string[] Command(string at) => ["tailscale", "serve", "--bg", $"--https={at}", $"http://127.0.0.1:{Port}"];
            var box = Fields.Text(port, "443", 120, mono: true, label: Texts.Share_HttpsPort);
            var shown = Kit.Text(string.Join(' ', Command(port)), 12, "SettingsStrong", wrap: true, mono: true).With(t => t.IsTextSelectionEnabled = true);
            var go = SoftButton.Action(Texts.Share_SetUp, () =>
            {
                prefs.Set(HttpsPort, box.Text.Trim());
                ConsoleProgram.Show(Command(box.Text.Trim()));
                prefs.Set(Https, true);
                close();
            }, prominent: true);
            box.TextChanged += (_, _) => { go.IsEnabled = ushort.TryParse(box.Text.Trim(), out var n) && n > 0; shown.Text = string.Join(' ', Command(box.Text.Trim())); };
            return Sheets.Frame(440, Texts.Share_TailscaleName, Texts.Share_TailscaleHelp, Kit.Column(12, Sheets.Field(Texts.Share_HttpsPort, box), Kit.Box(shown, "SettingsFill", radius: 6, padding: new Thickness(10))), SoftButton.Action(Texts.Setting_Cancel, close), go);
        });
    }

    private SettingsRow LocalRow()
    {
        var on = services.Prefs.Bool(Local);
        ToggleSwitch? toggle = null;
        toggle = Fields.Switch(on, v =>
        {
            if (v == on) return;
            toggle!.IsOn = on;
            _ = Ask();
        }, Texts.Share_Local).Id("fd.settings.share.local");
        return new SettingsRow(Texts.Share_Local, Texts.Share_LocalDetail, toggle);

        async Task Ask()
        {
            if (!await Dialogs.AskAsync(XamlRoot, on ? Texts.Share_LocalOffTitle : Texts.Share_LocalOnTitle, on ? Texts.Share_LocalOffMessage : Texts.Share_LocalOnMessage, on ? Texts.Share_LocalOffButton : Texts.Share_LocalOnButton, on)) return;
            services.Prefs.Set(Local, !on);
            Restart(services);
        }
    }

    /// <summary>Ends the app as "Quit" does, and starts it again once it is gone.</summary>
    internal static void Restart(AppServices services)
    {
        var info = new ProcessStartInfo("powershell.exe") { CreateNoWindow = true, UseShellExecute = false };
        var path = Environment.ProcessPath!.Replace("'", "''");
        foreach (var a in new[] { "-NoProfile", "-Command", $"Wait-Process -Id {Environment.ProcessId} -Timeout 60 -ErrorAction SilentlyContinue; Start-Process -FilePath '{path}'" }) info.ArgumentList.Add(a);
        try { Process.Start(info)?.Dispose(); }
        catch (System.ComponentModel.Win32Exception e) { services.Log($"restart: {e.Message}"); return; }
        services.EndApp();
    }

    // ---- Who reaches it ----

    private FrameworkElement Clients()
    {
        var n = model.List.Count;
        var pending = model.Pairing is { } p && p.TryGetProperty("uri", out var u) && u.ValueKind == JsonValueKind.String;
        var summary = (n == 1 ? Texts.Share_Client : Texts.Share_ClientsN).Fill(("n", n)) + (pending ? Texts.Share_Pending : "");
        var chevron = Kit.Icon(AppIcon.Next, 14, "SettingsMuted");
        if (open) Motion.Turn(chevron, 90);
        var head = SoftButton.OfRow(Kit.Line(8, ("Auto", chevron), ("Auto", Kit.Text(Texts.Share_Clients, 14, "SettingsStrong", FontWeights.Medium)), ("*", Kit.Text(summary, 12, "SettingsMuted"))), () => { open = !open; Draw(); }, 44, 0)
            .Named($"{Texts.Share_Clients} {summary}", "fd.settings.share.clients").State(open ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
        var others = SoftButton.Action(Texts.Share_RevokeOthers).Confirm(Texts.Share_RevokeOthersTitle, Texts.Share_RevokeOthersMessage.Fill(("n", n)), () => _ = model.RemoveAsync([.. model.List.Select(x => x.Id)]), Texts.Share_Revoke, true);
        others.IsEnabled = n > 0;
        var bar = Kit.Line(8, ("*", head), ("Auto", CopyButton(services, Texts.Share_UseMcp, McpSnippet.Of(BaseUrl + "/mcp"), AppIcon.PlugConnected)), ("Auto", others),
            ("Auto", SoftButton.Action(Texts.Share_CreateLink, () => new CreateLink(services, () => _ = model.LoadAsync()).Show(), prominent: true, icon: AppIcon.Add).Id("fd.settings.share.create"))).With(g => { g.Padding = new Thickness(12, 0, 12, 0); g.MinHeight = 44; });
        var column = Kit.Column(0, bar);
        if (open)
        {
            column.Children.Add(Kit.Rule("SettingsRowDivider"));
            if (n == 0) column.Children.Add(Kit.Text(Texts.Share_NoClients, 13, "SettingsMuted").Pad(12, 12, 12, 12));
            foreach (var c in model.List)
            {
                column.Children.Add(Kit.Line(8, ("*", Kit.Text(c.Name, 13, "SettingsStrong")), ("Auto", SoftButton.Action(Texts.Share_Revoke, height: 24)
                    .Confirm(Texts.Share_RevokeTitle.Fill(("name", c.Name)), Texts.Share_RevokeMessage, () => _ = model.RemoveAsync(c.Id), Texts.Share_Revoke, true))).With(g => { g.MinHeight = 40; g.Padding = new Thickness(12, 0, 12, 0); }));
            }
        }
        return Kit.Box(column, "GroupFill", "GroupBorder", 12).Pad(0, 0, 0, 24);
    }
}

/// <summary>A link with chosen rights for one device, as a picture, a link and a code (CreateLinkSheet).</summary>
internal sealed class CreateLink(AppServices services, Action made)
{
    private static readonly (string Id, string Title, string Detail)[] Scopes =
    [
        ("read-only", Texts.Share_ReadOnly, Texts.Share_ReadOnlyDetail), ("threads", Texts.Share_Threads, Texts.Share_ThreadsDetail), ("terminals", Texts.Share_Terminals, Texts.Share_TerminalsDetail), ("files", Texts.Share_Files, Texts.Share_FilesDetail),
        ("source-control", Texts.Share_Source, Texts.Share_SourceDetail), ("settings", Texts.Share_Settings, Texts.Share_SettingsDetail), ("preview", Texts.Share_Preview, Texts.Share_PreviewDetail), ("access", Texts.Share_Access, Texts.Share_AccessDetail),
    ];

    public void Show() => Sheets.Show(services, Form);

    private FrameworkElement Form(Action close)
    {
        var chosen = new HashSet<string> { "read-only" };
        var label = Fields.Text("", Texts.Share_LabelExample, 320, label: Texts.Share_Label).Id("fd.settings.link.label");
        var problem = Sheets.Problem();
        var go = SoftButton.Action(Texts.Share_CreateLink, prominent: true).Id("fd.settings.link.create");
        var boxes = Scopes.Select(s => (s.Id, Box: new CheckBox { IsChecked = chosen.Contains(s.Id), Content = Kit.Column(0, Kit.Text(s.Title, 13, "SettingsStrong"), Kit.Text(s.Detail, 11, "SettingsMuted", wrap: true)) }.Named($"{s.Title}. {s.Detail}", "fd.settings.link." + s.Id))).ToList();
        foreach (var (id, box) in boxes)
        {
            box.Click += (_, _) =>
            {
                if (box.IsChecked == true)
                {
                    // "Read only" stands alone.
                    if (id == "read-only") chosen.Clear(); else chosen.Remove("read-only");
                    chosen.Add(id);
                }
                else chosen.Remove(id);
                foreach (var (other, b) in boxes) b.IsChecked = chosen.Contains(other);
                go.IsEnabled = chosen.Count > 0;
            };
        }
        go.Does(async () =>
        {
            go.IsEnabled = false;
            ((TextBlock)((StackPanel)go.Content).Children[^1]).Text = Texts.Share_Creating;
            var name = label.Text.Trim() is { Length: > 0 } typed ? typed : Texts.Share_ClientName;
            var scopes = string.Join(',', Scopes.Select(s => s.Id).Where(chosen.Contains));
            var answer = await services.Core.GetAsync($"/api/pair/scoped?label={Uri.EscapeDataString(name)}&scopes={Uri.EscapeDataString(scopes)}");
            if (answer.Json is { ValueKind: JsonValueKind.Object } o && o.TryGetProperty("uri", out var uri) && uri.GetString() is { } link)
            {
                made();
                Sheets.Show(services, again => Result(link, o.TryGetProperty("code", out var c) ? c.GetString() ?? "" : "", name, chosen.Count, again));
                return;
            }
            RepositoriesSection.MessageBeep(0x30);
            ((TextBlock)((StackPanel)go.Content).Children[^1]).Text = Texts.Share_CreateLink;
            go.IsEnabled = true;
            problem.Say($"{Texts.Share_CreateFailed} {answer.Failure}");
        });
        return Sheets.Frame(520, Texts.Share_CreateLink, "", Kit.Column(14, Sheets.Field(Texts.Share_Label, label), Sheets.Field(Texts.Share_Permissions, Kit.Column(4, [.. boxes.Select(b => b.Box)])), problem), SoftButton.Action(Texts.Setting_Cancel, close), go);
    }

    private FrameworkElement Result(string link, string code, string name, int rights, Action close)
    {
        var picture = new Border { Width = 168, Height = 168, HorizontalAlignment = HorizontalAlignment.Left };
        async Task Draw() => picture.Child = (await QrCode.MakeAsync(link, 168)).Named(Texts.Share_QrName, "fd.settings.link.qr").With(q => q.IsTabStop = false);
        _ = Draw();
        var text = Kit.Text(code, 20, "SettingsStrong", FontWeights.SemiBold, mono: true).With(t => t.IsTextSelectionEnabled = true).Named(Texts.Share_CodeName.Fill(("code", code))).Shown(false);
        var show = new ContentPresenter();
        void Toggle()
        {
            var on = text.Visibility == Visibility.Visible;
            show.Content = SoftButton.Action(on ? Texts.Share_HideCode : Texts.Share_ShowCode, () => { text.Shown(!on); Toggle(); }, icon: on ? AppIcon.EyeOff : AppIcon.Eye).Id("fd.settings.link.show");
        }
        Toggle();
        return Sheets.Frame(520, Texts.Share_CreateLink, "", Kit.Column(12, picture, Kit.Column(2, Kit.Text(name, 13, "SettingsStrong", FontWeights.Medium),
            Kit.Text((rights == 1 ? Texts.Share_PermissionOne : Texts.Share_PermissionMany).Fill(("n", rights)), 12, "SettingsMuted")), text,
            Kit.Row(8, SharingPage.CopyButton(services, Texts.Share_CopyLink, link, AppIcon.Copy), SharingPage.CopyButton(services, Texts.Share_CopyCode, code, AppIcon.Copy), show)),
            SoftButton.Action(Texts.About_Done, close, prominent: true).Id("fd.settings.sheet.done"));
    }
}
