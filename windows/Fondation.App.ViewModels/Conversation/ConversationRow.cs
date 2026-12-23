using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.ComponentModel;
using CommunityToolkit.Mvvm.ComponentModel;
using Fondation.App.Core;
using uniffi.fondation_client_core;
using CoreEntry = uniffi.fondation_client_core.TimelineEntry;
using CoreRow = uniffi.fondation_client_core.TimelineRow;
using Entry = Fondation.App.Core.TimelineEntry;

namespace Fondation.App.Conversation;

/// <summary>
/// A row of the conversation: one item, or the fold "Worked for". It lives as long as its id, and
/// <see cref="Data"/> changes in place: a reply being written draws its own row again and no other.
/// </summary>
public sealed partial class ConversationRow : ObservableObject
{
    private readonly Func<CoreEntry, Entry> read;

    internal ConversationRow(CoreRow data, Func<CoreEntry, Entry> read)
    {
        this.read = read;
        Id = data.id;
        Data = data;
    }

    public string Id { get; }

    internal CoreRow Data
    {
        get;
        set
        {
            field = value;
            Item = value.content is TimelineRowContent.Item i ? read(i.entry) : null;
            Work = (value.content as TimelineRowContent.Work)?.work;
            Steps = Work is { open: true } w ? w.entries.ConvertAll(e => read(e)) : [];
            OnPropertyChanged(nameof(Data));
        }
    } = null!;

    /// <summary>The item, or null for a fold.</summary>
    public Entry? Item { get; private set; }

    internal TimelineWork? Work { get; private set; }

    /// <summary>What an open fold shows.</summary>
    public IReadOnlyList<Entry> Steps { get; private set; } = [];

    public ulong Ordinal => Data.firstOrdinal;

    internal TimelineGap? Gap => Data.gap;

    public bool IsWork => Work is not null;

    /// <summary>What the row is made of: another shape needs another view.</summary>
    public string Shape => Item?.Type ?? "work";

    /// <summary>The words of the row, for a test and a log.</summary>
    public string Text => Item?.Text ?? Work?.label ?? "";

    /// <summary>Whether this row holds the item: a fold holds those it folds, also while it is closed.</summary>
    public bool Holds(string itemId) => Id == itemId || Item?.Id == itemId || Steps.Any(s => s.Id == itemId);
}

/// <summary>Rows that come and go by ranges, in one change each.</summary>
public sealed class RowList : ObservableCollection<ConversationRow>
{
    /// <summary>Puts <paramref name="rows"/> in the place of <paramref name="removed"/> rows from <paramref name="from"/> on. A row with the same id stays.</summary>
    internal void Take(int from, int removed, IReadOnlyList<CoreRow> rows, Func<CoreRow, ConversationRow> make)
    {
        var old = new Dictionary<string, ConversationRow>();
        for (var i = from; i < from + removed; i++) old[this[i].Id] = this[i];
        var next = new List<ConversationRow>(rows.Count);
        var kept = new List<(ConversationRow Row, CoreRow Data)>();
        foreach (var data in rows)
        {
            // Another kind of row under the same id is another row: a view draws one kind.
            if (old.Remove(data.id, out var row) && Same(row, data)) kept.Add((row, data));
            else row = make(data);
            next.Add(row);
        }
        // The usual case first: nothing moved.
        var left = 0;
        while (left < next.Count && left < removed && ReferenceEquals(this[from + left], next[left])) left++;
        var right = 0;
        while (right < next.Count - left && right < removed - left && ReferenceEquals(this[from + removed - 1 - right], next[next.Count - 1 - right])) right++;
        var gone = removed - left - right;
        var come = next.GetRange(left, next.Count - left - right);
        if (gone > 0) RemoveRange(from + left, gone);
        if (come.Count > 0) InsertRange(from + left, come);
        foreach (var (row, data) in kept) row.Data = data;
    }

    private static bool Same(ConversationRow row, CoreRow data) => data.content switch
    {
        TimelineRowContent.Item i => row.Item is { } item && item.Type == ItemTypes.Of(i.entry.card),
        _ => row.IsWork,
    };

    private void InsertRange(int at, List<ConversationRow> rows)
    {
        for (var i = 0; i < rows.Count; i++) Items.Insert(at + i, rows[i]);
        Tell(new(NotifyCollectionChangedAction.Add, rows, at));
    }

    private void RemoveRange(int at, int count)
    {
        var rows = Items.Skip(at).Take(count).ToList();
        for (var i = 0; i < count; i++) Items.RemoveAt(at);
        Tell(new(NotifyCollectionChangedAction.Remove, rows, at));
    }

