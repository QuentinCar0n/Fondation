using System.Text.Json;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.SettingsPages;

/// <summary>Settings > Archived chats (ArchiveSettingsPage).</summary>
public sealed partial class ArchivePage : UserControl
{
    private readonly AppServices services;
    private readonly ArchivedThreads model;
    private readonly StackPanel list = new();
    private readonly TextBox search = Fields.Text("", Texts.Archive_Search, double.NaN, height: 32).Id("fd.settings.archive.search");
    private readonly SoftButton all = SoftButton.Action(Texts.Archive_All, height: 32, icon: AppIcon.Reset).Id("fd.settings.archive.all");

    public ArchivePage(AppServices services)
    {
        this.services = services;
        model = new ArchivedThreads(services);
        IsTabStop = false;
        var rows = new Rows(services);
        search.TextChanged += (_, _) => Draw();
        all.Does(() => _ = model.RestoreAsync(Shown.Where(t => !ProjectInfo.IsBotProject(t.projectId)).ToList()));
        void Scope() => Draw();
        void Told(CoreEvent e) { if (e is CoreEvent.ShellChanged) services.Post(() => _ = model.LoadAsync()); }
        this.While(() => { model.Changed += Draw; services.Scope.Changed += Scope; services.Core.Event += Told; _ = model.LoadAsync(); },
            () => { model.Changed -= Draw; services.Scope.Changed -= Scope; services.Core.Event -= Told; });
        Content = Kit.Column(0, rows.ScopeBar("archived"), Kit.Line(8, ("*", search), ("Auto", all)).Pad(12, 0, 12, 24), list);
        Draw();
    }

    private string NameOf(string? project) => services.Core.Shell?.Projects.FirstOrDefault(p => p.Id == project && p.Id != ProjectInfo.NoProjectId)?.Name ?? Texts.Archive_NoProject;

    private IEnumerable<ThreadView> Shown
    {
        get
        {
            var q = search.Text.Trim();
            bool Has(string text) => text.Contains(q, StringComparison.CurrentCultureIgnoreCase);
            var scope = services.Scope.Project;
            return (model.Threads ?? []).Where(t => (scope.Length == 0 || t.projectId == scope || (scope == "none" && t.projectId is null or ProjectInfo.NoProjectId)) && (q.Length == 0 || Has(t.title) || Has(NameOf(t.projectId))));
        }
    }

    private void Draw()
    {
        list.Children.Clear();
        var shown = Shown.ToList();
        all.Shown(shown.Any(t => !ProjectInfo.IsBotProject(t.projectId)));
        if (shown.Count == 0)
        {
            var (title, detail) = model.Threads is null ? (Texts.Archive_Loading, Texts.Archive_LoadingDetail) : search.Text.Trim().Length > 0 ? (Texts.Archive_NoMatch, Texts.Archive_NoMatchDetail) : (Texts.Archive_None, Texts.Archive_NoneDetail);
            list.Children.Add(new SettingsSection(Texts.Archive_Title) { new SettingsRow(title, detail, icon: AppIcon.Archive) });
            return;
        }
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        foreach (var g in shown.GroupBy(t => NameOf(t.projectId)))
        {
            list.Children.Add(Kit.Row(8, new ProjectBadge { ProjectName = g.Key, Width = 16, Height = 16 }, Kit.Text(g.Key, 13, "SettingsMuted", FontWeights.SemiBold).Heading(2)).Pad(12, 0, 12, 6));
            var section = new SettingsSection();
            foreach (var t in g) section.Add(Row(t, now));
            list.Children.Add(section);
        }
    }

