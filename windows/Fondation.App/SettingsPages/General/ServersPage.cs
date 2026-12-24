using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.SettingsPages;

/// <summary>Settings > MCP servers (ToolsSettingsPage): the servers of the machine, and those the agents of this PC have in their files.</summary>
public sealed partial class ServersPage : UserControl
{
    private readonly AppServices services;
    private readonly McpServersModel model;
    private readonly SettingsSection servers, found;
    private readonly TextBlock notice = Kit.Text("", 12.5, "ErrorText", wrap: true).Pad(12, -12, 12, 16);
    private string from = "";

    public ServersPage(AppServices services)
    {
        this.services = services;
        IsTabStop = false;
        var rows = new Rows(services);
        model = new McpServersModel(services);
        var add = SoftButton.Action(Texts.Servers_Add, () => Edit(null), height: 24, icon: AppIcon.Add).Id("fd.settings.mcp.add");
        servers = new SettingsSection(Texts.Servers_Title, accessory: add).Id(SettingsSearch.Anchor(Texts.Servers_Title));
        var agents = new ContentPresenter();
        found = new SettingsSection(Texts.Servers_Found, Texts.Servers_FoundDetail, accessory: agents).Id(SettingsSearch.Anchor(Texts.Servers_Found));
        Content = rows.Scoped(() =>
        {
            add.IsEnabled = services.Scope.IsAll && services.Core.Connection == Core.CoreConnection.Online;
            DrawServers();
            // The sections stay: the project only locks them.
            foreach (var s in new FrameworkElement[] { servers, found, notice }) if (s.Parent is Panel p) p.Children.Remove(s);
            return Kit.Column(0, rows.ScopeBar("tools", on: true),
                services.Scope.IsAll ? null : Kit.Text(Texts.Servers_ProjectNote, 12.5, "SettingsMuted", wrap: true).Pad(12, 0, 12, 14), servers, notice, found);
        });
        void Agents() => agents.Content = model.Agents.Count == 0 ? null
            : Rows.Wide(Fields.Picker(from, [new("", Texts.Servers_AllAgents), .. model.Agents.Select(a => new PickerOption(a, a))], v => { from = v; DrawFound(); }, Texts.Servers_From, false), 160);
        void Draw() { DrawServers(); Agents(); DrawFound(); }
        this.While(() => { model.Changed += Draw; _ = model.LoadAsync(); _ = model.ScanAsync(); }, () => model.Changed -= Draw);
        Draw();
    }

    private void DrawServers()
    {
        servers.Clear();
        notice.Say(model.Notice);
        if (model.Groups is not { } groups) { servers.Add(new SettingsRow(Texts.Servers_Checking)); return; }
        if (groups.Count == 0)
        {
            servers.Add(new SettingsRow(Texts.Servers_None, services.Core.Connection == Core.CoreConnection.Online ? Texts.Servers_NoneDetail : Texts.Servers_NoneOffline, icon: AppIcon.Extension));
            return;
        }
        foreach (var g in groups)
        {
            if (groups.Count > 1) servers.Add(Kit.Text(g.title, 12, "SettingsMuted", FontWeights.Medium).Heading(3).Pad(12, 10, 12, 2));
            foreach (var s in g.servers) servers.Add(Row(s));
        }
    }

