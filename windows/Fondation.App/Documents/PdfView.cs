using System.Buffers.Binary;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text;
using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Data.Pdf;
using Windows.Storage.Streams;

namespace Fondation.App.Documents;

/// <summary>
/// The pages of a PDF one under the other, drawn by Windows when they come near the screen (PDFPreview.swift).
/// Windows gives pictures, not the text: "Find in PDF" needs another library and is not there.
/// </summary>
internal sealed partial class PdfView : UserControl
{
    private const double Gap = 10;
    /// <summary>ERROR_WRONG_PASSWORD.</summary>
    private const int WrongPassword = unchecked((int)0x8007052B);

    private readonly byte[] data;

    public PdfView(byte[] data)
    {
        this.data = data;
        IsTabStop = false;
        Content = new ProgressRing { Width = 24, Height = 24, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        _ = OpenAsync(null);
    }

    private async Task<bool> OpenAsync(string? password)
    {
        try
        {
            var stream = new InMemoryRandomAccessStream();
            await stream.WriteAsync(data.AsBuffer());
            stream.Seek(0);
            var pdf = password is null ? await PdfDocument.LoadFromStreamAsync(stream) : await PdfDocument.LoadFromStreamAsync(stream, password);
            Content = pdf.PageCount == 0 ? DocumentPreview.Message(Texts.Doc_Empty) : Pages(pdf);
            return true;
        }
        catch (Exception e) when (e.HResult == WrongPassword)
        {
            if (password is null) Ask();
            return false;
        }
        catch (Exception e) when (e is System.Runtime.InteropServices.COMException or ArgumentException or IOException)
        {
            Content = DocumentPreview.Message(Texts.Doc_Empty);
            return false;
        }
    }

    private void Ask()
    {
        var problem = Kit.Text(Texts.Doc_WrongPassword, 12, "Removed").With(t => t.HorizontalAlignment = HorizontalAlignment.Center).Shown(false);
        var box = new PasswordBox { MaxWidth = 320, MinWidth = 240 }.Named(Texts.Doc_FilePassword);
        SoftButton unlock = null!;
        async Task Try()
        {
            unlock.IsEnabled = false;
            if (await OpenAsync(box.Password)) return;
            problem.Shown(true);
            box.Password = "";
            box.Focus(FocusState.Programmatic);
        }
        unlock = SoftButton.Action(Texts.Doc_Unlock, () => _ = Try());
        unlock.IsEnabled = false;
        unlock.HorizontalAlignment = HorizontalAlignment.Center;
        box.PasswordChanged += (_, _) => unlock.IsEnabled = box.Password.Length > 0;
        box.KeyDown += (_, e) => { if (e.Key == Windows.System.VirtualKey.Enter && box.Password.Length > 0) { e.Handled = true; _ = Try(); } };
        box.Loaded += (_, _) => box.Focus(FocusState.Programmatic);
        Content = Kit.Column(10, Kit.Icon(AppIcon.Lock, 22, "TextMuted").With(i => i.HorizontalAlignment = HorizontalAlignment.Center), Kit.Text(Texts.Doc_NeedsPassword, 13).With(t => t.HorizontalAlignment = HorizontalAlignment.Center), box, problem, unlock)
            .With(c => { c.HorizontalAlignment = HorizontalAlignment.Center; c.VerticalAlignment = VerticalAlignment.Center; });
    }

    private static Grid Pages(PdfDocument pdf)
    {
        var sizes = Enumerable.Range(0, (int)pdf.PageCount).Select(i => { using var p = pdf.GetPage((uint)i); return p.Size; }).ToList();
        var widest = sizes.Max(s => s.Width);
        var (scale, fits) = (1.0, true);
        var list = new StackPanel { Spacing = Gap, HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(Gap) };
        var scroller = new ScrollViewer { HorizontalScrollMode = ScrollMode.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, Content = list };
        TextBlock counter = Kit.Text("", 11.5, "TextMuted", mono: true).With(t => t.MinWidth = 52), zoom = Kit.Text("", 11.5, "TextMuted", mono: true).With(t => t.MinWidth = 40);
        var pages = sizes.Select((s, i) => new PdfPageView(pdf, (uint)i, s)).ToList();
        list.Fill(pages);
        SoftButton back = null!, forward = null!, fit = null!;
        var at = 0;
        void Lay()
        {
            if (fits && scroller.ActualWidth > 60) scale = Math.Max(0.1, (scroller.ActualWidth - 2 * Gap - 16) / widest);
            foreach (var p in pages) p.Scale_ = scale;
            zoom.Text = fits ? Texts.Doc_Fit : $"{scale * 100:0}%";
            fit.Colors(fits ? "FgActive" : null, "FgHover").State(fits ? Texts.Markdown_Selected : "");
        }
        void Where()
        {
            // The page in the middle of the view.
            var middle = scroller.VerticalOffset + scroller.ViewportHeight / 2;
            var y = Gap;
            for (at = 0; at < pages.Count - 1 && y + pages[at].Height + Gap < middle; at++) y += pages[at].Height + Gap;
            counter.Text = $"{at + 1} / {pages.Count}";
            counter.Named(Texts.Doc_PageOf.Fill(("n", at + 1), ("count", pages.Count)));
            (back.IsEnabled, forward.IsEnabled) = (at > 0, at < pages.Count - 1);
        }
        void Go(int to) => scroller.ChangeView(null, pages.Take(Math.Clamp(to, 0, pages.Count - 1)).Sum(p => p.Height + Gap), null, Motion.Reduced);
        void Zoom(double to) { fits = false; scale = Math.Clamp(to, 0.25, 6); Lay(); }
        back = DocumentPreview.Button(AppIcon.Previous, Texts.Doc_PreviousPage, () => Go(at - 1));
        forward = DocumentPreview.Button(AppIcon.Next, Texts.Doc_NextPage, () => Go(at + 1));
        fit = DocumentPreview.Button(AppIcon.FitWidth, Texts.Doc_FitWidthPdf, () => { fits = true; Lay(); });
        scroller.SizeChanged += (_, _) => { Lay(); Where(); };
        scroller.ViewChanged += (_, _) => Where();
        list.SizeChanged += (_, _) => Where();
        return Kit.Stack(0, ("Auto", DocumentPreview.Bar(("Auto", back), ("Auto", counter), ("Auto", forward), ("*", new Grid()), ("Auto", zoom), ("Auto", DocumentPreview.Button(AppIcon.ZoomOut, Texts.Markdown_ZoomOut, () => Zoom(scale / 1.25))),
            ("Auto", DocumentPreview.Button(AppIcon.ZoomIn, Texts.Markdown_ZoomIn, () => Zoom(scale * 1.25))), ("Auto", fit))), ("*", scroller));
    }
}

/// <summary>One page: its place at once, its picture when it comes near, sharp at the zoom it is seen at.</summary>
internal sealed partial class PdfPageView : UserControl
{
    private readonly PdfDocument pdf;
    private readonly uint index;
    private readonly Windows.Foundation.Size size;
    private readonly Image image = new() { Stretch = Microsoft.UI.Xaml.Media.Stretch.Fill };
    private double drawnAt;
    private bool near, drawing;

