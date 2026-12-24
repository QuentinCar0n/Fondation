using System.Text.Json;
using Fondation.App.Controls;
using Fondation.App.Devices;
using Fondation.App.Platform;
using Fondation.App.Settings;
using Fondation.App.SettingsPages;
using Fondation.App.Surfaces;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Windows.System;

namespace Fondation.App.DeviceViews;

/// <summary>Settings > Devices (DevicesSettingsPage), then the hosts of the machine.</summary>
public sealed partial class DevicesSettingsPage : UserControl
{
    private readonly AppServices services;
    private readonly DevicesModel devices;
    private readonly ContentControl tools = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false }, sources = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
    private (bool? Found, string Version) hub, agent;
    private bool checking;
    private string shownSources = "";

    public DevicesSettingsPage(AppServices services)
    {
        this.services = services;
        devices = services.Devices!;
        IsTabStop = false;
        var rows = new Rows(services);
        Content = Kit.Column(0, rows.ScopeBar("devices"), devices.Available ? null : Kit.Text(Texts.Device_Unavailable, 13, "SettingsMuted", wrap: true).Pad(12, 0, 12, 16).Id("fd.settings.devices.unavailable"), tools, sources, new DeviceHostsSection(services));
        rows.OnPref(sources, k => k == DeviceSync.SourcesPref, Sources);
        this.While(() => { devices.Changed += Sources; if (devices.Available) _ = devices.Panel?.Refresh(); _ = CheckAsync(); }, () => devices.Changed -= Sources);
        Tools(rows);
        Sources();
    }

    private void Tools(Rows rows)
    {
        string State((bool? Found, string _) t) => t.Found switch { null => Texts.DeviceSet_State, true => Texts.DeviceSet_Installed, _ => Texts.DeviceSet_NotInstalled };
        var check = SoftButton.Action(checking ? Texts.DeviceSet_Checking : Texts.DeviceSet_Check, () => _ = CheckAsync(), height: 24).With(b => b.IsEnabled = !checking).Id("fd.settings.devices.check");
        tools.Content = new SettingsSection(Texts.DeviceSet_Title, accessory: check)
        {
            rows.Switch(rows.Bool(SurfaceOffer.DevicesKey), Texts.DeviceSet_Use, Texts.DeviceSet_UseDetail.Fill(("state", State(hub))), Texts.DeviceSet_Hub, extra: new ToolInfo(Texts.DeviceSet_Hub, hub)).Tip(Texts.DeviceSet_UseTip),
            rows.Switch(rows.Bool(DeviceSync.AccessPref), Texts.DeviceSet_Agents, Texts.DeviceSet_AgentsDetail.Fill(("state", State(agent))), Texts.DeviceSet_AgentsLabel, extra: new ToolInfo(Texts.DeviceSet_AgentTool, agent)).Tip(Texts.DeviceSet_AgentsTip),
        };
    }

    /// <summary>"Check versions": the tools a terminal of this PC finds. adb takes the place of simctl.</summary>
    private async Task CheckAsync()
    {
        if (checking) return;
        checking = true;
        var rows = new Rows(services);
        Tools(rows);
        async Task<(bool?, string)> Look(string name, string? elsewhere, string ask) => await Task.Run<(bool?, string)>(() =>
        {
            var program = ConsoleProgram.Find(name) ?? (File.Exists(elsewhere) ? elsewhere : null);
            if (program is null) return (false, "");
            var (ok, said) = ConsoleProgram.Run(program, TimeSpan.FromSeconds(10), ask);
            return (true, ok ? said.Split('\n')[0].Trim() : "");
        });
        var sdk = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Android", "Sdk", "platform-tools", "adb.exe");
        (hub, agent) = (await Look("adb", sdk, "version"), await Look("agent-device", null, "--version"));
        checking = false;
        Tools(rows);
    }

    private List<string> All
    {
        get
        {
            try { return JsonSerializer.Deserialize<List<string>>(services.Prefs.Text(DeviceSync.SourcesPref) is { Length: > 0 } json ? json : "[]") ?? []; }
            catch (JsonException) { return []; }
        }
    }

    private void Save(IEnumerable<string> list) => services.Prefs.Set(DeviceSync.SourcesPref, JsonSerializer.Serialize(list));

    private void Sources()
    {
        var found = devices.Available ? devices.View?.devices ?? [] : [];
        var state = string.Join('|', found.Select(d => d.id + d.state + d.name)) + "#" + string.Join('|', All);
        if (state == shownSources) return;
        shownSources = state;
        var add = SoftButton.Action(Texts.DeviceSet_Add, height: 24, icon: AppIcon.Add, trailing: AppIcon.Expand).Id("fd.settings.devices.add");
        add.Does(() => Ask(add));
        var section = new SettingsSection(Texts.DeviceSet_Sources, accessory: add);
        section.Add(new SettingsRow(Texts.DeviceSet_Local, Texts.DeviceSet_LocalDetail.Fill(("n", found.Count)), DeviceSurface.Set(SoftButton.Action(Texts.DeviceSet_Refresh, () => _ = devices.Panel?.Refresh(), icon: AppIcon.Refresh).Id("fd.settings.devices.refresh"), devices.Available)));
        foreach (var d in found)
        {
            var on = d.state.Equals("booted", StringComparison.OrdinalIgnoreCase);
            section.Add(new SettingsRow(d.name, $"{d.platform} · {d.runtime} · {d.state}", on ? SoftButton.Action(Texts.DeviceSet_ShutDown, () => _ = devices.Panel?.StopDevices([d.id]))
                : DeviceSurface.Set(SoftButton.Action(Texts.DeviceSet_Boot, () => _ = devices.Panel?.StartDevice(d.id)), d.isAvailable)));
        }
        foreach (var s in All)
            section.Add(new SettingsRow(s, Texts.DeviceSet_Remote, Kit.Row(8, new SshSourceCheck(services, s), SoftButton.OfIcon(AppIcon.Delete, Texts.DeviceSet_Remove.Fill(("source", s)), () => Save(All.Where(x => x != s)), rest: "ToneDanger").Id("fd.settings.devices.remove"))));
        sources.Content = section;
    }

    private void Ask(FrameworkElement at)
    {
        var flyout = new Flyout { Placement = FlyoutPlacementMode.Bottom };
        var box = Fields.Text("", Texts.DeviceSet_Example, 240, true, label: Texts.DeviceSet_Add).Id("fd.settings.devices.source");
        void Go()
        {
            var text = box.Text.Trim();
            if (text.Length == 0 || All.Contains(text)) return;
            Save(All.Append(text));
            flyout.Hide();
        }
        box.KeyDown += (_, e) => { if (e.Key == VirtualKey.Enter) { e.Handled = true; Go(); } };
        flyout.Content = Kit.Row(8, box, SoftButton.Action(Texts.DeviceSet_AddButton, Go, prominent: true).Id("fd.settings.devices.source.ok"));
        flyout.ShowAt(at);
    }

    /// <summary>The mark beside a tool: is it there, and which version (DeviceToolInfoButton).</summary>
    private sealed partial class ToolInfo : UserControl
    {
        public ToolInfo(string tool, (bool? Found, string Version) t)
        {
            IsTabStop = false;
            var name = t.Found == true && t.Version.Length > 0 ? Texts.DeviceSet_InfoVersion.Fill(("tool", tool), ("version", t.Version))
                : (t.Found switch { null => Texts.DeviceSet_InfoChecking, false => Texts.DeviceSet_InfoNone, _ => Texts.DeviceSet_InfoUnknown }).Fill(("tool", tool));
            var on = t.Found == true;
            Content = SoftButton.OfIcon(AppIcon.Info, name, null, 18, 13, "SettingsMuted").With(b => b.Flyout = new Flyout
            {
                Placement = FlyoutPlacementMode.Bottom,
                Content = Kit.Column(6, Kit.Text(tool, 13, "SettingsStrong", FontWeights.SemiBold), Kit.Text(on ? Texts.Device_Running : Texts.DeviceSet_NotRunning, 12, on ? "Added" : "SettingsMuted"),
                    Kit.Line(8, ("*", Kit.Text(Texts.DeviceSet_Installed, 12, "SettingsMuted")), ("Auto", Kit.Text(on ? t.Version.Length == 0 ? Texts.DeviceSet_VersionUnknown : t.Version : Texts.DeviceSet_None, 12, "SettingsStrong").With(x => x.MaxWidth = 150)))).With(c => c.Width = 216),
            });
        }
    }
}
