using System.Text.Json;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Automations;

/// <summary>Settings > Scheduled tasks: the list, their options, what the menu of a row does (ScheduledSettingsPage). Lives on the UI thread.</summary>
public sealed class SchedulesModel(AppModel app)
{
    public const string ConfirmDelete = "pref.confirmDelete";
    private readonly Dictionary<string, ScheduleOptions> options = [];
    private int round;

    public event Action? Changed;

    /// <summary>Null: not read yet.</summary>
    internal IReadOnlyList<ScheduledTaskView>? All { get; private set; }

    /// <summary>The first answer came, good or not.</summary>
    public bool Loaded { get; private set; }
    public bool Failed { get; private set; }

    /// <summary>Why a switch did not hold.</summary>
    public string? UpdateError { get; private set; }

    /// <summary>The tasks of the project the settings speak of.</summary>
    internal IReadOnlyList<ScheduledTaskView> Shown => [.. (All ?? []).Where(t => app.Scope.IsAll || t.projectId == app.Scope.Project)];

    internal ScheduleOptions Options(ScheduledTaskView t) => options.TryGetValue(t.id, out var o) ? o : Rust.ScheduleOptions(null, t);

    internal string Line(ScheduledTaskView t) => Rust.ScheduleStatusLine(t, Options(t), AutomationsModel.Clock(app), app.Core.Shell?.Projects.FirstOrDefault(p => p.Id == t.projectId)?.Name ?? t.projectId);

    internal static string OptionsKey(string id) => $"schedule.{id}.options";

    public async Task LoadAsync()
    {
        var mine = ++round;
        var answer = await app.Core.GetAsync("/api/schedules");
        if (mine != round) return;
        Loaded = true;
        var list = answer.Ok ? Rust.ScheduledTasks(answer.Body) : null;
        Failed = list is null;
        if (list is not null) All = list;
        Changed?.Invoke();
        foreach (var t in All ?? [])
        {
            var read = await app.Core.GetAsync("/api/kv/" + Uri.EscapeDataString(OptionsKey(t.id)));
            if (mine != round) return;
            // Without an answer, what is shown stays.
            if (read.Ok) options[t.id] = Rust.ScheduleOptions(read.Body, t);
            else if (read.Status == 404) options.Remove(t.id);
        }
        Changed?.Invoke();
    }

    internal async Task SetEnabledAsync(ScheduledTaskView t, bool on)
    {
        var body = JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(t.json) ?? [];
        body["enabled"] = JsonSerializer.SerializeToElement(on);
        var answer = await app.Core.PostAsync("/api/schedules", body);
        UpdateError = answer.Ok ? null : answer.Body.Trim().Length == 0 ? Texts.Schedule_NoAnswer : answer.Body.Trim();
        await LoadAsync();
    }

    public async Task RunAsync(string id) => Say(ScheduleCall.Run, await app.Core.PostAsync($"/api/schedules/{Uri.EscapeDataString(id)}/run"));

    public async Task DeleteAsync(string id)
    {
        Say(ScheduleCall.Delete, await app.Core.RequestAsync("DELETE", $"/api/schedules/{Uri.EscapeDataString(id)}"));
        await LoadAsync();
    }

    private void Say(ScheduleCall call, CoreAnswer answer)
    {
        if (!answer.Ok) app.Toasts.Show(ToastKind.Error, Rust.ScheduleFailureTitle(call), answer.Failure);
        else if (call == ScheduleCall.Run) _ = LoadAsync();
    }
}

/// <summary>The form of a task (ScheduledTaskEditorSheet). The rules are in the core; the view shows <see cref="Draft"/> and changes it.</summary>
public sealed class ScheduleEditor
{
    private readonly AppModel app;

    internal ScheduleEditor(AppModel app, ScheduledTaskView? task, string project, string provider)
    {
        (this.app, Task) = (app, task);
        Project = project;
        Provider = provider;
        Draft = Rust.ScheduleDraft(task, Rust.ScheduleOptions(null, task), project, provider, Now);
    }

    private string Project { get; }
    private string Provider { get; }
    private static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    internal ScheduledTaskView? Task { get; private set; }
    internal ScheduleDraft Draft { get; set; }
    internal ScheduleOptions Options { get => Draft.options; set => Draft = Draft with { options = value }; }

    public bool Loaded { get; private set; }
    public bool Saving { get; private set; }

    /// <summary>The task was deleted elsewhere while the form is open.</summary>
    public bool Missing { get; private set; }
    public bool Connected => app.Core.Connection == CoreConnection.Online;
    public bool CanSave => Loaded && !Saving && Connected && !Missing;