    private SettingsRow Row(ThreadView t, long now)
    {
        var bot = ProjectInfo.IsBotProject(t.projectId);
        var ago = Ago.Long(t.archivedAtMs ?? t.updatedAtMs, now);
        SoftButton Button(AppIcon icon, string tip, string name, string tint, Action run, string id) =>
            SoftButton.OfIcon(icon, tip, run, rest: tint).Colors(null, "SettingsFill", "SettingsFieldBorder").Named(name, id).With(b => b.IsEnabled = !model.Busy(t.id));
        async void Delete()
        {
            if (await Dialogs.AskAsync(XamlRoot, Texts.Archive_DeleteTitle.Fill(("title", t.title)), Texts.Archive_DeleteMessage, Texts.Archive_Delete, true)) await model.DeleteAsync(t.id);
        }
        void Restore() => _ = model.RestoreAsync([t]);
        var row = new SettingsRow(t.title, ago == "now" ? Texts.Archive_Now : Texts.Archive_Ago.Fill(("time", ago)), Kit.Row(8,
            bot ? null : Button(AppIcon.Reset, Texts.Archive_Unarchive, Texts.Archive_UnarchiveName.Fill(("title", t.title)), "SettingsMuted", Restore, "fd.settings.archive.restore." + t.id),
            Button(AppIcon.Delete, Texts.Archive_Delete, Texts.Archive_DeleteName.Fill(("title", t.title)), "ToneDanger", Delete, "fd.settings.archive.delete." + t.id)));
        var menu = new MenuFlyout();
        if (!bot) menu.Items.Add(new MenuFlyoutItem { Text = Texts.Archive_Unarchive }.With(i => i.Click += (_, _) => Restore()));
        menu.Items.Add(new MenuFlyoutItem { Text = Texts.Archive_DeleteMenu, Foreground = Tokens.Brush("ToneDanger") }.With(i => i.Click += (_, _) => Delete()));
        row.ContextFlyout = menu;
        return row;
    }
}

/// <summary>Settings > Secrets (SecretsSettingsPage): the 1Password accounts that variables read from. No secret comes to this app.</summary>
public sealed partial class SecretsPage : UserControl
{
    private readonly AppServices services;
    private readonly SecretProviders model;

    public SecretsPage(AppServices services)
    {
        this.services = services;
        model = new SecretProviders(services);
        IsTabStop = false;
        this.While(() => { model.Changed += Draw; _ = model.LoadAsync(); }, () => model.Changed -= Draw);
        Draw();
    }

    private void Draw()
    {
        var section = new SettingsSection(Texts.Secrets_Title, Texts.Secrets_Detail, accessory: SoftButton.Action(Texts.Secrets_Add, () => Edit(null), height: 24, icon: AppIcon.Add).Id("fd.settings.secrets.add"));
        if (model.List is not { } list) section.Add(new SettingsRow(model.Failed ? Texts.Secrets_Offline : Texts.ProjectSet_Loading));
        else if (list.Count == 0) section.Add(new SettingsRow(Texts.Secrets_None, Texts.Secrets_NoneDetail));
        else foreach (var p in list)
        {
            var known = p.Kind == SecretProviders.OnePassword;
            section.Add(new SettingsRow(p.Label, known ? Texts.Secrets_One.Fill(("account", p.Account)) : Texts.Secrets_Unknown.Fill(("kind", p.Kind)), Kit.Row(8,
                known ? SoftButton.Action(Texts.Secrets_Edit, () => Edit(p), height: 24).Id("fd.settings.secrets.edit." + p.Id) : null,
                SoftButton.Action(Texts.Secrets_Remove, height: 24).Confirm(Texts.Secrets_RemoveTitle.Fill(("label", p.Label)), p.Uses.Count == 0 ? Texts.Secrets_Unused.Fill(("label", p.Label))
                    : Texts.Secrets_Used.Fill(("label", p.Label)) + "\n\n" + string.Join('\n', p.Uses), () => _ = model.RemoveAsync(p.Id), Texts.Secrets_RemoveProvider, true).Id("fd.settings.secrets.remove." + p.Id))));
        }
        Content = Kit.Column(0, section, model.List is not null && !model.ToolInstalled ? Kit.Text(Texts.Secrets_NoOp, 12.5, "SettingsMuted", wrap: true).Pad(12, -12, 12, 24) : null);
    }