    public PdfPageView(PdfDocument pdf, uint index, Windows.Foundation.Size size)
    {
        (this.pdf, this.index, this.size) = (pdf, index, size);
        IsTabStop = false;
        Content = new Border { Background = Tokens.Fixed(0xFFFFFF), Child = image };
        EffectiveViewportChanged += (sender, e) =>
        {
            near = e.BringIntoViewDistanceY < 1200;
            if (near) _ = DrawAsync();
            // A long document does not keep all its pictures.
            else if (e.BringIntoViewDistanceY > 6000) (image.Source, drawnAt) = (null, 0);
        };
    }

    public double Scale_
    {
        get;
        set
        {
            field = value;
            (Width, Height) = (size.Width * value, size.Height * value);
            if (near) _ = DrawAsync();
        }
    }

    private async Task DrawAsync()
    {
        if (drawing || Scale_ <= 0 || Math.Abs(drawnAt - Scale_) < 0.001) return;
        drawing = true;
        try
        {
            while (Math.Abs(drawnAt - Scale_) >= 0.001)
            {
                var at = Scale_;
                using var page = pdf.GetPage(index);
                using var stream = new InMemoryRandomAccessStream();
                await page.RenderToStreamAsync(stream, new PdfPageRenderOptions { DestinationWidth = (uint)Math.Clamp(size.Width * at * (XamlRoot?.RasterizationScale ?? 1), 1, 6000) });
                var picture = new BitmapImage();
                await picture.SetSourceAsync(stream);
                (image.Source, drawnAt) = (picture, at);
            }
        }
        catch (Exception e) when (e is System.Runtime.InteropServices.COMException or ArgumentException) { drawnAt = Scale_; }
        finally { drawing = false; }
    }
}

/// <summary>The name of the family in a font file, from its table "name".</summary>
internal static class FontNames
{
    public static string? FamilyOf(byte[] font)
    {
        try
        {
            var all = font.AsSpan();
            var start = 0;
            // A collection: its first font.
            if (Encoding.ASCII.GetString(all[..4]) == "ttcf") start = BinaryPrimitives.ReadInt32BigEndian(all[12..]);
            var tables = BinaryPrimitives.ReadUInt16BigEndian(all[(start + 4)..]);
            for (var i = 0; i < tables; i++)
            {
                var entry = all[(start + 12 + 16 * i)..];
                if (Encoding.ASCII.GetString(entry[..4]) != "name") continue;
                var names = all[BinaryPrimitives.ReadInt32BigEndian(entry[8..])..];
                var (count, strings) = (BinaryPrimitives.ReadUInt16BigEndian(names[2..]), BinaryPrimitives.ReadUInt16BigEndian(names[4..]));
                string? plain = null;
                for (var n = 0; n < count; n++)
                {
                    var record = names[(6 + 12 * n)..];
                    // 1: the family. Windows (3) writes in UTF-16, the Mac (1) in a byte for each letter.
                    if (BinaryPrimitives.ReadUInt16BigEndian(record[6..]) != 1) continue;
                    var text = names.Slice(strings + BinaryPrimitives.ReadUInt16BigEndian(record[10..]), BinaryPrimitives.ReadUInt16BigEndian(record[8..]));
                    if (BinaryPrimitives.ReadUInt16BigEndian(record) == 3) return Encoding.BigEndianUnicode.GetString(text);
                    plain ??= Encoding.Latin1.GetString(text);
                }
                return plain;
            }
        }
        catch (ArgumentOutOfRangeException) { }
        return null;
    }
}
