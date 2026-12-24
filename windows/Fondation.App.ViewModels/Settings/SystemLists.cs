using System.Text.Json;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Settings;

/// <summary>The archived threads of the machine. Lives on the UI thread.</summary>
public sealed class ArchivedThreads(AppModel app)
{
    private readonly HashSet<string> busy = [];
    private string last = "";

    public event Action? Changed;

    /// <summary>Null until the machine answered once.</summary>
    internal IReadOnlyList<ThreadView>? Threads { get; private set; }

    public bool Busy(string id) => busy.Contains(id);

    public async Task LoadAsync()
    {
        var answer = await app.Core.GetAsync("/api/threads/archived");
        if (!answer.Ok || (Threads is not null && answer.Body == last)) return;
        last = answer.Body;
        Threads = Rust.ThreadList(answer.Body);
        Changed?.Invoke();
    }

    internal async Task RestoreAsync(IReadOnlyList<ThreadView> threads)
    {
        if (threads.Count == 0) return;
        Hold(threads.Select(t => t.id), true);
        var answer = await app.Core.PostAsync("/api/threads/archive", new { thread_ids = threads.Select(t => t.id), archived = false });
        Hold(threads.Select(t => t.id), false);
        var failures = answer.Ok ? Failures(answer) : [.. threads.Select(_ => answer.Failure)];
        var done = threads.Count - failures.Count;
        if (failures.Count > 0) app.Toasts.Show(ToastKind.Error, failures.Count == 1 ? Texts.Archive_OneFailed : Texts.Archive_ManyFailed.Fill(("n", failures.Count)), failures[0]);
        if (done > 0) app.Toasts.Show(ToastKind.Success, done == 1 ? Texts.Archive_OneDone : Texts.Archive_ManyDone.Fill(("n", done)));
        await LoadAsync();
        await app.Core.RefreshAsync();
    }

    public async Task DeleteAsync(string id)
    {
        Hold([id], true);
        var answer = await app.Core.DispatchAsync(new { type = "delete_thread", thread_id = id });
        Hold([id], false);
        await LoadAsync();
        if (!answer.Ok) app.Toasts.Show(ToastKind.Error, Texts.Archive_ActionFailed, answer.Failure);
    }

    /// <summary>The machine answers for each thread: those it refused have a reason.</summary>
    private static List<string> Failures(CoreAnswer answer) =>
        answer.Json is { ValueKind: JsonValueKind.Object } o && o.TryGetProperty("failures", out var list) && list.ValueKind == JsonValueKind.Array
            ? [.. list.EnumerateArray().Select(f => f.ValueKind == JsonValueKind.Object && (f.TryGetProperty("message", out var m) || f.TryGetProperty("error", out m)) ? m.ToString() : f.ToString())] : [];

    private void Hold(IEnumerable<string> ids, bool on)
    {
        foreach (var id in ids) if (on) busy.Add(id); else busy.Remove(id);
        Changed?.Invoke();
    }
}

/// <param name="Uses">"{variable} ({provider})", for the question before it goes.</param>
public sealed record SecretProvider(string Id, string Kind, string Label, string Account, IReadOnlyList<string> Uses);

/// <summary>The 1Password accounts the machine reads variables from (SettingsW3Secrets.swift). Lives on the UI thread.</summary>
public sealed class SecretProviders(AppModel app)
{
    public const string OnePassword = "one_password";
    private const string Path = "/api/secret-providers";

    public event Action? Changed;
    public IReadOnlyList<SecretProvider>? List { get; private set; }
    public bool ToolInstalled { get; private set; } = true;
    public bool Failed { get; private set; }

    public async Task LoadAsync()
    {
        var answer = await app.Core.GetAsync(Path);
        Failed = answer.Json is not { ValueKind: JsonValueKind.Object };
        if (answer.Json is { ValueKind: JsonValueKind.Object } o)
        {
            ToolInstalled = !o.TryGetProperty("op_installed", out var op) || op.ValueKind != JsonValueKind.False;
            List = o.TryGetProperty("providers", out var all) && all.ValueKind == JsonValueKind.Array ? [.. all.EnumerateArray().Select(Read)] : [];
        }
        Changed?.Invoke();
    }

    private static SecretProvider Read(JsonElement p)
    {
        static string Text(JsonElement o, string key) => o.ValueKind == JsonValueKind.Object && o.TryGetProperty(key, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString()! : "";
        var config = p.TryGetProperty("config", out var c) ? c : default;
        var uses = p.TryGetProperty("uses", out var u) && u.ValueKind == JsonValueKind.Array ? u.EnumerateArray().Select(x => $"{Text(x, "name")} ({Text(x, "instance")})").ToList() : [];
        return new(Text(p, "id"), Text(config, "kind"), Text(config, "label"), Text(config, "account"), uses);
    }

    /// <summary>Null, or what the machine says of it.</summary>
    public async Task<string?> SaveAsync(string? id, string label, string account)
    {
        id ??= NewId(label, [.. (List ?? []).Select(p => p.Id)]);
        var answer = await app.Core.RequestAsync("PUT", $"{Path}/{Uri.EscapeDataString(id)}", JsonSerializer.Serialize(new { kind = OnePassword, label, account }));
        if (!answer.Ok) return answer.Failure;
        await LoadAsync();
        return null;
    }

    public async Task RemoveAsync(string id)
    {
        var answer = await app.Core.RequestAsync("DELETE", $"{Path}/{Uri.EscapeDataString(id)}");
        if (!answer.Ok) app.Toasts.Show(ToastKind.Error, Texts.Secrets_RemoveFailed, answer.Failure);
        await LoadAsync();
    }

    public static bool IsReference(string text) => text.Length <= 1024 && !text.Contains('\n') && !text.Contains('\r') && text.StartsWith("op://", StringComparison.Ordinal);

    /// <summary>Null when the machine could read the secret; else why not. The value stays there.</summary>
    public async Task<string?> CheckAsync(string provider, string reference)
    {
        using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(40));
        var answer = await app.Core.PostAsync(Path + "/check", new { provider, reference }, stop.Token);
        if (answer.Json is not { ValueKind: JsonValueKind.Object } o) return answer.Failure;
        if (o.TryGetProperty("status", out var s) && s.ValueEquals("resolved")) return null;
        return o.TryGetProperty("detail", out var d) && d.ValueKind == JsonValueKind.String ? d.GetString() : answer.Failure;
    }

    /// <summary>"My Work" is "my-work", then "my-work-2".</summary>
    internal static string NewId(string label, IReadOnlyCollection<string> taken)
    {
        var id = string.Concat(label.ToLowerInvariant().Select(c => char.IsLetterOrDigit(c) ? c : '-')).Trim('-', '_');
        if (id.Length == 0 || !char.IsAscii(id[0])) id = "onepassword";
        id = id[..Math.Min(56, id.Length)];
        var next = id;
        for (var n = 2; taken.Contains(next); n++) next = $"{id}-{n}";
        return next;
    }
}
