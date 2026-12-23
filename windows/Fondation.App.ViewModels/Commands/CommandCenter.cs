namespace Fondation.App.Commands;

/// <summary>
/// Every command of the app by id (<c>chat.new</c>, <c>rightPanel.toggle</c>...). Menus, keys, the
/// palette and the tray run commands here and know nothing of who does the work; an area says what a
/// command does with <see cref="Handle(string, Func{bool})"/>. Lives on the UI thread.
/// </summary>
public sealed class CommandCenter(Action<string> log)
{
    private readonly Dictionary<string, List<Handler>> handlers = [];
    private readonly List<(string Prefix, Handler Handler)> families = [];
    private readonly Dictionary<string, List<Func<bool>>> flags = [];

    private sealed record Handler(Func<string, bool> Run, Func<bool>? Enabled);

    /// <summary>
    /// <paramref name="run"/> returns false when the command is not for it now: the next handler is asked,
    /// and a key goes on to the control that has the focus. The last one registered is asked first.
    /// </summary>
    public IDisposable Handle(string id, Func<bool> run, Func<bool>? enabled = null) => Add(id, new Handler(_ => run(), enabled));

    public IDisposable Handle(string id, Action run, Func<bool>? enabled = null) => Add(id, new Handler(_ => { run(); return true; }, enabled));

    /// <summary>All the commands that start with <paramref name="prefix"/>; the handler gets the rest of the id.</summary>
    public IDisposable HandleAll(string prefix, Func<string, bool> run)
    {
        var entry = (prefix, new Handler(id => run(id[prefix.Length..]), null));
        families.Add(entry);
        return new Undo(() => families.Remove(entry));
    }

    private Undo Add(string id, Handler handler)
    {
        if (!handlers.TryGetValue(id, out var list)) handlers[id] = list = [];
        list.Add(handler);
        return new Undo(() => list.Remove(handler));
    }

    /// <summary>False when nothing did it.</summary>
    public bool Run(string id)
    {
        foreach (var h in Of(id))
        {
            if (h.Enabled?.Invoke() == false) continue;
            try
            {
                if (h.Run(id)) return true;
            }
            catch (Exception e) when (e is not OutOfMemoryException)
            {
                // A command that breaks must not take the window with it.
                log($"command {id}: {e}");
                return true;
            }
        }
        return false;
    }

    /// <summary>Whether a menu shows the command as available: somebody handles it, and does not say no.</summary>
    public bool CanRun(string id) => Of(id).Any(h => h.Enabled?.Invoke() != false);

    private List<Handler> Of(string id) =>
    [
        .. handlers.TryGetValue(id, out var own) ? own.AsEnumerable().Reverse() : [],
        .. families.Where(f => id.StartsWith(f.Prefix, StringComparison.Ordinal)).Select(f => f.Handler),
    ];

    /// <summary>
    /// A variable of the <c>when</c> clauses (<c>terminalFocus</c>, <c>composerEmpty</c>...). Several areas may
    /// give the same one: it is true when one of them says so.
    /// </summary>
    public IDisposable Flag(string name, Func<bool> value)
    {
        if (!flags.TryGetValue(name, out var list)) flags[name] = list = [];
        list.Add(value);
        return new Undo(() => list.Remove(value));
    }

    /// <summary>One variable alone. A variable that needs another asks here, never <see cref="Flags"/>.</summary>
    public bool IsOn(string flag) => flags.TryGetValue(flag, out var list) && list.Any(v => v());

    /// <summary>The names of the variables that are true now.</summary>
    public List<string> Flags() => [.. flags.Where(f => f.Value.Any(v => v())).Select(f => f.Key), "isDesktop"];

    private sealed class Undo(Action undo) : IDisposable
    {
        private Action? undo = undo;

        public void Dispose() => Interlocked.Exchange(ref undo, null)?.Invoke();
    }
}