    /// <summary>Null: not read yet. With <see cref="BotsFailed"/>, they could not be.</summary>
    public IReadOnlyList<(string Id, string Name)>? Bots { get; private set; }
    public bool BotsFailed { get; private set; }

    /// <summary>The address through Fondation Connect, and whether the relay answers; null: there is none.</summary>
    public (string Url, bool Online)? Relay { get; private set; }

    /// <summary>The secret the machine made: shown once, kept nowhere.</summary>
    public string? NewSecret { get; private set; }

    /// <summary>The whole form is another: the view makes it again.</summary>
    public event Action? Changed;

    /// <summary>An alert, by its title and its text.</summary>
    internal event Action<ScheduleProblem>? Problem;

    public string HookUrl => Task is null ? "" : $"{app.Core.BaseUrl?.GetLeftPart(UriPartial.Authority)}/api/hooks/{Task.webhookToken}";

    /// <summary>What the menus list: the projects without those of the bots, unless the task is already in one.</summary>
    public IReadOnlyList<ProjectInfo> Projects => [.. (app.Core.Shell?.Projects ?? []).Where(p => p.Id != ProjectInfo.NoProjectId && (!ProjectInfo.IsBotProject(p.Id) || p.Id == Task?.projectId))];

    public async Task LoadAsync()
    {
        _ = LoadBotsAsync();
        if (Task is { } t)
        {
            var read = await app.Core.GetAsync("/api/kv/" + Uri.EscapeDataString(SchedulesModel.OptionsKey(t.id)));
            if (read.Ok || read.Status == 404) Draft = Rust.ScheduleDraft(t, Rust.ScheduleOptions(read.Ok ? read.Body : null, t), Project, Provider, Now);
            else Problem?.Invoke(new(Texts.Schedule_LoadFailed, Texts.Schedule_LoadFailedDetail));
        }
        Loaded = true;
        Changed?.Invoke();
        await LoadRelayAsync();
    }

    private async Task LoadBotsAsync()
    {
        var answer = await app.Core.GetAsync("/api/bots");
        var list = answer.Json is { } j ? j.ValueKind == JsonValueKind.Array ? j : j.TryGetProperty("bots", out var inner) ? inner : default : default;
        BotsFailed = list.ValueKind != JsonValueKind.Array;
        Bots = BotsFailed ? [] : [.. list.EnumerateArray().Where(b => b.TryGetProperty("id", out _) && b.TryGetProperty("name", out _)).Select(b => (b.GetProperty("id").GetString() ?? "", b.GetProperty("name").GetString() ?? ""))];
        if (Loaded && Options.toBot) Changed?.Invoke();
    }

    private async Task LoadRelayAsync()
    {
        if (Task is null) return;
        var said = (await app.Core.GetAsync("/api/cloud/status")).Json;
        Relay = said is { ValueKind: JsonValueKind.Object } s && s.TryGetProperty("webhooks", out var w) && w.ValueKind == JsonValueKind.Object && w.TryGetProperty("relay_base", out var b) && b.GetString() is { Length: > 0 } root
            ? ($"{root}/{Task.webhookToken}", s.TryGetProperty("relay", out var relay) && relay.ValueKind == JsonValueKind.String && relay.GetString() == "online") : null;
        if (Relay is not null) Changed?.Invoke();
    }

    /// <summary>"Schedule type".</summary>
    public void SetMode(string mode)
    {
        Draft = Rust.ScheduleDraftMode(Draft, mode);
        Changed?.Invoke();
    }

    /// <summary>"Destination": a way to use threads, or <c>bot</c>.</summary>
    public void SetDestination(string value)
    {
        Options = value == "bot" ? Options with { toBot = true, botId = Options.botId ?? Bots?.FirstOrDefault().Id }
            : Options with { toBot = false, botId = null, threadMode = value, threadId = value == "new_thread" ? null : Options.threadId };
        Changed?.Invoke();
    }

    /// <summary>The thread of another project cannot stay the destination.</summary>
    public void SetProject(string id)
    {
        Draft = Draft with { projectId = id, options = Options with { threadId = null } };
        Changed?.Invoke();
    }

    /// <summary>A day of the week goes in or out; the last one stays.</summary>
    public void ToggleDay(long day)
    {
        var days = Options.weekdays;
        if (days.Contains(day)) { if (days.Count > 1) Options = Options with { weekdays = [.. days.Where(d => d != day)] }; }
        else Options = Options with { weekdays = [.. days, day] };
        Changed?.Invoke();
    }

    public void Redraw() => Changed?.Invoke();