    private void Tell(NotifyCollectionChangedEventArgs change)
    {
        OnPropertyChanged(new PropertyChangedEventArgs(nameof(Count)));
        OnCollectionChanged(change);
    }
}

/// <summary>The name a row type is registered under, from what the core made of the item.</summary>
internal static class ItemTypes
{
    public const string McpApp = "mcp_app", McpSignIn = "mcp_sign_in", Lifecycle = "lifecycle", FreshSession = "fresh_session", Tool = "dynamic_tool";

    public static string Of(TimelineCard card) => card switch
    {
        TimelineCard.User => "user_message",
        TimelineCard.Assistant => "assistant_message",
        TimelineCard.Reasoning => "reasoning",
        TimelineCard.ProposedPlan => "proposed_plan",
        TimelineCard.Plan => "todo_list",
        TimelineCard.Command => "command_execution",
        TimelineCard.FileChange => "file_change",
        TimelineCard.McpApp => McpApp,
        TimelineCard.McpSignIn => McpSignIn,
        TimelineCard.Tool => Tool,
        TimelineCard.Subagent => "subagent",
        TimelineCard.SubagentReport => "subagent_report",
        TimelineCard.Request r => r.kind switch
        {
            TimelineRequestKind.Approval => "approval_request",
            TimelineRequestKind.UserInput => "user_input_request",
            TimelineRequestKind.Secret => "secret_request",
            TimelineRequestKind.Browser => "browser_intervention",
            _ => "feedback_request",
        },
        TimelineCard.HandoffRequest => "handoff_request",
        TimelineCard.LinkRequest => "link_request",
        TimelineCard.Checkpoint => "checkpoint",
        TimelineCard.Lifecycle => Lifecycle,
        TimelineCard.Handoff => "handoff",
        TimelineCard.CreatedThread => "created_thread",
        TimelineCard.Workflow => "workflow_opening",
        TimelineCard.HtmlVisual => "html_visual",
        TimelineCard.FreshSession => FreshSession,
        TimelineCard.Notice => "system_notice",
        TimelineCard.RunInterrupted => "run_interrupt_result",
        TimelineCard.Failure => "error",
        _ => "",
    };

    /// <summary>The words of a card, for a row whose area is not built and for the find bar.</summary>
    public static string Words(TimelineCard card) => card switch
    {
        TimelineCard.User u => u.message.fullText,
        TimelineCard.Assistant a => a.reply.text,
        TimelineCard.Reasoning r => r.reasoning.text,
        TimelineCard.ProposedPlan p => $"{p.plan.title}\n{p.plan.markdown}",
        TimelineCard.Plan p => string.Join('\n', p.plan.steps.Select(s => s.title)),
        TimelineCard.Command c => c.command.command,
        TimelineCard.FileChange f => f.path ?? "",
        TimelineCard.Tool t => $"{t.line.text} {t.line.summary}".TrimEnd(),
        TimelineCard.Subagent a => a.agent.title,
        TimelineCard.SubagentReport r => $"{r.report.title}\n{r.report.summary}",
        TimelineCard.HtmlVisual h => h.title,
        TimelineCard.CreatedThread c => c.created.title ?? "",
        TimelineCard.Workflow w => w.workflow.title,
        TimelineCard.Notice n => $"{n.notice.label}\n{n.notice.body}".TrimEnd(),
        TimelineCard.Lifecycle l => l.label,
        TimelineCard.Failure f => $"{f.failure.title}: {f.failure.reason}",
        TimelineCard.McpApp m => m.server,
        TimelineCard.McpSignIn m => m.server,
        TimelineCard.RunInterrupted r => r.message ?? "",
        TimelineCard.HandoffRequest h => h.request.reason ?? "",
        TimelineCard.LinkRequest l => l.request.title,
        _ => "",
    };

    public static TimelineRole Role(TimelineCard card) => card switch
    {
        TimelineCard.User => TimelineRole.User,
        TimelineCard.Assistant => TimelineRole.Assistant,
        TimelineCard.Command or TimelineCard.FileChange or TimelineCard.Tool => TimelineRole.Tool,
        TimelineCard.Request { kind: TimelineRequestKind.Approval } => TimelineRole.Approval,
        TimelineCard.Request { kind: TimelineRequestKind.UserInput } => TimelineRole.Question,
        _ => TimelineRole.Other,
    };
}
