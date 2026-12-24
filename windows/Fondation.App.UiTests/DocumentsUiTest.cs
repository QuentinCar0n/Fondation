using System.IO.Compression;
using System.Text;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.WindowsAPI;
using Xunit;

namespace Fondation.App.UiTests;

/// <summary>Each preview of a document, from a small file made here: the panel Files shows them.</summary>
public sealed class DocumentsUiTest
{
    private static readonly string Folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "samples");

    private static void Zip(string name, params (string Path, string Text)[] parts)
    {
        using var zip = ZipFile.Open(Path.Combine(Folder, name), ZipArchiveMode.Create);
        foreach (var (path, text) in parts)
        {
            using var stream = zip.CreateEntry(path).Open();
            stream.Write(Encoding.UTF8.GetBytes(text));
        }
    }

    private static void Make()
    {
        Directory.CreateDirectory(Folder);
        const string w = "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"", r = "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"",
            rels = "http://schemas.openxmlformats.org/package/2006/relationships", a = "xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\"", p = "xmlns:p=\"http://schemas.openxmlformats.org/presentationml/2006/main\"";
        string Row(int n, params string[] cells) => $"<row r=\"{n}\">{string.Concat(cells.Select((c, i) => $"<c r=\"{(char)('A' + i)}{n}\" t=\"inlineStr\"><is><t>{c}</t></is></c>"))}</row>";
        Zip("sales.xlsx", ("xl/workbook.xml", $"<workbook {r}><sheets><sheet name=\"Sales\" sheetId=\"1\" r:id=\"rId1\"/><sheet name=\"Empty\" sheetId=\"2\" r:id=\"rId2\"/></sheets></workbook>"),
            ("xl/_rels/workbook.xml.rels", $"<Relationships xmlns=\"{rels}\"><Relationship Id=\"rId1\" Target=\"worksheets/sheet1.xml\"/><Relationship Id=\"rId2\" Target=\"worksheets/sheet2.xml\"/></Relationships>"),
            ("xl/worksheets/sheet1.xml", $"<worksheet><sheetData>{Row(1, "Month", "Orders", "Total")}{Row(2, "October", "412", "18 200")}{Row(3, "November", "530", "24 910")}</sheetData></worksheet>"), ("xl/worksheets/sheet2.xml", "<worksheet><sheetData/></worksheet>"));
        Zip("note.docx", ("word/document.xml", $"<w:document {w}><w:body><w:p><w:pPr><w:pStyle w:val=\"Heading1\"/></w:pPr><w:r><w:t>Release note</w:t></w:r></w:p><w:p><w:r><w:t>The cart keeps its lines after a login.</w:t></w:r></w:p></w:body></w:document>"));
        Zip("talk.pptx", ("ppt/slides/slide1.xml", $"<p:sld {p} {a}><p:cSld><p:spTree><p:sp><p:nvSpPr><p:nvPr><p:ph type=\"title\"/></p:nvPr></p:nvSpPr><p:txBody><a:p><a:r><a:t>One cart</a:t></a:r></a:p></p:txBody></p:sp><p:sp><p:txBody><a:p><a:r><a:t>Two sources, one list</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>"));
        Zip("book.epub", ("META-INF/container.xml", "<container><rootfiles><rootfile full-path=\"book.opf\"/></rootfiles></container>"),
            ("book.opf", "<package><manifest><item id=\"c1\" href=\"c1.xhtml\" media-type=\"application/xhtml+xml\"/></manifest><spine><itemref idref=\"c1\"/></spine></package>"), ("c1.xhtml", "<html><body><h1>The shop</h1><p>It opened in the spring.</p></body></html>"));
        Zip("site.zip", ("src/index.ts", "export const one = 1;\n"), ("readme.md", "# Site"));
        File.WriteAllText(Path.Combine(Folder, "study.ipynb"), """{"nbformat":4,"cells":[{"cell_type":"markdown","source":["## Orders\n","By **month**"]},{"cell_type":"code","source":"sum([412, 530])","outputs":[{"output_type":"execute_result","data":{"text/plain":"942"}}]}]}""");
        File.Copy(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Fonts), "georgia.ttf"), Path.Combine(Folder, "letters.ttf"));
        File.WriteAllBytes(Path.Combine(Folder, "raw.bin"), [.. Enumerable.Range(0, 6000).Select(i => (byte)(i * 7))]);
        File.WriteAllText(Path.Combine(Folder, "shop.panel"), """
            {"type":"stack","children":[{"type":"text","text":"Orders of the shop","style":"title"},{"type":"text","text":"Read every hour","style":"secondary"},
            {"type":"gauge","value":70,"min":0,"max":100,"label":"Stock"},
            {"type":"time_chart","unit":"orders","series":[{"name":"Web","points":[{"t":1000,"v":2},{"t":2000,"v":7},{"t":3000,"v":5}]},{"name":"Shop","points":[{"t":1000,"v":4},{"t":2000,"v":3},{"t":3000,"v":6}]}]},
            {"type":"table","columns":["Item","Left"],"rows":[["Lamp","4"],["Chair","12"]]},
            {"type":"form","id":"f","submit":{"id":"save"},"fields":[{"id":"name","label":"Name","kind":"text","placeholder":"A name"},{"id":"alerts","label":"Alerts","kind":"toggle","value":"true"},{"id":"limit","label":"Limit","kind":"number","value":"5"}]},
            {"type":"stack","axis":"horizontal","children":[{"type":"button","title":"Refresh","action":{"id":"refresh"}},{"type":"button","title":"Clear","action":{"id":"clear"},"role":"destructive"}]},
            {"type":"video_stream","stream_url":"x"},{"type":"hologram"}]}
            """);
        File.WriteAllText(Path.Combine(Folder, "page.pdf"), Pdf(), Encoding.Latin1);
        Seed.Database(Path.Combine(Folder, "shop.sqlite"), "CREATE TABLE orders (id INTEGER, name TEXT, photo BLOB)", "INSERT INTO orders VALUES (1, 'Lamp', x'00'), (2, NULL, NULL)");
    }

    /// <summary>Two pages, each with its number.</summary>
    private static string Pdf()
    {
        var text = new StringBuilder("%PDF-1.4\n");
        var places = new List<int>();
        void Object(string body) { places.Add(text.Length); text.Append($"{places.Count} 0 obj\n{body}\nendobj\n"); }
        Object("<</Type/Catalog/Pages 2 0 R>>");
        Object("<</Type/Pages/Kids[3 0 R 4 0 R]/Count 2>>");
        for (var i = 0; i < 2; i++) Object($"<</Type/Page/Parent 2 0 R/MediaBox[0 0 400 300]/Contents {5 + i} 0 R/Resources<</Font<</F1 7 0 R>>>>>>");
        for (var i = 0; i < 2; i++) { var draw = $"BT /F1 28 Tf 60 180 Td (Page {i + 1} of the shop) Tj ET"; Object($"<</Length {draw.Length}>>stream\n{draw}\nendstream"); }
        Object("<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>");
        var table = text.Length;
        text.Append($"xref\n0 {places.Count + 1}\n0000000000 65535 f \n{string.Concat(places.Select(at => $"{at:0000000000} 00000 n \n"))}trailer<</Size {places.Count + 1}/Root 1 0 R>>\nstartxref\n{table}\n%%EOF");
        return text.ToString();
    }

    [UiFact]
    public void Documents_show_what_they_hold()
    {
        AppDriver.StartFresh();
        Make();
        Environment.SetEnvironmentVariable("FONDATION_PREVIEW_FOLDER", Folder);
        try
        {
            using var app = new AppDriver();
            AppDriver.ToFront(app.Window);
            AppDriver.Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.SHIFT, VirtualKeyShort.F12);
            foreach (var (file, words) in new[]
            {
                ("sales.xlsx", "November"), ("note.docx", "Release note"), ("talk.pptx", "One cart"), ("book.epub", "It opened in the spring."), ("site.zip", "readme.md"), ("study.ipynb", "Orders"),
                ("letters.ttf", "Georgia"), ("raw.bin", "Next rows"), ("shop.sqlite", "Lamp"), ("page.pdf", "Fit width"), ("shop.panel", "Not supported in this version"),
            })
            {
                app.Click("doc." + file);
                try { AppDriver.Until($"\"{words}\" of {file}", () => app.Window.FindFirstDescendant(c => c.ByName(words)), 15); }
                catch { AppDriver.Shot("failure", app.Window); throw; }
                AppDriver.Shot("document-" + file.Replace('.', '-'), app.Window);
            }
        }
        finally { Environment.SetEnvironmentVariable("FONDATION_PREVIEW_FOLDER", null); }
    }
}
