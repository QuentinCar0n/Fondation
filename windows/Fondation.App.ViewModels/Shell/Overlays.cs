namespace Fondation.App.Shell;

/// <summary>What is open over the window: settings, usage, palette, dialogs. The last one is on top.</summary>
public sealed class Overlays
{
    private readonly List<(string Id, object? Argument)> open = [];

    /// <summary>The id that opened, changed its argument, or closed.</summary>
    public event Action<string>? Changed;

    public IReadOnlyList<(string Id, object? Argument)> Open => open;

    public string? Top => open.Count > 0 ? open[^1].Id : null;

    public bool IsOpen(string id) => open.Any(o => o.Id == id);

    /// <summary>Opens it on top, or gives a new argument to the open one.</summary>
    public void Show(string id, object? argument = null)
    {
        open.RemoveAll(o => o.Id == id);
        open.Add((id, argument));
        Changed?.Invoke(id);
    }

    public void Close(string id)
    {
        if (open.RemoveAll(o => o.Id == id) > 0) Changed?.Invoke(id);
    }

    public void Toggle(string id)
    {
        if (IsOpen(id)) Close(id); else Show(id);
    }
}

/// <summary>The overlays the shell itself knows. An area names its own.</summary>
public static class OverlayIds
{
    public const string Settings = "settings", Usage = "usage", Palette = "palette", FilePicker = "filePicker",
        ProjectSearch = "projectSearch", AddProject = "addProject", Welcome = "welcome";
}
