using System.Text.Json;
using uniffi.fondation_client_core;

namespace Fondation.App.Core;

/// <summary>How the user marked an account in Settings: a color, a badge of 3 letters, a typeface.</summary>
/// <param name="Color">0xRRGGBB, or null: no badge.</param>
public sealed record AccountLook(uint? Color, string Badge, string Font, bool Bold)
{
    public static readonly AccountLook None = new(null, "", "default", false);
}

/// <summary>The providers and accounts of the machine with their models (<c>/api/providers</c>). Lives on the UI thread.</summary>
public sealed class ProviderBook
{
    private readonly ICoreClient core;
    private readonly ProviderBrands brands = new();
    private Dictionary<string, AccountLook> looks = [];

    public ProviderBook(ICoreClient core, Action<Action> post)
    {
        this.core = core;
        core.Event += e => { if (e is CoreEvent.ConnectionChanged { State: CoreConnection.Online }) post(() => _ = LoadAsync()); };
    }

    public event Action? Changed;

    /// <summary>The daemon gave its list once.</summary>
    public bool Loaded { get; private set; }

    internal List<ProviderInfo> List { get; private set; } = [];

    internal ProviderInfo? Of(string? instanceId) => List.Find(p => p.instanceId == instanceId);

    public string Label(string instanceId) => Of(instanceId)?.label ?? instanceId;

    public AccountLook Look(string instanceId) => looks.GetValueOrDefault(instanceId) ?? AccountLook.None;

    /// <summary>The brand of an account by its instance, whatever its name; null: initials are drawn.</summary>
    internal ProviderBrand? Brand(string instanceId)
    {
        var p = Of(instanceId);
        return brands.Resolve([p?.brand, p?.driverKind is { } d && d != "acp" ? d : null, instanceId, p?.label]);
    }

    private List<ProviderAccount> accounts = [];

    /// <summary>Accounts of all providers together.</summary>
    public int AccountCount => accounts.Count;

    internal ProviderAccount? Account(string instanceId) => accounts.Find(a => a.instanceId == instanceId);

    /// <summary>The account to name in the header of a thread; null: there is nothing to tell apart.</summary>
    internal ThreadAccount? ThreadAccount(string? instanceId)
    {
        if (!Loaded || instanceId is not { Length: > 0 }) return null;
        var found = Rust.ThreadAccount(instanceId, accounts, [.. List.Select(p => new ProviderInstanceName(p.instanceId, p.label))], DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        return found.showsBadge ? found : null;
    }

    private async Task LoadAccountsAsync()
    {
        var plan = Rust.ProviderAccountPlan(new ProviderAccountCall.ReadAll(false));
        var answer = await core.GetAsync(plan.path);
        if (!answer.Ok) return;
        try { accounts = Rust.ProviderAccounts(answer.Body); }
        // A daemon older than the accounts.
        catch (LogicException) { return; }
        Changed?.Invoke();
    }

    public async Task LoadAsync()
    {
        var answer = await core.GetAsync("/api/providers");
        if (!answer.Ok || Rust.ProviderList(answer.Body) is not { } list) return;
        List = list;
        looks = Looks(answer);
        brands.Register(list);
        Loaded = true;
        Changed?.Invoke();
        await LoadAccountsAsync();
    }

    private static Dictionary<string, AccountLook> Looks(CoreAnswer answer)
    {
        var found = new Dictionary<string, AccountLook>();
        if (answer.Json is not { ValueKind: JsonValueKind.Array } all) return found;
        foreach (var p in all.EnumerateArray())
        {
            if (!p.TryGetProperty("instance_id", out var id) || !p.TryGetProperty("appearance", out var a) || a.ValueKind != JsonValueKind.Object) continue;
            string Text(string name) => a.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() ?? "" : "";
            var color = Text("accent_color") is { Length: > 0 } hex ? Rust.ProviderColor(hex) ?? 0x64748B : (uint?)null;
            found[id.GetString() ?? ""] = new(color, Text("badge_label"), Text("font_design") is { Length: > 0 } f ? f : "default", Text("font_weight") == "bold");
        }
        return found;
    }
}
