#if DEBUG
using Fondation.App.Controls;
using Fondation.App.Documents;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.Pages;

/// <summary>
/// Every preview of a document, for the tests: in place of the gallery when <c>FONDATION_PREVIEW_FOLDER</c> names a
/// folder of files. Each has a button with its name.
/// </summary>
internal sealed partial class DocumentsPage : UserControl
{
    public static readonly string? Folder = Environment.GetEnvironmentVariable("FONDATION_PREVIEW_FOLDER");

    public DocumentsPage(AppServices services)
    {
        IsTabStop = false;
        var body = new ContentPresenter { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch };
        var names = new WrapRow(6);
        foreach (var file in Directory.GetFiles(Folder!).Order())
        {
            var name = Path.GetFileName(file);
            names.Children.Add(SoftButton.Action(name, () =>
            {
                var data = File.ReadAllBytes(file);
                body.Content = name.EndsWith(".pdf", StringComparison.Ordinal) ? new PdfView(data) : name.EndsWith(".bin", StringComparison.Ordinal) ? new HexView(data)
                    : name.EndsWith(".panel", StringComparison.Ordinal) ? Kit.Stack(0, ("Auto", PageInfo.Button("Panels", [("Where it runs", "An extension runs beside the daemon.")])!), ("*", new Documents.ExtensionView(services, System.Text.Encoding.UTF8.GetString(data))))
                    : Rust.DocumentPreviewKind(name) is { } kind ? DocumentPreview.Of(kind, data, services) : DocumentPreview.Message(Texts.Doc_None);
            }, height: 24).Id("doc." + name));
        }
        Content = Kit.Stack(8, ("Auto", names.Pad(16, 0, 16, 0)), ("Auto", Kit.Rule()), ("*", body));
    }
}
#endif
