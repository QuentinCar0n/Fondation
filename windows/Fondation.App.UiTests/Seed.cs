using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Fondation.App.UiTests;

/// <summary>
/// Puts items in the threads of a daemon that does not run: a real page of the daemon with every type of item, and
/// threads of any length. Only in the throwaway account of the harness. It writes with the SQLite of Windows.
/// </summary>
internal sealed class Seed : IDisposable
{
    private readonly nint db;
    private readonly Dictionary<string, ulong> last = [];

    public Seed(string dataFolder)
    {
        Check(sqlite3_open16(Path.Combine(dataFolder, "state.sqlite"), out db));
        Run("BEGIN");
    }

    /// <summary>A new database made by these statements.</summary>
    public static void Database(string file, params string[] statements)
    {
        using var made = new Seed(file, true);
        foreach (var s in statements) made.Run(s);
    }

    private Seed(string file, bool _)
    {
        Check(sqlite3_open16(file, out db));
        Run("BEGIN");
    }

    /// <summary>An item after the last one of its thread. <paramref name="kind"/> as on the wire: <c>type</c> and the fields.</summary>
    public string Add(string thread, string run, long at, object kind, string? id = null)
    {
        var ordinal = last[thread] = last.GetValueOrDefault(thread) + 1;
        id ??= $"itm_{thread}_{ordinal}";
        var item = new JsonObject
        {
            ["id"] = id, ["thread_id"] = thread, ["run_id"] = run, ["ordinal"] = ordinal, ["created_at_ms"] = at, ["updated_at_ms"] = at, ["kind"] = JsonSerializer.SerializeToNode(kind),
        };
        Run("INSERT OR REPLACE INTO proj_turn_items (id, thread_id, ordinal, payload, updated_at) VALUES (?1, ?2, ?3, ?4, ?5)", id, thread, (long)ordinal, Pack(item), at);
        return id;
    }

    public void Clear(string thread) => Run("DELETE FROM proj_turn_items WHERE thread_id = ?1", thread);

    public void Dispose()
    {
        Run("COMMIT");
        sqlite3_close(db);
    }

    /// <summary>MessagePack, as the store keeps its items.</summary>
    private static byte[] Pack(JsonNode? node)
    {
        var to = new MemoryStream();
        void Size(int n, byte small, int most, byte wide)
        {
            if (n < most) to.WriteByte((byte)(small | n));
            else to.Write([wide, (byte)(n >> 24), (byte)(n >> 16), (byte)(n >> 8), (byte)n]);
        }
        void Text(string s)
        {
            var bytes = Encoding.UTF8.GetBytes(s);
            Size(bytes.Length, 0xA0, 32, 0xDB);
            to.Write(bytes);
        }
        void Put(JsonNode? n)
        {
            switch (n)
            {
                case null: to.WriteByte(0xC0); break;
                case JsonObject o: Size(o.Count, 0x80, 16, 0xDF); foreach (var (k, v) in o) { Text(k); Put(v); } break;
                case JsonArray a: Size(a.Count, 0x90, 16, 0xDD); foreach (var v in a) Put(v); break;
                default:
                    var e = JsonSerializer.SerializeToElement(n);
                    if (e.ValueKind == JsonValueKind.String) Text(e.GetString()!);
                    else if (e.ValueKind is JsonValueKind.True or JsonValueKind.False) to.WriteByte((byte)(e.ValueKind == JsonValueKind.True ? 0xC3 : 0xC2));
                    else
                    {
                        var number = BitConverter.GetBytes(e.GetInt64());
                        Array.Reverse(number);
                        to.WriteByte(0xD3);
                        to.Write(number);
                    }
                    break;
            }
        }
        Put(node);
        return to.ToArray();
    }

    /// <summary>A statement with its values: ?1, ?2.</summary>
    public void Run(string sql, params object[] values)
    {
        Check(sqlite3_prepare16_v2(db, sql, -1, out var statement, 0));
        for (var i = 0; i < values.Length; i++)
        {
            Check(values[i] switch
            {
                string s => sqlite3_bind_text16(statement, i + 1, s, -1, -1),
                byte[] b => sqlite3_bind_blob(statement, i + 1, b, b.Length, -1),
                var n => sqlite3_bind_int64(statement, i + 1, Convert.ToInt64(n)),
            });
        }
        var step = sqlite3_step(statement);
        sqlite3_finalize(statement);
        if (step is not (100 or 101)) Check(step);
    }

    private void Check(int code)
    {
        if (code != 0) throw new InvalidOperationException($"sqlite {code}: {(db == 0 ? "" : Marshal.PtrToStringUni(sqlite3_errmsg16(db)))}");
    }

    private const string Dll = "winsqlite3.dll";
    [DllImport(Dll, CharSet = CharSet.Unicode)] private static extern int sqlite3_open16(string file, out nint db);
    [DllImport(Dll)] private static extern int sqlite3_close(nint db);
    [DllImport(Dll, CharSet = CharSet.Unicode)] private static extern int sqlite3_prepare16_v2(nint db, string sql, int length, out nint statement, nint tail);
    [DllImport(Dll, CharSet = CharSet.Unicode)] private static extern int sqlite3_bind_text16(nint statement, int index, string text, int length, nint free);
    [DllImport(Dll)] private static extern int sqlite3_bind_blob(nint statement, int index, byte[] data, int length, nint free);
    [DllImport(Dll)] private static extern int sqlite3_bind_int64(nint statement, int index, long value);
    [DllImport(Dll)] private static extern int sqlite3_step(nint statement);
    [DllImport(Dll)] private static extern int sqlite3_finalize(nint statement);
    [DllImport(Dll)] private static extern nint sqlite3_errmsg16(nint db);
}