    private SettingsRow Row(McpServerRow s)
    {
        var free = services.Scope.IsAll;
        UIElement? chip = s.chip is not { } c ? null : Kit.Row(6,
            new Border { Width = 8, Height = 8, CornerRadius = new CornerRadius(4), Background = c.tone switch { McpServerTone.Good => Tokens.Fixed(0x22C55E), McpServerTone.Warning => Tokens.Fixed(0xF59E0B), _ => Tokens.Brush("SettingsMuted", 0.6) } },
            Kit.Text(c.label, 12, "SettingsMuted")).Tip(c.detail).Named($"{c.label}. {c.detail}");
        var busy = model.Busy(s.name);
        var action = s.action switch
        {
            McpServerAction.SignIn => SoftButton.Action(Texts.Servers_SignIn, () => _ = SignIn(s.name), prominent: true, height: 24).Named(Texts.Servers_SignInName.Fill(("name", s.name))),
            McpServerAction.SignOut => SoftButton.Action(busy ? Texts.Servers_SigningOut : Texts.Servers_SignOut, () => _ = model.SignOutAsync(s.name), height: 24).Named(Texts.Servers_SignOutName.Fill(("name", s.name))),
            McpServerAction.CheckAgain => SoftButton.Action(busy ? Texts.Servers_CheckBusy : Texts.Servers_Check, () => _ = model.CheckAsync(s.name), height: 24).Named(Texts.Servers_CheckName.Fill(("name", s.name))),
            _ => null,
        };
        if (action is not null) action.IsEnabled = !busy;
        var more = SoftButton.OfIcon(AppIcon.More, Texts.Servers_More.Fill(("name", s.name)), rest: "SettingsMuted").Id("fd.settings.mcp.more." + s.name);
        more.IsEnabled = free;
        more.Click += (_, _) =>
        {
            var edit = new MenuFlyoutItem { Text = Texts.Servers_Edit };
            edit.Click += (_, _) => { if (Rust.McpServerDraft(s.json) is { } d) Edit(d); };
            var remove = new MenuFlyoutItem { Text = Texts.Servers_Remove, Foreground = Tokens.Brush("ToneDanger") };
            remove.Click += async (_, _) =>
            {
                if (await Dialogs.AskAsync(XamlRoot, Texts.Servers_RemoveTitle.Fill(("name", s.name)), s.signedIn ? Texts.Servers_RemoveSigned : Texts.Servers_RemoveDetail, Texts.Servers_Remove, true)) await model.RemoveAsync(s.name);
            };
            new MenuFlyout { Items = { edit, remove } }.ShowAt(more);
        };
        return new SettingsRow(s.name, s.detail, Kit.Row(8, chip, action,
            Fields.Switch(s.enabled, on => _ = model.EnableAsync(s, on), Texts.Servers_Enable.Fill(("name", s.name))).With(w => w.IsEnabled = free), more),
            extra: Kit.Icon(s.remote ? AppIcon.Globe : AppIcon.Terminal, 13, "SettingsMuted"));
    }

    private async Task SignIn(string name)
    {
        await McpSignInDialog.ShowAsync(XamlRoot, services, name);
        await model.LoadAsync();
    }

    private void DrawFound()
    {
        found.Clear();
        if (model.Found is not { } all) { found.Add(new SettingsRow(Texts.Servers_Reading)); return; }
        var list = all.Where(s => from.Length == 0 || s.agents.Contains(from)).ToList();
        if (list.Count == 0) { found.Add(new SettingsRow(Texts.Servers_FoundNone, Texts.Servers_FoundNoneDetail, icon: AppIcon.Extension)); return; }
        Grid Line(UIElement name, UIElement address, UIElement agents, UIElement? end, double height) =>
            Kit.Line(8, ("184", name), ("*", address), ("168", agents), ("62", end ?? new Border())).With(g => { g.MinHeight = height; g.Padding = new Thickness(12, 0, 12, 0); });
        TextBlock Head(string text) => Kit.Text(text, 12, "SettingsMuted");
        found.Add(Line(Head(Texts.Servers_Server), Head(Texts.Servers_Address), Head(Texts.Servers_FromColumn), null, 32));
        foreach (var s in list)
        {
            var added = model.Names.Contains(s.name);
            var add = SoftButton.Action(added ? Texts.Servers_Added : Texts.Servers_AddOne, () => Edit(s.draft, s), height: 24).Named(Texts.Servers_AddName.Fill(("name", s.name)), "fd.settings.mcp.found." + s.name);
            add.IsEnabled = !added && services.Scope.IsAll;
            // A button that is off shows no tooltip: the cell has it.
            var cell = new Grid { Background = Tokens.Clear, Children = { add } }.Tip(added ? Texts.Servers_AddedTip : "");
            found.Add(Line(Kit.Row(6, Kit.Icon(s.remote ? AppIcon.Globe : AppIcon.Terminal, 14, "SettingsMuted"), Kit.Text(s.name, 14, "SettingsStrong", FontWeights.Medium)),
                Kit.Text(s.address, 12, "SettingsMuted", mono: true).Tip(s.address), Kit.Text(string.Join(", ", s.agents), 12, "SettingsMuted"), cell, 42));
        }
    }

    /// <param name="draft">Null: a new server.</param>
    /// <param name="copied">The server of an agent the draft comes from.</param>
    private void Edit(McpServerDraft? draft, AgentMcpServer? copied = null) => Sheets.Show(services, close => new McpEditor(model, draft, copied, close).View);
}

/// <summary>Add or edit a server (McpServerEditor). What is wrong with the name and the address shows at once, the rest after a save that was refused.</summary>
internal sealed class McpEditor
{
    private readonly McpServersModel model;
    private readonly StackPanel body = new() { Spacing = 14 };
    private TextBlock nameProblem = Sheets.Problem(), addressProblem = Sheets.Problem(), clientProblem = Sheets.Problem();
    private readonly List<TextBlock> variableProblems = [];
    private readonly SoftButton save;
    private McpServerDraft draft;
    private bool refused;

