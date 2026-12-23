using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Fondation.App.Conversation;

/// <summary>A file an app asks to save; without data it is only named.</summary>
public sealed record McpDownload(string Name, byte[]? Data);

/// <summary>What the frame of an app does for it.</summary>
public interface IMcpHost
{
    /// <summary>"Allow {server} to run {tool}?", with what it would run.</summary>
    Task<bool> AllowToolAsync(string tool, string arguments);
    Task<bool> AllowMessageAsync(string text);
    Task<bool> AllowLinkAsync(string url);
    Task<bool> AllowFilesAsync(string names);
    void SendMessage(string text);
    void OpenLink(string url);
    Task SaveAsync(IReadOnlyList<McpDownload> files);
    void SetFullScreen(bool on);
    void Close();
    void SetHeight(double height);
}

/// <summary>
/// The bridge between a page of an MCP server and the app: JSON-RPC 2.0, as McpAppBridge of the Mac app. The page
/// can only ask; what it asks for is shown to the user first.
/// </summary>
public sealed class McpBridge(IMcpHost host)
{
    public const int MostBytes = 25 * 1024 * 1024;
    private const int Refused = -32000, BadParams = -32602, NoMethod = -32601;

    /// <summary>Runs in the page before its own scripts: what it posts to its parent comes here.</summary>
    public const string Shim = """
        (function(){
          const post = window.chrome.webview.postMessage.bind(window.chrome.webview);
          const send = (m) => post(JSON.stringify(m));
          const orig = window.postMessage.bind(window);
          const hook = function(m, o){ if (m && m.jsonrpc === '2.0' && (m.method || false) && !m.__fromHost) { send(m); return; } return orig(m, o || '*'); };
          try { window.parent.postMessage = hook; } catch(e) {}
          window.postMessage = hook;
          window.__mcpHostReply = function(m){ window.dispatchEvent(new MessageEvent('message', { data: m, source: window.parent })); };
        })();
        """;

    public bool FullScreen { get; private set; }

    /// <summary>The full screen was closed by the user.</summary>
    public void Inline() => FullScreen = false;

    /// <summary>The answer to a message of the page, as the script to run in it; null when there is none.</summary>
    public async Task<string?> TakeAsync(string message)
    {
        JsonObject? m;
        try { m = JsonNode.Parse(message) as JsonObject; }
        catch (JsonException) { return null; }
        if (Text(m?["method"]) is not { } method) return null;
        var id = m!["id"]?.DeepClone();
        var p = m["params"] as JsonObject ?? [];
        switch (method)
        {
            case "ui/initialize":
                return Result(id, new JsonObject
                {
                    ["protocolVersion"] = Text(p["protocolVersion"]) ?? "2026-01-26",
                    ["hostInfo"] = new JsonObject { ["name"] = "fondation", ["version"] = "1" },
                    ["hostCapabilities"] = new JsonObject
                    {
                        ["serverTools"] = new JsonObject(), ["message"] = new JsonObject { ["text"] = new JsonObject() }, ["openLinks"] = new JsonObject(), ["downloadFile"] = new JsonObject(),
                    },
                    ["hostContext"] = new JsonObject { ["displayMode"] = Mode, ["availableDisplayModes"] = new JsonArray("inline", "fullscreen") },
                });
            case "ping": return Result(id, []);
            case "tools/call":
                var arguments = (p["arguments"] ?? new JsonObject()).ToJsonString(new JsonSerializerOptions { WriteIndented = true });
                return Error(id, await host.AllowToolAsync(Text(p["name"]) ?? "", arguments) ? "The agent runs this tool. Ask it in the conversation." : Declined);
            case "ui/message":
                var parts = p["content"] switch { JsonArray a => a.OfType<JsonObject>(), JsonObject one => [one], _ => [] };
                var text = string.Join('\n', parts.Select(c => Text(c["text"])).OfType<string>());
                if (!await host.AllowMessageAsync(text)) return Error(id, Declined);
                host.SendMessage(text);
                return Result(id, []);
            case "ui/open-link":
                if (Text(p["url"]) is not { } raw || !Uri.TryCreate(raw, UriKind.Absolute, out var url) || url.Scheme is not ("http" or "https")) return Error(id, "Only http(s) links can be opened.", BadParams);
                if (!await host.AllowLinkAsync(raw)) return Error(id, Declined);
                host.OpenLink(url.AbsoluteUri);
                return Result(id, []);
            case "ui/download-file":
                if (Downloads(p["contents"]) is not { } files) return Error(id, "ui/download-file needs embedded resources or resource links.", BadParams);
                if (!await host.AllowFilesAsync(string.Join(", ", files.Select(f => f.Name)))) return Result(id, new JsonObject { ["isError"] = true });
                foreach (var f in files)
                {
                    if (f.Data is null) return Error(id, $"{f.Name} has no contents.");
                    if (f.Data.Length > MostBytes) return Error(id, $"{f.Name} is too large to save.");
                }
                await host.SaveAsync(files);
                return Result(id, []);
            case "ui/request-display-mode":
                if (Text(p["mode"]) is "inline" or "fullscreen")
                {
                    FullScreen = Text(p["mode"]) == "fullscreen";
                    host.SetFullScreen(FullScreen);
                }
                return Result(id, new JsonObject { ["mode"] = Mode });
            case "ui/notifications/request-teardown": host.Close(); return null;
            case "ui/notifications/size-changed":
                if (p["height"] is JsonValue h && h.TryGetValue(out double height)) host.SetHeight(Math.Clamp(height, 80, 900));
                return null;
            default: return id is null ? null : Error(id, "Method not found: " + method, NoMethod);
        }
    }

