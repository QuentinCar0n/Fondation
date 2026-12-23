using Fondation.App.Controls;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.ChatViews;

/// <summary>What a card of the sidebar says of a thread beside its title, its account and its time.</summary>
internal sealed record RowFacts(string ProjectName, bool HasProject, string Machine, string Branch, int Subagents, string PullRequest = "", int Issues = 0);

/// <summary>The lines of a card as the layout of the user puts them (SidebarCardLines): the sidebar, and the preview of the layout.</summary>
internal static class RowLines
{
    /// <param name="lines">One line under the other: its name, then its tokens between spaces.</param>
    /// <param name="own">What the caller draws itself: <c>title</c>, <c>agents</c>, <c>time</c>, with their form.</param>
    public static StackPanel Of(string lines, RowFacts facts, Func<string, string, FrameworkElement?> own)
    {
        var all = lines.Split('\n', StringSplitOptions.RemoveEmptyEntries).Select(l => l.Split(' ')).ToList();
        var column = Kit.Column(all.Count > 2 ? 5 : 2);
        foreach (var line in all) column.Children.Add(Line(line[0], line[1..], facts, own));
        return column;
    }

    /// <summary>Tokens from left to right; a spacer takes the room that is left, else the end of the line does.</summary>
    private static Grid Line(string line, string[] tokens, RowFacts facts, Func<string, string, FrameworkElement?> own)
    {
        var cells = new List<(string, UIElement?)>();
        var titled = tokens.Any(t => t.StartsWith("title", StringComparison.Ordinal));
        for (var i = 0; i < tokens.Length; i++)
        {
            var parts = tokens[i].Split(':');
            var (id, form) = (parts[0], parts.Length > 1 ? parts[1] : "");
            var element = id == "spacer" ? new Border { MinWidth = 0 } : id is "title" or "agents" or "time" ? own(id, form) : Token(id, form, i > 0 && tokens[i - 1] == "projectName", facts);
            // The title takes the room before the spacer, so that it is what gets shorter.
            cells.Add((id == "title" || (id == "spacer" && !titled) ? "*" : "Auto", element));
        }
        if (!tokens.Contains("spacer") && !titled) cells.Add(("*", new Border()));
        return Kit.Line(6, [.. cells]).With(g => g.MinHeight = line == "top" ? 20 : 18);
    }

    private static FrameworkElement? Token(string id, string form, bool afterProject, RowFacts facts)
    {
        TextBlock Words(string text, double most = 160) => Kit.Text(text, 12, "TextMuted").With(t => t.MaxWidth = most);
        FrameworkElement Counter(AppIcon icon, int n, string help) => Kit.Row(3, Kit.Icon(icon, 11, "TextMuted"), Kit.Text(n.ToString(), 12, "TextMuted")).Tip(help).Named($"{help}: {n}");
        // The core keeps an item that has nothing to say in a line that is drawn: it takes no room.
        switch (id)
        {
            case "projectIcon": return new ProjectBadge { ProjectName = facts.ProjectName, HasProject = facts.HasProject, Size = 14 };
            case "projectName": return Words(facts.ProjectName);
            case "environment" when facts.Machine.Length == 0: return null;
            case "environment" when afterProject && form != "compact": return Words("· " + facts.Machine, 90).Tip(facts.Machine);
            case "environment": return Kit.Row(6, Kit.Icon(AppIcon.Laptop, 12, "TextMuted"), form == "compact" ? null : Words(facts.Machine, 90)).Tip(facts.Machine);
            case "branch" when facts.Branch.Length > 0: return Kit.Row(4, Kit.Icon(AppIcon.Branch, 11, "TextMuted"), form == "compact" ? null : Words(facts.Branch, 110)).Tip(facts.Branch);
            case "subagents" when facts.Subagents > 0: return Counter(AppIcon.Bot, facts.Subagents, Texts.Row_Subagents);
            case "pullRequest" when facts.PullRequest.Length > 0: return Kit.Row(3, Kit.Icon(AppIcon.PullRequest, 11, "TextMuted"), Words(facts.PullRequest));
            case "issues" when facts.Issues > 0: return Counter(AppIcon.Issue, facts.Issues, Texts.Row_Issues);
            default: return null;
        }
    }
}
