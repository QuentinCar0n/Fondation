using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.Markdown;

/// <summary>What the blocks of a text share: the app, the message they are in, its images.</summary>
internal sealed class MarkdownContext(AppServices services, string? threadId = null, string? itemId = null)
{
    public AppServices Services => services;
    public string? ThreadId => threadId;
    public string? ItemId => itemId;

    /// <summary>The images of the whole text: the pages of the viewer.</summary>
    public IReadOnlyList<(string Url, string Alt)> Images { get; set; } = [];

    public void Open(MarkdownLink link) => services.Conversation.OpenLink(link);
}

/// <summary>A block that can take the next state of its text without being made again.</summary>
internal interface IMarkdownBlock
{
    /// <summary>False: it cannot, make another one.</summary>
    bool Take(MarkdownBlock block);
}

/// <summary>
/// A text in Markdown (MarkdownView.swift). The core reads it; here each block has its view, 14 apart. A text
/// that grows keeps the views of the blocks that did not change. A big one is read off the UI thread.
/// </summary>
internal sealed partial class MarkdownView : GroupView
{
    /// <summary>The settings a text is drawn with: its rows are made again when one changes.</summary>
    public static readonly HashSet<string> Settings =
        ["pref.appearance.uiFontSize", "pref.appearance.monoFontFamily", "pref.appearance.codeFontSize", "pref.appearance.renderMath", "pref.appearance.wordWrap"];

    /// <summary>Longer texts are read off the UI thread.</summary>
    private const int Big = 20_000;
    private const int Kept = 400;
    private static readonly Dictionary<string, MarkdownDocument> Read = [];
    private static readonly Queue<string> Order = [];

    private readonly StackPanel stack = new() { Spacing = 14 };
    private readonly List<MarkdownBlock> blocks = [];
    private readonly MarkdownContext context;
    private readonly double size;
    private MarkdownStream? stream;
    private string? text;

    public MarkdownView(MarkdownContext context, double size)
    {
        this.context = context;
        this.size = size;
        IsTabStop = false;
        Content = stack;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        this.Named(Texts.Markdown_ResponseText);
    }

    public static MarkdownOptions Options(AppServices services) =>
        new(renderMath: services.Prefs.Bool("pref.appearance.renderMath"), skills: [], models: [], linkModels: false);

    /// <summary>Shows this text. <paramref name="streaming"/>: it is being written and will grow.</summary>
    public void Set(string next, bool streaming = false)
    {
        // The reader of the core knows \n only; an agent on Windows also writes \r\n.
        if (next.Contains('\r')) next = next.Replace("\r\n", "\n");
        if (streaming || stream is not null)
        {
            Grow(next);
            if (streaming) return;
            // The end of a reply: what was read is right, nothing is drawn again.
            stream?.Dispose();
            stream = null;
            return;
        }
        if (next == text) return;
        text = next;
        if (Read.TryGetValue(next, out var known)) Show(known);
        else if (Rust.MarkdownLargePreview(next) is { } preview) Large(next, preview);
        else if (next.Length < Big) Show(Keep(next, Rust.MarkdownDocument(next, Options(context.Services))));
        else _ = Later(next);
    }

    private void Grow(string next)
    {
        if (stream is not null && next == text) return;
        MarkdownUpdate change;
        if (stream is not null && next.StartsWith(text!, StringComparison.Ordinal)) change = stream.Append(next[text!.Length..]);
        else
        {
            stream ??= new MarkdownStream(Options(context.Services));
            change = stream.Update(next);
            // What was drawn before came from another reading.
            if (change.from > (uint)blocks.Count) change = change with { from = 0 };
        }
        text = next;
        Put((int)change.from, change.blocks);
        Cut((int)change.total);
    }

    private async Task Later(string next)
    {
        var options = Options(context.Services);
        var document = await Task.Run(() => Rust.MarkdownDocument(next, options));
        if (text == next) Show(Keep(next, document));
    }

    private static MarkdownDocument Keep(string text, MarkdownDocument document)
    {
        if (Read.TryAdd(text, document)) Order.Enqueue(text);
        while (Order.Count > Kept) Read.Remove(Order.Dequeue());
        return document;
    }

    /// <summary>A setting of the texts changed: they are read again.</summary>
    public static void Forget()
    {
        Read.Clear();
        Order.Clear();
    }

    private void Show(MarkdownDocument document)
    {
        Put(0, document.blocks);
        Cut(document.blocks.Count);
    }

    private void Cut(int count)
    {
        while (blocks.Count > count)
        {
            blocks.RemoveAt(blocks.Count - 1);
            stack.Children.RemoveAt(stack.Children.Count - 1);
        }
    }

    private void Put(int from, List<MarkdownBlock> next)
    {
        for (var i = 0; i < next.Count; i++)
        {
            var at = from + i;
            if (at >= blocks.Count)
            {
                blocks.Add(next[i]);
                stack.Children.Add(Blocks.Make(next[i], context, size));
                continue;
            }
            blocks[at] = next[i];
            if (stack.Children[at] is not IMarkdownBlock live || !live.Take(next[i])) stack.Children[at] = Blocks.Make(next[i], context, size);
        }
        context.Images = [.. blocks.OfType<MarkdownBlock.Image>().Select(i => (i.url, i.alt))];
    }

    /// <summary>More than 200 000 bytes: its start as plain text, the rest when it is asked for.</summary>
    private void Large(string whole, MarkdownLargePreview preview)
    {
        Cut(0);
        stack.Children.Clear();
        var small = Math.Max(11, size - 2);
        var plain = new SelectableText(new TextLook(size)) { ItemId = context.ItemId }.Set(preview.preview);
        var more = SoftButton.Ghost(Texts.Message_ShowFull, size: small, text: "TextMuted");
        more.Click += async (_, _) =>
        {
            more.IsEnabled = false;
            more.Content = new ProgressRing { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0 };
            more.Named(Texts.Markdown_Formatting);
            var options = Options(context.Services);
            var document = await Task.Run(() => Rust.MarkdownDocument(whole, options));
            if (text != whole) return;
            stack.Children.Clear();
            Show(Keep(whole, document));
        };
        stack.Children.Add(Kit.Column(8, plain.View, Kit.Row(6, Kit.Text(preview.notice, small, "TextMuted"), more)));
    }
}
