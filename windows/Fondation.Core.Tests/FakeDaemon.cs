using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;

namespace Fondation.Core.Tests;

/// <summary>Just enough HTTP and WebSocket to answer the core: one request per connection.</summary>
internal sealed class FakeDaemon : IDisposable
{
    public const int Big = 6 << 20;

    private const string Shell = """
        {"environment":{"environment_id":"env_fake","name":"Fake","hostname":"h","os":"windows","arch":"x86_64",
        "always_on":false,"protocol_version":2,"daemon_version":"0","idle_rss_kb":1,"routes":[]},
        "projects":[],"active_threads":[],"settled_count":0,"cursor_seq":0}
        """;

    private readonly TcpListener server = new(IPAddress.Loopback, 0);

    public FakeDaemon()
    {
        server.Start();
        _ = Task.Run(async () =>
        {
            while (true)
            {
                var client = await server.AcceptTcpClientAsync();
                _ = Task.Run(() => Serve(client));
            }
        });
    }

    public string Url => $"http://127.0.0.1:{((IPEndPoint)server.LocalEndpoint).Port}";

    public void Dispose() => server.Stop();

    private static void Serve(TcpClient client)
    {
        using var _ = client;
        var stream = client.GetStream();
        var head = new List<string>();
        for (var line = ReadLine(stream); line.Length > 0; line = ReadLine(stream)) head.Add(line);
        string? Header(string name) => head
            .FirstOrDefault(l => l.StartsWith(name + ":", StringComparison.OrdinalIgnoreCase))?[(name.Length + 1)..].Trim();
        var body = new byte[int.Parse(Header("content-length") ?? "0")];
        stream.ReadExactly(body);
        switch (head[0].Split(' ')[1].Split('?')[0])
        {
            case "/api/shell": Answer(stream, "200 OK", Encoding.UTF8.GetBytes(Shell)); break;
            case "/api/echo": Answer(stream, "200 OK", body); break;
            case "/api/big": Answer(stream, "200 OK", new byte[Big]); break;
            case "/api/refuse": Answer(stream, "409 Conflict", "busy"u8.ToArray()); break;
            case "/api/ws": WebSocket(stream, Header("sec-websocket-key")!); break;
            default: Answer(stream, "404 Not Found", []); break;
        }
    }

    private static void Answer(Stream stream, string status, byte[] body)
    {
        stream.Write(Encoding.ASCII.GetBytes(
            $"HTTP/1.1 {status}\r\ncontent-length: {body.Length}\r\nconnection: close\r\n\r\n"));
        stream.Write(body);
    }

    /// <summary>Repeats the first message (a short text), then closes with 4001.</summary>
    private static void WebSocket(Stream stream, string key)
    {
        var accept = Convert.ToBase64String(
            SHA1.HashData(Encoding.ASCII.GetBytes(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")));
        stream.Write(Encoding.ASCII.GetBytes(
            "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\n" +
            $"sec-websocket-accept: {accept}\r\n\r\n"));
        var start = new byte[6];
        stream.ReadExactly(start);
        var text = new byte[start[1] & 0x7F];
        stream.ReadExactly(text);
        for (var i = 0; i < text.Length; i++) text[i] ^= start[2 + i % 4];
        stream.Write([0x81, (byte)text.Length, .. text]);
        stream.Write([0x88, 2, 4001 >> 8, 4001 & 0xFF]);
        stream.ReadByte();
    }

    private static string ReadLine(Stream stream)
    {
        var line = new StringBuilder();
        for (var b = stream.ReadByte(); b is not (-1 or '\n'); b = stream.ReadByte())
            if (b != '\r') line.Append((char)b);
        return line.ToString();
    }
}
