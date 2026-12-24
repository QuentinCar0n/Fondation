using uniffi.fondation_client_core;

namespace Fondation.App.Core;

public sealed partial class CoreClient
{
    IPresence ICoreClient.MakePresence(DeviceState state) => new Presence(client, state);

    /// <summary>The core makes it on first use: it keeps the id of this device in the settings.</summary>
    private sealed class Presence(FondationClient client, DeviceState state) : IPresence
    {
        private readonly Lazy<NoticePresence?> made = new(() =>
        {
            try { return new NoticePresence(client, state, "windows"); }
            // The settings cannot be written: the other devices do not hear of this one.
            catch (StateException) { return null; }
        });

        public Task<PresenceUpdate?> ReportAsync(bool active, string? thread, bool heartbeat, long nowMs) => Ask(p => p.Report(active, thread, heartbeat, nowMs));
        public Task<PresenceUpdate?> RefreshAsync(long nowMs) => Ask(p => p.RefreshIfStale(nowMs));
        public Task TellReadAsync(string thread) => Ask(async p => { await p.TellRead(thread); return null; });

        private async Task<PresenceUpdate?> Ask(Func<NoticePresence, Task<PresenceUpdate?>> call)
        {
            try { return made.Value is { } p ? await call(p) : null; }
            catch (ObjectDisposedException) { return null; }
        }
    }
}