    private const string Declined = "Declined by the user.";

    private string Mode => FullScreen ? "fullscreen" : "inline";

    /// <summary>Resources in the message, as text or base64; a link to one has no contents here.</summary>
    private static List<McpDownload>? Downloads(JsonNode? contents)
    {
        if (contents is not JsonArray { Count: > 0 } list) return null;
        var files = new List<McpDownload>();
        foreach (var e in list)
        {
            if (Text(e?["type"]) == "resource" && e!["resource"] is JsonObject r) files.Add(new(Name(Text(r["uri"]), Text(r["name"])), Data(r)));
            else if (Text(e?["type"]) == "resource_link" && Text(e!["uri"]) is { } uri) files.Add(new(Name(uri, Text(e["name"])), null));
            else return null;
        }
        return files;
    }

    private static byte[]? Data(JsonObject resource)
    {
        if (Text(resource["blob"]) is { } blob)
        {
            try { return Convert.FromBase64String(blob); }
            catch (FormatException) { }
        }
        return Text(resource["text"]) is { } text ? Encoding.UTF8.GetBytes(text) : null;
    }

    /// <summary>The last part of the name, else of the address: never a path.</summary>
    private static string Name(string? uri, string? name)
    {
        var last = (string.IsNullOrEmpty(name) ? Uri.TryCreate(uri, UriKind.Absolute, out var u) ? Uri.UnescapeDataString(u.AbsolutePath) : "" : name).TrimEnd('/', '\\').Split('/', '\\')[^1];
        last = string.Concat(last.Split(Path.GetInvalidFileNameChars())).Trim(' ', '.');
        return last.Length == 0 ? "download" : last;
    }

    private static string? Text(JsonNode? node) => node is JsonValue v && v.TryGetValue(out string? s) ? s : null;

    private static string Result(JsonNode? id, JsonObject result) => Reply(new JsonObject { ["jsonrpc"] = "2.0", ["id"] = id, ["result"] = result, ["__fromHost"] = true });

    private static string Error(JsonNode? id, string message, int code = Refused) =>
        Reply(new JsonObject { ["jsonrpc"] = "2.0", ["id"] = id, ["error"] = new JsonObject { ["code"] = code, ["message"] = message }, ["__fromHost"] = true });

    private static string Reply(JsonObject message) => $"window.__mcpHostReply({message.ToJsonString()})";
}
