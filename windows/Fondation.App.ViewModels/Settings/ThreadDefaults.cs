using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using uniffi.fondation_client_core;

namespace Fondation.App.Settings;

/// <summary>"Auto-settle" as the machine keeps it: the number of days as a text, "" when it is off (AutoSettleSettings).</summary>
public static class AutoSettle
{
    public const int UsualDays = 7, MostDays = 90;

    /// <summary>Null: off. What cannot be read is the usual number.</summary>
    public static int? Days(string json)
    {
        try
        {
            var v = JsonSerializer.Deserialize<JsonElement>(json);
            if (v.ValueKind == JsonValueKind.Null || (v.ValueKind == JsonValueKind.String && v.GetString()!.Trim().Length == 0)) return null;
            double n;
            if (v.ValueKind == JsonValueKind.Number) n = v.GetDouble();
            else if (v.ValueKind != JsonValueKind.String || !double.TryParse(v.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out n)) return UsualDays;
            return Clamp((int)Math.Round(Math.Clamp(n, 1, MostDays)));
        }
        catch (JsonException) { return UsualDays; }
    }

    public static string Json(int? days) => days is { } d ? $"\"{Clamp(d)}\"" : "\"\"";

    private static int Clamp(int days) => Math.Clamp(days, 1, MostDays);
}

/// <summary>A choice of the snooze menus as <c>pref.threads.snoozeOptions</c> keeps it.</summary>
public sealed record SnoozeOption(
    [property: JsonPropertyName("when")] string When,
    [property: JsonPropertyName("amount")] int Amount = 1,
    [property: JsonPropertyName("unit")] string Unit = "hours",
    [property: JsonPropertyName("time")] string Time = "09:00")
{
    /// <summary>The Mac does not read a choice without one.</summary>
    [JsonPropertyName("id")] public string Id { get; init; } = Guid.NewGuid().ToString().ToUpperInvariant();

    [JsonIgnore] public int Minutes
    {
        get
        {
            var p = Time.Split(':');
            int Part(int i, int otherwise) => p.Length > i && int.TryParse(p[i], out var n) ? n : otherwise;
            return Math.Clamp(Part(0, 9) * 60 + Part(1, 0), 0, 1439);
        }
    }

    public SnoozeOption At(int minutes) => this with { Time = $"{minutes / 60:00}:{minutes % 60:00}" };

    /// <summary>What the row says of it: "In 3 hours" and when that is.</summary>
    public (string Title, string Time) Preview(DateTime now, Func<DateTime, string> clock)
    {
        if (When == "after")
        {
            var unit = (Unit, Amount) switch
            {
                ("minutes", 1) => Texts.Defaults_Minute, ("minutes", _) => Texts.Defaults_Minutes, ("days", 1) => Texts.Defaults_Day, ("days", _) => Texts.Defaults_Days,
                (_, 1) => Texts.Defaults_Hour, _ => Texts.Defaults_Hours,
            };
            var at = Unit switch { "minutes" => now.AddMinutes(Amount), "days" => now.AddDays(Amount), _ => now.AddHours(Amount) };
            return (Texts.Defaults_InAmount.Fill(("n", Amount), ("unit", unit)), clock(at));
        }
        var time = clock(now.Date.AddMinutes(Minutes));
        return When switch
        {
            "today" => (Texts.Defaults_Evening, time),
            "tomorrow" => (Texts.Defaults_Tomorrow, time),
            _ => (Texts.Defaults_NextWeek, $"{char.ToUpperInvariant(When[0])}{When[1..3]} {time}"),
        };
    }
}

/// <summary>The editor of the snooze choices.</summary>
public sealed class SnoozeOptions(Prefs prefs)
{
    public const string Key = "pref.threads.snoozeOptions";
    public const int Most = 8;

    public static readonly IReadOnlyList<SnoozeOption> Usual =
        [new("after"), new("after", 3), new("today", Time: "18:00"), new("tomorrow"), new("monday")];

    public IReadOnlyList<SnoozeOption> List
    {
        get
        {
            try { return prefs.Text(Key) is { Length: > 0 } json ? JsonSerializer.Deserialize<SnoozeOption[]>(json) ?? Usual : Usual; }
            catch (JsonException) { return Usual; }
        }
    }

    public bool Changed => prefs.Text(Key).Length > 0;

    public void Reset() => prefs.Set(Key, "");

    public void Add()
    {
        if (List.Count < Most) Save([.. List, new("after", 1, "days")]);
    }

    public void RemoveAt(int index) => Save([.. List.Where((_, i) => i != index)]);

    public void Set(int index, Func<SnoozeOption, SnoozeOption> change) => Save([.. List.Select((o, i) => i == index ? change(o) : o)]);

    /// <summary>What the menus hold right now, from the same rule as the menus.</summary>
    public string MenuNow(DateTime now) => Texts.Defaults_SnoozeMenu.Fill(("labels", string.Join(" · ",
        [.. Rust.SnoozePresets(prefs.Text(Key), (byte)now.DayOfWeek, (uint)now.TimeOfDay.TotalSeconds).Select(p => p.label), Texts.Defaults_Indefinitely])));

    private void Save(SnoozeOption[] list) => prefs.Set(Key, JsonSerializer.Serialize(list));
}

/// <summary>The model that writes the titles, and what it is told (TitleGenerationSetting). Sent 0.4 s after the last change.</summary>
public sealed class TitleModel(AppModel app)
{
    public const string Key = "text_generation_model";
    private TitleModelSetting setting = new(false, null, null, "");
    private int round;

    public event Action? Changed;
    public bool Loaded { get; private set; }

    /// <summary>"": the thread's own; "off"; "instance" or "instance/model".</summary>
    public string Selection => Rust.TitleModelSelection(setting);
    public string Instructions => setting.instructions;

    /// <summary>How long a change waits; none in the tests.</summary>
    public TimeSpan Wait { get; init; } = TimeSpan.FromMilliseconds(400);

    public async Task LoadAsync()
    {
        Take(app.Data.Cached(Key));
        var mine = round;
        var read = await app.Data.ReadAsync(Key);
        if (!read.Answered || mine != round) return;
        Loaded = true;
        Take(read.Json);
    }

    public Task SelectAsync(string value) => SaveAsync(Rust.TitleModelWithSelection(setting, value));

    public Task InstructAsync(string text) => SaveAsync(setting with { instructions = text });

    private async Task SaveAsync(TitleModelSetting next)
    {
        if (next == setting) return;
        var mine = ++round;
        setting = next;
        Changed?.Invoke();
        await Task.Delay(Wait);
        if (mine == round) await app.Data.WriteAsync(Key, Rust.TitleModelSettingJson(setting));
    }

    private void Take(string? json)
    {
        var next = Rust.TitleModelSetting(json);
        if (next == setting) return;
        setting = next;
        Changed?.Invoke();
    }
}
