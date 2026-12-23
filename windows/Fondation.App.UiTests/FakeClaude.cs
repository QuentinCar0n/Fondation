using System.Diagnostics;
using Xunit;

namespace Fondation.App.UiTests;

/// <summary>
/// A program named claude for the throwaway account, so that the daemon has a provider and turns run without any
/// account of a person: it answers with what it was asked. A message with "slowly" keeps its turn open until a
/// message with "finish" comes, or the turn is stopped.
/// </summary>
internal static class FakeClaude
{
    private const string Source = """
        using System; using System.Text; using System.Web.Script.Serialization; using System.Collections.Generic; using System.Collections;
        static class P {
          static readonly JavaScriptSerializer J = new JavaScriptSerializer();
          static void Out(string s) { Console.Out.Write(s + "\n"); Console.Out.Flush(); }
          static void Text(string t) { Out("{\"type\":\"assistant\",\"session_id\":\"sid\",\"parent_tool_use_id\":null,\"message\":{\"content\":[{\"type\":\"text\",\"text\":" + J.Serialize(t) + "}]}}"); }
          static void Ok() { Out("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"session_id\":\"sid\",\"result\":\"\"}"); }
          static string Asked(string line) {
            try {
              var c = ((IDictionary)((IDictionary)J.DeserializeObject(line))["message"])["content"];
              if (c is string) return (string)c;
              var all = new StringBuilder();
              foreach (IDictionary part in (IEnumerable)c) if (part.Contains("text")) all.Append(part["text"]);
              return all.ToString();
            } catch (Exception) { return ""; }
          }
          static int Main(string[] a) {
            Console.InputEncoding = Console.OutputEncoding = new UTF8Encoding(false);
            if (a.Length == 1 && a[0] == "--version") { Out("2.1.346 (Claude Code)"); return 0; }
            Out("{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sid\"}");
            if (Array.IndexOf(a, "/compact") >= 0) { Ok(); return 0; }
            var line = Console.In.ReadLine();
            if (line == null) return 0;
            var words = Asked(line);
            if (words.Contains("slowly")) {
              Text("I am on it.");
              while ((line = Console.In.ReadLine()) != null) { words = Asked(line); Text("Noted: " + words); if (words.Contains("finish")) break; }
              if (line == null) return 0;
            } else Text("You asked: " + words);
            Ok();
            Console.In.ReadToEnd();
            return 0;
          }
        }
        """;

    /// <summary>Made with the compiler that every Windows has, where the daemon looks first.</summary>
    public static void Install()
    {
        var bin = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".local", "bin");
        Directory.CreateDirectory(bin);
        var program = Path.Combine(bin, "claude.exe");
        if (File.Exists(program)) return;
        var source = Path.Combine(bin, "claude.cs");
        File.WriteAllText(source, Source);
        var compiler = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), @"Microsoft.NET\Framework64\v4.0.30319\csc.exe");
        using var p = Process.Start(new ProcessStartInfo(compiler, ["/nologo", "/r:System.Web.Extensions.dll", "/out:" + program, source]) { UseShellExecute = false, RedirectStandardOutput = true, CreateNoWindow = true })!;
        var said = p.StandardOutput.ReadToEnd();
        p.WaitForExit();
        Assert.True(p.ExitCode == 0, said);
    }
}
