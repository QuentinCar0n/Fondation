using System.Net.NetworkInformation;
using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Issues;

/// <summary>
/// The map of the links between machines: this PC, those it links to, and those only they know. The graph and its
/// texts are the core's (<c>logic/network/link_map</c>). Lives on the UI thread.
/// </summary>
internal sealed class LinkMapModel : IDisposable
{
    private readonly AppModel app;
    private readonly Dictionary<string, MachineLinks> links = [];
    private string? relay;
    private int round;

    public LinkMapModel(AppModel app)
    {
        this.app = app;
        Offline = !NetworkInterface.GetIsNetworkAvailable();
        NetworkChange.NetworkAvailabilityChanged += Network;
        Map = Build();
    }

    public event Action? Changed;

    public string PeersJson { get; private set; } = "[]";
    public LinkMap Map { get; private set; }
    public bool Offline { get; private set; }

    /// <summary>The field "Find a machine" of the page: the others are dimmed.</summary>
    public string Find { get; set { field = value; Changed?.Invoke(); } } = "";

    /// <summary>0.5 to 2.5.</summary>
    public double Zoom { get; private set; } = 1;

    public string? Selected { get; private set; }
    public HashSet<string> Picked { get; } = [];
    public bool Expanded { get; private set; }

    public LinkNode Me => Map.nodes[0];
    public LinkNode? Node(string id) => Map.nodes.Find(n => n.id == id);
    public string NameOf(string id) => Node(id)?.name ?? id;
    public bool Matches(LinkNode n) => Find.Length == 0 || n.name.Contains(Find, StringComparison.CurrentCultureIgnoreCase);

    /// <summary>Asks for the sheet: the source (null: this PC) and the machines already chosen.</summary>
    public event Action<string?, IReadOnlyList<string>>? SheetAsked;

    public void AskSheet(string? source, params IEnumerable<string> preset) => SheetAsked?.Invoke(source == Me.id ? null : source, [.. preset]);

    /// <summary>"Link several…": from the linked machine that is chosen, else from this PC.</summary>
    public void AskSeveral() => AskSheet(Selected is { } id && Node(id)?.kind == LinkNodeKind.Peer ? id : null);

    public void SetZoom(double zoom)
    {
        Zoom = Math.Clamp(zoom, 0.5, 2.5);
        Changed?.Invoke();
    }

    public void Expand(bool on)
    {
        Expanded = on;
        Draw();
    }

    public void Select(string? id)
    {
        Selected = id;
        Error = "";
        Changed?.Invoke();
    }

    /// <summary>The next (1) or the previous (-1) machine the search leaves, around the ends.</summary>
    public void Step(int by)
    {
        var list = Map.nodes.Where(Matches).ToList();
        if (list.Count == 0) return;
        var at = list.FindIndex(n => n.id == Selected);
        if (at < 0) at = by > 0 ? -1 : list.Count;
        Select(list[(at + by + list.Count) % list.Count].id);
    }

    public void TogglePicked()
    {
        if (Selected is not { } id || id == Me.id) return;
        if (!Picked.Remove(id)) Picked.Add(id);
        Changed?.Invoke();
    }

    public LinkNodeDetails? Details => Selected is { } id ? Rust.LinkNodeDetails(Map, id, links.GetValueOrDefault(id)) : null;

    public async Task LoadAsync()
    {
        var mine = ++round;
        var peers = await app.Core.GetAsync("/api/peers");
        if (mine != round) return;
        if (peers.Ok) PeersJson = peers.Body;
        var ids = Rust.LinkMap(Input()).nodes.Where(n => n.kind == LinkNodeKind.Peer).Select(n => n.id).ToList();
        foreach (var gone in links.Keys.Except(ids).ToList()) links.Remove(gone);
        foreach (var id in ids) links.TryAdd(id, new MachineLinks.Loading());
        Draw();
        await Task.WhenAll(ids.Select(async id =>
        {
            var answer = await app.Core.RunAsync(Rust.MachineLinksPlan(id));
            if (mine != round) return;
            links[id] = Rust.MachineLinks((ushort)answer.Status, answer.Body);
            Draw();
        }));
        var cloud = await app.Core.GetAsync("/api/cloud/status");
        if (mine != round) return;
        relay = cloud.Json is { } json && json.TryGetProperty("relay", out var state) ? state.GetString() ?? "offline" : "offline";
        Draw();
    }

    // Forget

    public string Error { get; private set; } = "";

    /// <summary>The link being forgotten, or null.</summary>
    public LinkEdge? Forgetting { get; private set; }

    public async Task ForgetAsync(LinkEdge edge)
    {
        if (Forgetting is not null) return;
        (Forgetting, Error) = (edge, "");
        Changed?.Invoke();
        var answer = await app.Core.RunAsync(Rust.UnlinkPlan(Me.id, edge.from, edge.to));
        Forgetting = null;
        Error = Rust.MapLinkFailure((ushort)answer.Status, answer.Body, Texts.Connection_ThisPc) ?? "";
        Changed?.Invoke();
        await LoadAsync();
    }

    // The address of this PC, for the machines that link it