    public FrameworkElement View { get; }

    public McpEditor(McpServersModel model, McpServerDraft? start, AgentMcpServer? copied, Action close)
    {
        this.model = model;
        draft = start ?? new McpServerDraft(null, true, "", false, "", "", "", [], false, "", "", false, "", "");
        var title = copied is not null ? Texts.Servers_AddName.Fill(("name", copied.name)) : draft.editing is { } e ? Texts.Servers_EditTitle.Fill(("name", e)) : Texts.Servers_NewTitle;
        save = SoftButton.Action(draft.editing is null ? Texts.Servers_Add : Texts.Servers_Save, () => _ = SaveAsync(close), prominent: true).Id("fd.mcpEditor.save");
        Draw();
        var dropped = copied is not { dropped.Count: > 0 } ? null : Kit.Text(Texts.Servers_Dropped.Fill(("list", string.Join(", ", copied.dropped))), 12, "Amber", wrap: true);
        View = Sheets.Frame(560, title, copied is null ? Texts.Servers_Every : Texts.Servers_EveryCopy, Kit.Column(14, dropped, body), SoftButton.Action(Texts.Setting_Cancel, close), save);
        Check();
    }

    private TextBox Text(string value, string example, Action<string> set, string label, double width = double.NaN) =>
        Fields.Text(value, example, width, mono: true, label: label).With(b => b.TextChanged += (_, _) => { set(b.Text); Check(); });

    private FrameworkElement Secret(string value, string example, Action<string> set, string label, double width = double.NaN)
    {
        var box = new PasswordBox { Password = value, PlaceholderText = example, MinHeight = 28, Height = 28, CornerRadius = new CornerRadius(8), Padding = new Thickness(11, 3, 8, 0), FontSize = 13 };
        if (!double.IsNaN(width)) box.Width = width;
        box.PasswordChanged += (_, _) => { set(box.Password); Check(); };
        return box.Named(label);
    }

    private void Draw()
    {
        body.Children.Clear();
        variableProblems.Clear();
        // The old ones are still in the fields that were just taken away.
        (nameProblem, addressProblem, clientProblem) = (Sheets.Problem(), Sheets.Problem(), Sheets.Problem());
        body.Children.Add(Sheets.Field(Texts.Servers_Name, Text(draft.name, "github", v => draft = draft with { name = v }, Texts.Servers_Name).Id("fd.mcpEditor.name"), nameProblem));
        body.Children.Add(Sheets.Field(Texts.Servers_How, Fields.Picker(draft.remote ? "http" : "local", [new("local", Texts.Servers_Command), new("http", Texts.Servers_Url)],
            v => { draft = draft with { remote = v == "http" }; Draw(); Check(); }, Texts.Servers_How).With(p => p.HorizontalAlignment = HorizontalAlignment.Left).Id("fd.mcpEditor.kind")));
        if (draft.remote) body.Children.Add(Sheets.Field(Texts.Servers_Url, Text(draft.url, "https://example.com/mcp", v => draft = draft with { url = v }, Texts.Servers_Url).Id("fd.mcpEditor.url"), addressProblem));
        else
        {
            body.Children.Add(Sheets.Field(Texts.Servers_Command, Text(draft.command, "npx", v => draft = draft with { command = v }, Texts.Servers_Command).Id("fd.mcpEditor.command"), addressProblem));
            body.Children.Add(Sheets.Field(Texts.Servers_Args, Fields.Area(draft.args, "", 72, Texts.Servers_Args, mono: true).With(b =>
            {
                b.FontSize = 12;
                b.TextChanged += (_, _) => draft = draft with { args = b.Text.Replace('\r', '\n') };
            }).Id("fd.mcpEditor.args")));
        }
        body.Children.Add(Variables());
        if (draft.remote) body.Children.Add(Registration());
    }

