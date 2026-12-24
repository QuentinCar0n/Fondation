using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;

namespace Fondation.App.Notices;

/// <summary>Settings > Notifications (SettingsNotifications.swift): how, about what, the other devices, the history.</summary>
internal sealed partial class NotificationsPage : UserControl
{
    private const int MostHistory = 50;
    private readonly NoticesModel model;
    private readonly AppServices services;
    private readonly ContentPresenter delivery = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch }, devices = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private readonly SoftButton readAll, clear;
    private (string Mode, bool Allowed)? shown;
    private List<NoticePeer>? peers;

    public NotificationsPage(AppServices services, NoticesModel model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var about = new SettingsSection(Texts.Notify_About);
        foreach (var s in Rust.NoticeSettings()) about.Add(new SettingsRow(s.title, s.detail, Fields.Switch(services.Prefs.Bool(s.key), on => services.Prefs.Set(s.key, on), s.title).Id("fd.settings.notify." + s.key[(s.key.LastIndexOf('.') + 1)..])));
        readAll = SoftButton.Action(Texts.Notice_MarkAllRead, model.MarkAllRead, height: 24).Id("fd.settings.notify.readAll");
        clear = SoftButton.Action(Texts.Notify_Clear, destructive: true, height: 24).Confirm(Texts.Notify_ClearAsk, "", model.ClearHistory, Texts.Notify_Clear, destructive: true).Id("fd.settings.notify.clear");
        var history = new SettingsSection(Texts.Notify_History, Texts.Notify_HistoryDetail, accessory: Kit.Row(6, readAll, clear)) { new NoticeHistory(model, MostHistory).Pad(8, 0, 8, 0) };
        Content = Kit.Column(0, delivery, about, devices, history);
        // What Windows allows may have changed while its settings were open.
        this.While(() => { model.Changed += Draw; services.Activated += Draw; Draw(); }, () => { model.Changed -= Draw; services.Activated -= Draw; });
    }

    private void Draw()
    {
        readAll.IsEnabled = model.Unread > 0;
        clear.IsEnabled = model.History.Count > 0;
        foreach (var b in new[] { readAll, clear }) b.Opacity = b.IsEnabled ? 1 : 0.5;
        if (shown != (model.Mode, model.SystemAllowed))
        {
            shown = (model.Mode, model.SystemAllowed);
            delivery.Content = Delivery();
        }
        if (peers is not null && model.Peers.SequenceEqual(peers)) return;
        peers = [.. model.Peers];
        devices.Content = Devices();
    }

    private SettingsSection Delivery()
    {
        var prefs = services.Prefs;
        var section = new SettingsSection(Texts.Notify_Delivery)
        {
            new SettingsRow(Texts.Notify_System, Texts.Notify_SystemDetail, Fields.Picker(model.Mode,
                [new("off", Texts.Notify_Off), new("notifications", Texts.Notify_Only), new("sound", Texts.Notify_SoundOnly), new("notifications-and-sound", Texts.Notify_WithSound)],
                mode => prefs.Set(NoticesModel.ModeKey, mode), Texts.Notify_System, segmented: false).With(p => p.MinWidth = 224).Id("fd.settings.notify.mode")),
        };
        if (!model.SystemAllowed && NoticesModel.ShowsBanner(model.Mode))
        {
            section.Add(new SettingsRow(Texts.Notify_Denied, Texts.Notify_DeniedDetail, SoftButton.Action(Texts.Notify_OpenSettings, model.OpenSystemSettings, height: 24).Id("fd.settings.notify.windows")));
        }
        section.Add(new SettingsRow(Texts.Notify_Sound, Texts.Notify_SoundDetail, Fields.Switch(NoticesModel.PlaysSound(model.Mode), on => prefs.Set(NoticesModel.ModeKey, NoticesModel.WithSound(model.Mode, on)), Texts.Notify_Sound).Id("fd.settings.notify.sound")));
        section.Add(new SettingsRow(Texts.Notify_InApp, Texts.Notify_InAppDetail, Fields.Switch(prefs.Bool(NoticesModel.InAppKey), on => prefs.Set(NoticesModel.InAppKey, on), Texts.Notify_InApp).Id("fd.settings.notify.inApp")));
        section.Add(new SettingsRow(Texts.Notify_Badge, Texts.Notify_BadgeDetail, Fields.Switch(prefs.Bool(NoticesModel.BadgeKey), on => prefs.Set(NoticesModel.BadgeKey, on), Texts.Notify_Badge).Id("fd.settings.notify.badge")));
        return section;
    }

    private SettingsSection Devices()
    {
        var section = new SettingsSection(Texts.Notify_Devices, Texts.Notify_DevicesDetail);
        if (model.Peers.Count == 0) section.Add(new SettingsRow(Texts.Notify_NoDevice, Texts.Notify_NoDeviceDetail));
        foreach (var p in model.Peers)
        {
            var dot = new Ellipse { Width = 8, Height = 8, Fill = p.active ? Tokens.Brush("Done") : Tokens.Brush("FgMuted", 0.5) };
            section.Add(new SettingsRow(NameOf(p.platform), p.active ? Texts.Notify_InUse : Texts.Notify_Away, dot).Id("fd.settings.notify.peer"));
        }
        return section;
    }

    private static string NameOf(string platform) => platform switch
    {
        "ios" => Texts.Notify_IPhone, "macos" => Texts.Notify_Mac, "windows" => Texts.Notify_Windows, "android" => Texts.Notify_Android,
        { Length: > 0 } => char.ToUpper(platform[0], System.Globalization.CultureInfo.InvariantCulture) + platform[1..], _ => platform,
    };
}
