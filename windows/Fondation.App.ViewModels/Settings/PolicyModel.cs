using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Settings;

/// <summary>The policy of the organization that manages this machine, when there is one (ManagedPolicyModel). Lives on the UI thread.</summary>
public sealed class PolicyModel(AppModel app)
{
    private long? loadedAt;

    public event Action? Changed;

    /// <summary>Null: not read yet, or a daemon that knows no policy.</summary>
    internal PolicySummary? Summary { get; private set; }

    public string? Denial(string capability) => Summary is { } p ? Rust.PolicyDenial(p, capability) : null;

    public async Task LoadAsync(bool force = false)
    {
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        if (!Rust.PolicyShouldLoad(loadedAt, now, force)) return;
        loadedAt = now;
        var answer = await app.Core.GetAsync("/api/managed-policy");
        // Without an answer the next page asks again.
        if (answer.Status == 0) { loadedAt = null; return; }
        Summary = answer.Ok ? Rust.PolicySummary(answer.Body) : null;
        Changed?.Invoke();
    }
}
