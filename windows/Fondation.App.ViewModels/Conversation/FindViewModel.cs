using CommunityToolkit.Mvvm.ComponentModel;
using Fondation.App.Shell;

namespace Fondation.App.Conversation;

/// <summary>Find in thread: the items that hold the words, one after the other, around the ends.</summary>
public sealed partial class FindViewModel(ThreadPageViewModel page) : ObservableObject
{
    private int index;

    [ObservableProperty] public partial bool Open { get; private set; }
    [ObservableProperty] public partial string Counter { get; private set; } = "0/0";
    public string Query { get; private set; } = "";
    public IReadOnlyList<string> Matches { get; private set; } = [];

    /// <summary>Asked for again while open: the field takes the focus.</summary>
    public event Action? Focus;

    public void Show()
    {
        Open = true;
        Focus?.Invoke();
    }

    public void Close()
    {
        Open = false;
        Search("");
    }

    public void Search(string query)
    {
        Query = query;
        index = 0;
        Find();
        Go();
    }

    /// <summary>The items changed: the count follows, the view stays.</summary>
    public void Refresh()
    {
        if (Open && Query.Length > 0) Find();
    }

    public void Next(int by = 1)
    {
        if (Matches.Count == 0) return;
        index = ((index + by) % Matches.Count + Matches.Count) % Matches.Count;
        Find();
        Go();
    }

    private void Find()
    {
        Matches = Query.Trim().Length == 0 ? [] : page.Find(Query);
        Counter = Matches.Count == 0 ? "0/0" : $"{index % Matches.Count + 1}/{Matches.Count}";
    }

    private void Go()
    {
        if (Matches.Count > 0) _ = page.JumpAsync(Matches[index % Matches.Count]);
    }
}