    private StackPanel Variables()
    {
        var remote = draft.remote;
        void Set(int i, Func<McpVariable, McpVariable> change) => draft = draft with { variables = [.. draft.variables.Select((v, at) => at == i ? change(v) : v)] };
        var add = SoftButton.Action(remote ? Texts.Servers_AddHeader : Texts.Servers_AddVariable, () =>
        {
            draft = draft with { variables = [.. draft.variables, new("", "", true, null)] };
            Draw();
            Check();
        }, height: 24, icon: AppIcon.Add).Id("fd.mcpEditor.addVariable");
        var column = Kit.Column(8, Kit.Line(8, ("*", Kit.Text(remote ? Texts.Servers_Headers : Texts.Servers_Variables, 12, "SettingsMuted", FontWeights.Medium)), ("Auto", add)));
        for (var n = 0; n < draft.variables.Count; n++)
        {
            var (i, v) = (n, draft.variables[n]);
            var problem = Sheets.Problem();
            variableProblems.Add(problem);
            var kept = v.secret && v.savedAs == v.name;
            var label = (remote ? Texts.Servers_HeaderValue : Texts.Servers_VariableValue).Fill(("name", v.name));
            var example = kept ? Texts.Servers_SavedValue : Texts.Servers_Value;
            FrameworkElement value = v.secret ? Secret(v.value, example, t => Set(i, x => x with { value = t }), label) : Text(v.value, example, t => Set(i, x => x with { value = t }), label);
            var secret = new CheckBox { Content = Kit.Text(Texts.Servers_Secret, 12, "SettingsStrong"), IsChecked = v.secret, MinWidth = 0 };
            // The value goes to the other kind of field.
            secret.Click += (_, _) => { Set(i, x => x with { secret = secret.IsChecked == true }); Draw(); Check(); };
            column.Children.Add(Kit.Column(4, Kit.Line(8,
                ("150", Text(v.name, remote ? "Authorization" : "API_KEY", t => Set(i, x => x with { name = t }), remote ? Texts.Servers_HeaderName : Texts.Servers_VariableName)), ("*", value), ("Auto", secret),
                ("Auto", SoftButton.OfIcon(AppIcon.Close, remote ? Texts.Servers_RemoveHeader : Texts.Servers_RemoveVariable, () =>
                {
                    draft = draft with { variables = [.. draft.variables.Where((_, at) => at != i)] };
                    Draw();
                    Check();
                }, 24, 12, "SettingsMuted"))), problem));
        }
        if (draft.variables.Count > 0) column.Children.Add(Kit.Text(Texts.Servers_Hint, 12, "SettingsMuted", wrap: true));
        return column;
    }

    private StackPanel Registration()
    {
        var column = Kit.Column(8, Kit.Line(8, ("*", Kit.Text(Texts.Servers_Registration, 12, "SettingsMuted", FontWeights.Medium)),
            ("Auto", Fields.Picker(draft.manualClient ? "manual" : "automatic", [new("automatic", Texts.Servers_Automatic), new("manual", Texts.Servers_Manual)],
                v => { draft = draft with { manualClient = v == "manual" }; Draw(); Check(); }, Texts.Servers_Registration))),
            Kit.Text(draft.manualClient ? Texts.Servers_ManualHelp : Texts.Servers_AutomaticHelp, 12, "SettingsMuted", wrap: true));
        if (!draft.manualClient) return column;
        column.Children.Add(Sheets.Field(Texts.Servers_ClientId, Text(draft.clientId, "", v => draft = draft with { clientId = v }, Texts.Servers_ClientId), clientProblem));
        column.Children.Add(Sheets.Field(Texts.Servers_ClientSecret, Secret(draft.clientSecret, draft.clientSecretSaved ? Texts.Servers_SavedValue : Texts.Servers_ClientSecretHint, v => draft = draft with { clientSecret = v }, Texts.Servers_ClientSecret)));
        column.Children.Add(Sheets.Field(Texts.Servers_Issuer, Text(draft.issuer, "https://accounts.example.com", v => draft = draft with { issuer = v }, Texts.Servers_Issuer)));
        column.Children.Add(Sheets.Field(Texts.Servers_TokenEndpoint, Text(draft.tokenEndpoint, "https://oauth2.example.com/token", v => draft = draft with { tokenEndpoint = v }, Texts.Servers_TokenEndpoint)));
        return column;
    }

    private McpDraftProblems Check()
    {
        var p = Rust.McpDraftProblems(draft, [.. model.Names]);
        nameProblem.Say(p.name);
        addressProblem.Say(p.url ?? (refused ? p.command : null));
        clientProblem.Say(refused ? p.clientId : null);
        for (var i = 0; i < Math.Min(variableProblems.Count, p.variables.Count); i++) variableProblems[i].Say(refused ? p.variables[i] : null);
        save.IsEnabled = p.canTry;
        return p;
    }

    private async Task SaveAsync(Action close)
    {
        if (!Check().canSave) { refused = true; Check(); return; }
        close();
        await model.SaveAsync(draft);
    }
}