    private void Edit(SecretProvider? p) => Sheets.Show(services, close =>
    {
        var name = Fields.Text(p?.Label ?? "", "Work", double.NaN, label: Texts.Secrets_Name).Id("fd.settings.secrets.name");
        var account = Fields.Text(p?.Account ?? "", "my.1password.com", double.NaN, mono: true, label: Texts.Secrets_Account).Id("fd.settings.secrets.account");
        var problem = Sheets.Problem();
        SoftButton? save = null;
        void Look() => save!.IsEnabled = name.Text.Trim().Length > 0 && account.Text.Trim().Length > 0;
        save = SoftButton.Action(p is null ? Texts.Secrets_Add : Texts.Servers_Save, async () =>
        {
            save!.IsEnabled = false;
            var error = await model.SaveAsync(p?.Id, name.Text.Trim(), account.Text.Trim());
            if (error is null) close(); else { problem.Say(error); Look(); }
        }, prominent: true).Id("fd.settings.secrets.save");
        name.TextChanged += (_, _) => Look();
        account.TextChanged += (_, _) => Look();
        Look();
        return Sheets.Frame(420, p is null ? Texts.Secrets_AddTitle : Texts.Secrets_EditTitle.Fill(("label", p.Label)), "", Kit.Column(14, Sheets.Field(Texts.Secrets_Name, name),
            Kit.Column(6, Sheets.Field(Texts.Secrets_Account, account), Kit.Text(Texts.Secrets_AccountHelp, 12, "SettingsMuted", wrap: true)), problem), SoftButton.Action(Texts.Setting_Cancel, close), save);
    });
}

/// <summary>
/// Where a variable of a provider takes its value: typed, or read from a 1Password account when an agent starts
/// (ProviderSecretSource). For the rows of the area providers.
/// </summary>
public sealed partial class SecretSource : UserControl
{
    /// <param name="provider">The id of the account, or "" for a plain value.</param>
    /// <param name="changed">Account and reference; both "" for a plain value.</param>
    public SecretSource(AppServices services, string label, string provider, string reference, Action<string, string> changed)
    {
        IsTabStop = false;
        var model = new SecretProviders(services);
        var status = "";
        bool? good = null;
        void Draw()
        {
            var known = (model.List ?? []).FirstOrDefault(p => p.Id == provider);
            var source = SoftButton.OfIcon(provider.Length == 0 ? AppIcon.Text : AppIcon.Key, known?.Label ?? Texts.Secrets_Value, rest: "SettingsMuted").Named(Texts.Secrets_Source.Fill(("label", label)));
            source.Click += (_, _) =>
            {
                var menu = new MenuFlyout();
                void Item(string text, string id)
                {
                    var i = new ToggleMenuFlyoutItem { Text = text, IsChecked = id == provider };
                    i.Click += (_, _) => { provider = id; if (id.Length == 0) reference = ""; changed(provider, reference); Draw(); };
                    menu.Items.Add(i);
                }
                Item(Texts.Secrets_Value, "");
                foreach (var p in (model.List ?? []).Where(p => p.Kind == SecretProviders.OnePassword)) Item(p.Label, p.Id);
                menu.ShowAt(source);
            };
            if (provider.Length == 0) { Content = source; return; }
            var problem = Sheets.Problem();
            var box = Fields.Text(reference, "op://Vault/Item/field", 260, mono: true, label: Texts.Secrets_Reference.Fill(("label", label)));
            SoftButton? check = null;
            check = SoftButton.OfIcon(good switch { true => AppIcon.CheckCircle, false => AppIcon.Warning, null => AppIcon.Shield }, status.Length > 0 ? status : Texts.Secrets_CheckTip, async () =>
            {
                check!.Content = new ProgressRing { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0 };
                check.Tip(Texts.Secrets_Checking);
                var failure = await model.CheckAsync(provider, reference);
                (good, status) = failure is null ? (true, Texts.Secrets_Resolved) : (false, failure);
                Draw();
            }, rest: good switch { true => "Done", false => "Removed", null => "SettingsMuted" }).Named(good switch
            {
                true => Texts.Secrets_ResolvedName.Fill(("label", label)), false => Texts.Secrets_FailedName.Fill(("label", label), ("detail", status)), null => Texts.Secrets_CheckName.Fill(("label", label)),
            }).Shown(reference.Length > 0 && SecretProviders.IsReference(reference));
            box.Commit(v =>
            {
                v = v.Trim();
                if (v.Length > 0 && !SecretProviders.IsReference(v)) { problem.Say(Texts.Secrets_BadReference); return; }
                (reference, good, status) = (v, null, "");
                changed(provider, v);
                Draw();
            });
            Content = Kit.Column(4, Kit.Row(6, source, box, check), problem);
        }
        this.While(() => { model.Changed += Draw; _ = model.LoadAsync(); }, () => model.Changed -= Draw);
        Draw();
    }
}
