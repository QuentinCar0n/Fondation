using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;

namespace Fondation.App.Shell;

public enum ToastKind { Info, Success, Warning, Error, Loading }

public sealed record ToastAction(string Title, Action Run);

/// <summary>A message in the bottom right corner (Toasts.swift).</summary>
public sealed partial class Toast : ObservableObject
{
    internal Toast(ToastKind kind, string title, string? description)
    {
        Kind = kind;
        Title = title;
        Description = description;
    }

    [ObservableProperty] public partial ToastKind Kind { get; set; }
    [ObservableProperty, NotifyPropertyChangedFor(nameof(Heading))] public partial string Title { get; set; }
    [ObservableProperty] public partial string? Description { get; set; }

    /// <summary>The same toast asked for again while it shows: counted, not stacked.</summary>
    [ObservableProperty, NotifyPropertyChangedFor(nameof(Heading))] public partial int Repeats { get; set; } = 1;

    public string Heading => Repeats > 1 ? $"{Title} ({Repeats})" : Title;

    /// <summary>The prominent button, on the right.</summary>
    public ToastAction? Action { get; init; }
    public ToastAction? Secondary { get; init; }
    public IReadOnlyList<ToastAction> Extra { get; init; } = [];

    /// <summary>Lines behind "Show requests"; they can change while it shows.</summary>
    [ObservableProperty] public partial IReadOnlyList<string> Details { get; set; } = [];
    public string ShowDetails { get; init; } = Texts.Toast_ShowRequests;
    public string HideDetails { get; init; } = Texts.Toast_HideRequests;

    /// <summary>Null: stays until it is closed.</summary>
    public TimeSpan? Duration { get; init; }

    internal CancellationTokenSource? Timer { get; set; }
}

/// <summary>The toasts on screen: at most 4, the oldest goes first. Lives on the UI thread.</summary>
public sealed class ToastCenter(TimeProvider time)
{
    public const int Most = 4;
    public static readonly TimeSpan Usual = TimeSpan.FromSeconds(5);
    private readonly SynchronizationContext? home = SynchronizationContext.Current;

    public ToastCenter() : this(TimeProvider.System) { }

    public ObservableCollection<Toast> Toasts { get; } = [];

    /// <summary>Shows for 5 s, or as long as <paramref name="lasts"/> says; <paramref name="stays"/>: until it is closed.</summary>
    public Toast Show(ToastKind kind, string title, string? description = null, ToastAction? action = null, ToastAction? secondary = null,
        IReadOnlyList<string>? details = null, bool stays = false, TimeSpan? lasts = null)
    {
        // An error without a message still says something.
        if (kind == ToastKind.Error && description is not null && string.IsNullOrWhiteSpace(description)) description = Texts.Toast_UnexpectedError;
        if (kind != ToastKind.Loading && Toasts.FirstOrDefault(t => t.Kind == kind && t.Title == title && t.Description == description) is { } same)
        {
            same.Repeats++;
            Arm(same);
            return same;
        }
        var toast = new Toast(kind, title, description)
        {
            Action = action, Secondary = secondary, Details = details ?? [], Duration = stays || kind == ToastKind.Loading ? null : lasts ?? Usual,
        };
        Toasts.Add(toast);
        while (Toasts.Count > Most) Close(Toasts[0]);
        Arm(toast);
        return toast;
    }

    public void Close(Toast toast)
    {
        toast.Timer?.Cancel();
        Toasts.Remove(toast);
    }

    private void Arm(Toast toast)
    {
        toast.Timer?.Cancel();
        if (toast.Duration is not { } after) return;
        var timer = toast.Timer = new CancellationTokenSource();
        _ = Task.Delay(after, time, timer.Token).ContinueWith(_ =>
        {
            void Go() { if (!timer.IsCancellationRequested) Close(toast); }
            if (home is null) Go(); else home.Post(_ => Go(), null);
        }, CancellationToken.None, TaskContinuationOptions.OnlyOnRanToCompletion, TaskScheduler.Default);
    }
}
