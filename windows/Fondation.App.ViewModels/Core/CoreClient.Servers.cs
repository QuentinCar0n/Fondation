using uniffi.fondation_client_core;

namespace Fondation.App.Core;

/// <summary>The web servers that run on this PC, found by the core among the ports that are open.</summary>
internal interface IServerSearch
{
    Task<List<LocalServer>> ServersAsync(List<PortListener> listeners, List<ProcessParent> parents, List<string> configured);
}

public sealed partial class CoreClient : IServerSearch
{
    async Task<List<LocalServer>> IServerSearch.ServersAsync(List<PortListener> listeners, List<ProcessParent> parents, List<string> configured)
    {
        try { return await client.LocalServers(listeners, parents, (ushort)(BaseUrl?.Port ?? 0), (uint)Environment.ProcessId, configured); }
        catch (ObjectDisposedException) { return []; }
    }
}