    public string MyAddress()
    {
        var port = (ushort)(app.Core.BaseUrl?.Port ?? 7433);
        return Rust.MyLinkAddress(TailscaleIp(), System.Net.Dns.GetHostName(), port, false);
    }

    /// <summary>The address in the range of Tailscale, when this PC has one.</summary>
    private static string? TailscaleIp()
    {
        try
        {
            return NetworkInterface.GetAllNetworkInterfaces().Where(n => n.OperationalStatus == OperationalStatus.Up)
                .SelectMany(n => n.GetIPProperties().UnicastAddresses).Select(a => a.Address.GetAddressBytes())
                .Where(b => b.Length == 4 && b[0] == 100 && b[1] is >= 64 and < 128).Select(b => string.Join('.', b)).FirstOrDefault();
        }
        catch (NetworkInformationException) { return null; }
    }

    private LinkMapInput Input() => new(app.Facts.Machine?.Id is { Length: > 0 } id ? id : "this", app.Core.Shell?.EnvironmentName ?? "", Texts.Connection_ThisPc,
        app.Core.BaseUrl?.ToString().TrimEnd('/') ?? "", app.Core.Connection == CoreConnection.Online, PeersJson, [], new(links), relay, Expanded);

    private LinkMap Build() => Rust.LinkMap(Input());

    private void Draw()
    {
        Map = Build();
        if (Selected is { } id && Node(id) is null) Selected = null;
        Picked.RemoveWhere(p => Node(p) is null);
        Changed?.Invoke();
    }

    private void Network(object? _, NetworkAvailabilityEventArgs e) => app.Post(() => { Offline = !e.IsAvailable; Changed?.Invoke(); });

    public void Dispose() => NetworkChange.NetworkAvailabilityChanged -= Network;
}

/// <summary>"Link several machines": one access for all, one machine after the other.</summary>
internal sealed class LinkSheetModel
{
    private readonly AppModel app;
    private readonly LinkMapModel map;
    private readonly string? source;
    private readonly List<string> preset;
    private readonly HashSet<string> selected, linking = [];
    private readonly Dictionary<string, LinkOutcome> outcomes = [];

    public LinkSheetModel(AppModel app, LinkMapModel map, string? source, IReadOnlyList<string> preset)
    {
        (this.app, this.map, this.source, this.preset) = (app, map, source, [.. preset]);
        selected = [.. preset];
        Address = map.MyAddress();
    }

    public event Action? Changed;

    public MapLinkSheet Sheet => Rust.MapLinkSheet(new MapLinkSheetInput(map.Map, source, preset, [.. selected], new(outcomes), [.. linking], AlsoBack, Busy));

    public bool Busy { get; private set; }
    public bool AlsoBack { get; set { field = value; Changed?.Invoke(); } } = true;

    /// <summary>One of the core's levels.</summary>
    public string Access { get; set { field = value; Changed?.Invoke(); } } = "auto";
    public string Address { get; set; }

    /// <summary>Something was tried: the button that closes says Done.</summary>
    public bool Tried => outcomes.Count > 0;

    public void Pick(string id, bool on)
    {
        if (on) selected.Add(id); else selected.Remove(id);
        Changed?.Invoke();
    }

    public void PickAll()
    {
        var sheet = Sheet;
        selected.Clear();
        if (!sheet.allSelected) selected.UnionWith(sheet.rows.Where(r => !r.done).Select(r => r.id));
        Changed?.Invoke();
    }

    public async Task LinkAsync()
    {
        var sheet = Sheet;
        if (Busy || sheet.chosen.Count == 0) return;
        Busy = true;
        linking.UnionWith(sheet.chosen);
        Changed?.Invoke();
        foreach (var id in sheet.chosen)
        {
            var me = id == map.Me.id;
            if (await AskAsync(source, me ? null : id) is { } why) outcomes[id] = new LinkOutcome.Failed(why);
            else if (!AlsoBack) outcomes[id] = new LinkOutcome.Linked(null);
            else
            {
                // Back: the target links the source.
                var back = await AskAsync(me ? null : id, source);
                outcomes[id] = new LinkOutcome.Linked(back);
                if (back is not null) app.Toasts.Show(Shell.ToastKind.Error, Texts.LinkSheet_BackFailed.Fill(("name", map.NameOf(id)), ("source", sheet.sourceName)), back);
            }
            linking.Remove(id);
            Changed?.Invoke();
        }
        selected.Clear();
        selected.UnionWith(outcomes.Where(o => o.Value is LinkOutcome.Failed).Select(o => o.Key));
        Busy = false;
        Changed?.Invoke();
        await map.LoadAsync();
        Changed?.Invoke();
    }

    /// <summary>Null when the link is made.</summary>
    private async Task<string?> AskAsync(string? from, string? to)
    {
        var request = new LinkRequest(from, to, Access, Address, map.Me.name);
        if (Rust.MapLinkPlan(request, map.PeersJson, Shell.ThreadBannersViewModel.Now) is not { } plan) return Rust.LinkNotConnected();
        var answer = await app.Core.RunAsync(plan);
        return Rust.MapLinkFailure((ushort)answer.Status, answer.Body, Texts.Connection_ThisPc);
    }
}
