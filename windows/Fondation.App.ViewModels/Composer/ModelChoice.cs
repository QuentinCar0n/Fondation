using Fondation.App.Core;
using Fondation.App.Settings;
using uniffi.fondation_client_core;

namespace Fondation.App.Composer;

/// <summary>
/// The model, the effort and the switches of the next message (ModelPickerButton and its two panels). The lists and
/// the rules are the core's (<c>logic/models/picker</c>, <c>routing</c>). Lives on the UI thread.
/// </summary>
public sealed class ModelChoice
{
    public const string FavoritesKey = "fu.modelFavorites", ThinkingKey = "fu.modelThinking", AgentKey = "fu.opencodeAgent", RecentsKv = "pref.models.recent";
    public const string PickerKey = "pref.chat.modelPicker", LabelKey = "pref.chat.modelChipLabel", EffortKey = "pref.appearance.effortDisplay";
    private const string Draft = "draft";
    private readonly ICoreClient core;
    private readonly Prefs prefs;
    private readonly ProviderBook providers;
    private string? picked, pickedFor;
    private ThreadView? thread;

    public ModelChoice(ICoreClient core, Prefs prefs, ProviderBook providers)
    {
        (this.core, this.prefs, this.providers) = (core, prefs, providers);
        Models = Rust.PickerModels(providers.List);
        providers.Changed += () => { Models = Rust.PickerModels(providers.List); Changed?.Invoke(); };
    }

    public event Action? Changed;

    internal List<PickerModel> Models { get; private set; }
    public string Effort { get; private set; } = "medium";
    public bool Fast { get; private set; }

    /// <summary>On the Mac this switch is drawn and nothing reads it: the same here.</summary>
    public bool Ultracode { get; private set; }

    /// <summary>Two or more: a thread for each, in a draft only.</summary>
    public IReadOnlyList<string> Several { get; private set; } = [];
    public bool CanChooseSeveral => thread is null;

    public bool Thinking => prefs.Bool(ThinkingKey);
    public IReadOnlyList<string> Favorites => Rust.FavoriteModels(prefs.Text(FavoritesKey));
    public IReadOnlyList<string> Recents => Rust.RecentModels(prefs.State);
    public bool Minimal => !Rust.IsAdvancedMode(prefs.State) || prefs.Text(PickerKey) == "minimal";

    /// <summary>The user chose a model for what is on screen.</summary>
    private bool Explicit => pickedFor == (thread?.id ?? Draft);

    /// <summary>What the chip shows: the model of the thread until the user picks another for it.</summary>
    public string? Shown => Rust.DisplayedModel(picked, pickedFor is not null && Explicit, thread?.providerInstanceId, thread?.modelId, providers.List);

    internal PickerModel? Current => Models.Find(m => m.key == Shown) ?? (Shown is null ? Models.FirstOrDefault() : null);

    internal PickerModel? Model(string key) => Models.Find(m => m.key == key);

    /// <summary>The agent of the model: the one chosen when it has it, else its first.</summary>
    public string Agent => Current?.agents is { Count: > 0 } agents ? agents.Contains(prefs.Text(AgentKey)) ? prefs.Text(AgentKey) : agents[0] : "";

    internal void Show(ThreadView? next)
    {
        if (thread?.id == next?.id && thread?.modelId == next?.modelId && thread?.providerInstanceId == next?.providerInstanceId) { thread = next; return; }
        thread = next;
        if (next is not null) Several = [];
        Changed?.Invoke();
    }

    public void Pick(string key)
    {
        Several = [];
        Take(key);
        if (Rust.RecordRecentModel(prefs.State, key) is { } json) _ = core.PutKvAsync(RecentsKv, json);
        Changed?.Invoke();
    }

    private void Take(string key)
    {
        picked = key;
        pickedFor = thread?.id ?? Draft;
        if (Model(key) is { } m) Effort = Rust.EffortForModel(Effort, m);
    }

    /// <summary>Shift and a click.</summary>
    public void ToggleSeveral(string key)
    {
        if (!CanChooseSeveral) return;
        var next = Rust.ToggleMultiModel([.. Several], Current?.key, key);
        if (next.model is { } one) Take(one);
        Several = next.keys;
        Changed?.Invoke();
    }

    public IReadOnlyList<string> TakeSeveral()
    {
        var all = Several;
        Several = [];
        Changed?.Invoke();
        return all;
    }

    public void SetEffort(string effort)
    {
        Effort = effort;
        Changed?.Invoke();
    }

    /// <summary>One level up or down in all of them, for the keys.</summary>
    public void StepEffort(int by) => SetEffort(Rust.StepEffort(Effort, by));

    public void SetFast(bool on)
    {
        Fast = on;
        Changed?.Invoke();
    }

    public void SetUltracode(bool on)
    {
        Ultracode = on;
        Changed?.Invoke();
    }

    public void SetThinking(bool on)
    {
        prefs.Set(ThinkingKey, on);
        Changed?.Invoke();
    }

    public void SetAgent(string agent)
    {
        prefs.Set(AgentKey, agent);
        Changed?.Invoke();
    }

    public void ToggleFavorite(string key)
    {
        prefs.Set(FavoritesKey, Rust.ToggleFavoriteModel(prefs.Text(FavoritesKey), key));
        Changed?.Invoke();
    }

    /// <summary>A picker opens: the models and the recent ones are read again.</summary>
    public async Task RefreshAsync()
    {
        await Task.WhenAll(providers.LoadAsync(), SyncRecentsAsync());
        Changed?.Invoke();
    }

    public async Task SyncRecentsAsync()
    {
        var answer = await core.GetAsync("/api/kv/" + RecentsKv);
        if (Rust.SyncRecentModels(prefs.State, (ushort)answer.Status, answer.Body) is { } mine) await core.PutKvAsync(RecentsKv, mine);
    }

    /// <summary>The words of the chip: "Opus 5.5, Work, High, Fast", for its tooltip and a screen reader.</summary>
    public string Description
    {
        get
        {
            if (Several.Count > 1) return SeveralLabel;
            if (Current is not { } m) return Texts.Model_Choose;
            List<string> parts = [m.shortLabel];
            if (m.instanceId.Length > 0 && providers.Look(m.instanceId).Color is not null) parts.Add(m.group);
            parts.Add(Rust.EffortTitle(Effort));
            if (Fast && m.supportsFast) parts.Add(Texts.Model_Fast);
            return string.Join(", ", parts);
        }
    }

    public string SeveralLabel => Rust.MultiModelLabel([.. Several.Select(k => Model(k)?.shortLabel ?? k)]);

    /// <summary>Who gets the message: the thread keeps its provider unless the user picked a model for it.</summary>
    internal SendTarget Target(string? threadProvider, string draftProvider) => Rust.ResolveSendTarget(threadProvider, picked, thread is null || Explicit, providers.List, draftProvider);

    /// <summary>The options of a turn for this model (a key, or null: the one of the thread).</summary>
    internal TurnOptions Options(string? key = null)
    {
        var m = key is null ? Current : Model(key) ?? Current;
        return Rust.MobileTurnOptions(new ComposerSwitches(Effort, Thinking, Fast, prefs.Text(AgentKey), m?.key, m?.provider, m?.supportsFast ?? false, m?.agents ?? []));
    }
}