    /// <summary>The list was read again: is the task still in it?</summary>
    internal void Look(IReadOnlyList<ScheduledTaskView>? all)
    {
        if (Task is not { } t || all is null) return;
        var now = all.FirstOrDefault(x => x.id == t.id);
        var (gone, moved) = (now is null, now is not null && now.webhookToken != t.webhookToken);
        if (now is not null) Task = now;
        if (gone == Missing && !moved) return;
        Missing = gone;
        if (moved) _ = LoadRelayAsync();
        Changed?.Invoke();
    }

    /// <summary>True: saved, the form can close.</summary>
    public async Task<bool> SaveAsync()
    {
        if (!CanSave) return false;
        if (Rust.ScheduleCheck(Draft, Task) is ScheduleCheck.Refused no) { Problem?.Invoke(no.problem); return false; }
        var save = ((ScheduleCheck.Ready)Rust.ScheduleCheck(Draft, Task)).save;
        Saving = true;
        Changed?.Invoke();
        // The options first: the scheduler must read the mode before its next look.
        var kept = await app.Core.PutKvAsync(SchedulesModel.OptionsKey(save.id), save.optionsJson) is >= 200 and < 300;
        var answer = await app.Core.RequestAsync("POST", "/api/schedules", save.taskJson);
        var done = kept && answer.Ok;
        var signature = $"/api/schedules/{Uri.EscapeDataString(save.id)}/webhook-signature";
        if (done && save.signatureJson is { } json) done = (await app.Core.RequestAsync("PUT", signature, json)).Ok;
        else if (done && save.removesSignature) await app.Core.RequestAsync("DELETE", signature);
        Saving = false;
        Changed?.Invoke();
        if (!done) Problem?.Invoke(Rust.ScheduleSaveFailure(answer.Ok ? "" : answer.Body));
        return done;
    }

    public async Task RotateAsync()
    {
        if (Task is not { } t) return;
        var answer = await app.Core.PostAsync($"/api/schedules/{Uri.EscapeDataString(t.id)}/rotate-webhook");
        if (!answer.Ok) { Problem?.Invoke(new(Texts.Schedule_RotateFailed, Texts.Schedule_NoAnswer)); return; }
        Look(Rust.ScheduledTasks((await app.Core.GetAsync("/api/schedules")).Body));
    }

    public async Task GenerateSecretAsync()
    {
        if (Task is not { } t) return;
        var answer = await app.Core.PostAsync($"/api/schedules/{Uri.EscapeDataString(t.id)}/webhook-secret");
        if (answer.Json is not { ValueKind: JsonValueKind.Object } o || !o.TryGetProperty("secret", out var s) || s.GetString() is not { Length: > 0 } secret)
        {
            Problem?.Invoke(new(Texts.Schedule_SecretFailed, Texts.Schedule_NoAnswer));
            return;
        }
        NewSecret = secret;
        var signature = new ScheduleSignature("x-fondation-signature", "hex", "sha256=");
        Draft = Draft with
        {
            requireSignature = true, signatureHeader = signature.header, signatureEncoding = signature.encoding, signaturePrefix = "sha256=", signatureSecret = "", options = Options with { signature = signature },
        };
        Changed?.Invoke();
    }
}

/// <summary>The requests to the URL of a task (WebhookDeliveriesSheet).</summary>
public sealed class DeliveriesModel(AppModel app, string task)
{
    private string Route => $"/api/schedules/{Uri.EscapeDataString(task)}/deliveries";
    private static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    public event Action? Changed;
    internal IReadOnlyList<WebhookDelivery>? List { get; private set; }
    public string? Selected { get; private set; }
    internal WebhookDeliveryDetail? Detail { get; private set; }
    public string? Error { get; private set; }

    public async Task LoadAsync()
    {
        if (Selected is { } id) { await LoadDetailAsync(id); return; }
        var answer = await app.Core.GetAsync(Route);
        if (answer.Ok && Rust.WebhookDeliveries(answer.Body, Now) is { } list) (List, Error) = (list, null);
        else if (List is null) Error = Texts.Schedule_DeliveriesFailed;
        Changed?.Invoke();
    }

    /// <summary>Null: back to the list.</summary>
    public async Task SelectAsync(string? id)
    {
        (Selected, Detail, Error) = (id, null, null);
        Changed?.Invoke();
        if (id is not null) await LoadDetailAsync(id);
    }

    private async Task LoadDetailAsync(string id)
    {
        var answer = await app.Core.GetAsync($"{Route}/{Uri.EscapeDataString(id)}");
        if (Selected != id) return;
        if (answer.Ok && Rust.WebhookDelivery(answer.Body, Now) is { } detail) (Detail, Error) = (detail, null);
        else Error = Texts.Schedule_DeliveryFailed;
        Changed?.Invoke();
    }
}
