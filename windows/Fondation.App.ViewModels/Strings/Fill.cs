namespace Fondation.App;

/// <summary>Puts values in the words in braces of a text: <c>Texts.Move_Done.Fill(("name", project))</c>.</summary>
public static class TextFill
{
    public static string Fill(this string text, params ReadOnlySpan<(string Name, object? Value)> values)
    {
        foreach (var (name, value) in values)
        {
            System.Diagnostics.Debug.Assert(text.Contains($"{{{name}}}"), $"no {{{name}}} in \"{text}\"");
            text = text.Replace($"{{{name}}}", value?.ToString() ?? "");
        }
        return text;
    }
}
