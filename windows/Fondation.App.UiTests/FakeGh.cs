using System.Diagnostics;
using System.Text.Json.Nodes;
using Xunit;

namespace Fondation.App.UiTests;

/// <summary>
/// A program named gh for the throwaway account: it answers the daemon from a file, <c>.fakegh\state.json</c>, and
/// writes there what it is asked to change. No network, no account of a person. Its calls are in <c>calls.txt</c>.
/// </summary>
internal static class FakeGh
{
    private static readonly string Home = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".fakegh");

    private const string Source = """
        using System; using System.IO; using System.Linq; using System.Text; using System.Threading; using System.Collections; using System.Collections.Generic; using System.Web.Script.Serialization;
        static class P {
          static readonly JavaScriptSerializer J = new JavaScriptSerializer { MaxJsonLength = 1 << 28 };
          static Dictionary<string, object> S; static string F;
          static Dictionary<string, object> D(object o) { return (Dictionary<string, object>)o; }
          static object[] A(object o) { return o == null ? new object[0] : (object[])o; }
          static void Out(object o) { var b = new UTF8Encoding(false).GetBytes(o is string ? (string)o : J.Serialize(o)); using (var s = Console.OpenStandardOutput()) s.Write(b, 0, b.Length); }
          static int Fail(string why) { Console.Error.Write(why); return 1; }
          static Dictionary<string, object> Find(string kind, string n) { return A(S[kind]).Select(D).FirstOrDefault(x => x["number"].ToString() == n); }
          static string Opt(string[] a, string name) { var hit = a.FirstOrDefault(x => x.StartsWith(name + "=")); if (hit != null) return hit.Substring(name.Length + 1); var i = Array.IndexOf(a, name); return i >= 0 && i + 1 < a.Length ? a[i + 1] : null; }
          static string Now() { return DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ"); }
          static Dictionary<string, object> Me() { return new Dictionary<string, object> { { "login", S["viewer"] } }; }
          static void Push(Dictionary<string, object> o, string key, object v) { o[key] = A(o.ContainsKey(key) ? o[key] : null).Concat(new[] { v }).ToArray(); }
          static void Comment(Dictionary<string, object> o, string body) { var id = 9000 + A(o["comments"]).Length; Push(o, "comments", new Dictionary<string, object> { { "author", Me() }, { "body", body }, { "createdAt", Now() }, { "url", o["url"] + "#issuecomment-" + id } }); }
          static void Names(Dictionary<string, object> o, string key, string field, string add, string remove) {
            var now = A(o.ContainsKey(key) ? o[key] : null).Select(D).ToList();
            foreach (var n in (add ?? "").Split(',').Where(x => x.Length > 0)) if (!now.Any(x => (string)x[field] == n)) now.Add(new Dictionary<string, object> { { field, n }, { "color", "" } });
            foreach (var n in (remove ?? "").Split(',')) now.RemoveAll(x => (string)x[field] == n);
            o[key] = now.ToArray();
          }
          static object Slow(string what) { object ms; if (S.TryGetValue("slow", out ms) && D(ms).ContainsKey(what)) Thread.Sleep(Convert.ToInt32(D(ms)[what])); return null; }
          static int Main(string[] a) {
            var home = Path.Combine(Environment.GetEnvironmentVariable("USERPROFILE"), ".fakegh");
            F = Path.Combine(home, "state.json");
            using (var one = new Mutex(false, "Local\\fakegh")) {
              try { one.WaitOne(); } catch (AbandonedMutexException) { }
              try {
                File.AppendAllText(Path.Combine(home, "calls.txt"), string.Join(" ", a).Replace("\n", " ").Replace("\r", "") + "\n");
                S = D(J.DeserializeObject(File.ReadAllText(F)));
                object fail; if (S.TryGetValue("fail", out fail) && fail != null) foreach (var f in D(fail)) if (string.Join(" ", a).Contains(f.Key)) return Fail((string)f.Value);
                var code = Run(a);
                return code;
              } finally { one.ReleaseMutex(); }
            }
          }
          static void Save() { File.WriteAllText(F, J.Serialize(S)); }
          static int Run(string[] a) {
            var v = a[0] + " " + (a.Length > 1 ? a[1] : "");
            var n = a.Length > 2 ? a[2] : "";
            if (v == "auth status") return 0;
            if (v == "api user") { Out(Me()); return 0; }
            if (v == "repo view") { Out(new Dictionary<string, object> { { "viewerPermission", S["permission"] }, { "assignableUsers", S["people"] } }); return 0; }
            if (v == "label list") { Out(S["labels"]); return 0; }
            if (v == "pr list" || v == "issue list") {
              var state = (Opt(a, "--state") ?? "open").ToUpperInvariant(); var limit = int.Parse(Opt(a, "--limit"));
              var kind = a[0] == "pr" ? "prs" : "issues";
              // Every project of the test has a gh of its own answers: the folder says which.
              var place = Path.GetFileName(Directory.GetCurrentDirectory());
              var all = A(S[kind]).Select(D).Where(x => (string)x["repo"] == place && (state == "ALL" || (string)x["state"] == state));
              if (a.Contains("--search")) all = all.Where(x => x.ContainsKey("mentions"));
              Out(all.Take(limit).ToArray()); return 0;
            }
            if (v == "pr view" || v == "issue view") { var o = Find(a[0] == "pr" ? "prs" : "issues", n); if (o == null) return Fail("GraphQL: Could not resolve to a PullRequest with the number of " + n + "."); Out(o); return 0; }
            if (v == "pr diff") { var o = Find("prs", n); if (!o.ContainsKey("diff")) return Fail("HTTP 406: Sorry, the diff exceeded the maximum number of lines"); Out((string)o["diff"]); return 0; }
            if (v == "pr create") { Out((string)S["created"]); return 0; }
            if (a[0] == "pr" || a[0] == "issue") {
              var o = Find(a[0] == "pr" ? "prs" : "issues", n); var body = Opt(a, "--body");
              if (o == null) return Fail("not found");
              switch (a[1]) {
                case "merge": if (a.Contains("--disable-auto")) o["autoMergeRequest"] = null; else if (a.Contains("--auto")) o["autoMergeRequest"] = new Dictionary<string, object> { { "mergeMethod", "SQUASH" } }; else { o["state"] = "MERGED"; o["mergedAt"] = Now(); } break;
                case "close": if (Opt(a, "--comment") != null) Comment(o, Opt(a, "--comment")); o["state"] = "CLOSED"; o["closedAt"] = Now(); if (a[0] == "issue") o["stateReason"] = Opt(a, "--reason") == "not planned" ? "NOT_PLANNED" : "COMPLETED"; break;
                case "reopen": o["state"] = "OPEN"; o["closedAt"] = null; o["stateReason"] = null; break;
                case "ready": o["isDraft"] = a.Contains("--undo"); break;
                case "comment": Comment(o, body); break;
                case "review": Push(o, "latestReviews", new Dictionary<string, object> { { "author", Me() }, { "state", a.Contains("--approve") ? "APPROVED" : a.Contains("--request-changes") ? "CHANGES_REQUESTED" : "COMMENTED" } }); break;
                case "edit":
                  if (Opt(a, "--title") != null) o["title"] = Opt(a, "--title");
                  if (body != null) o["body"] = body;
                  Names(o, "labels", "name", Opt(a, "--add-label"), Opt(a, "--remove-label"));
                  Names(o, "reviewRequests", "login", Opt(a, "--add-reviewer"), Opt(a, "--remove-reviewer"));
                  Names(o, "assignees", "login", Opt(a, "--add-assignee"), Opt(a, "--remove-assignee")); break;
                case "checkout": return 0;
              }
              Save(); Out("ok"); return 0;
            }
            if (v == "api graphql") {
              var query = a.Last();
              if (query.Contains("reviewThreads")) {
                var number = a.First(x => x.StartsWith("number=")).Substring(7); var most = int.Parse(a.First(x => x.StartsWith("comments=")).Substring(9));
                var o = Find("prs", number);
                var nodes = A(o != null && o.ContainsKey("threads") ? o["threads"] : null).Select(D).Select(t => { var c = A(t["all"]); var x = new Dictionary<string, object>(t); x["comments"] = new Dictionary<string, object> { { "totalCount", c.Length }, { "nodes", c.Take(most).ToArray() } }; return x; }).ToArray();
                Out(new Dictionary<string, object> { { "data", new Dictionary<string, object> { { "repository", new Dictionary<string, object> { { "pullRequest", new Dictionary<string, object> { { "reviewThreads", new Dictionary<string, object> { { "nodes", nodes } } } } } } } } } }); return 0;
              }
              var id = a.First(x => x.StartsWith("id=")).Substring(3);
              foreach (var p in A(S["prs"]).Select(D).Where(x => x.ContainsKey("threads"))) foreach (var t in A(p["threads"]).Select(D).Where(x => (string)x["id"] == id)) {
                if (query.Contains("Reply")) Push(t, "all", new Dictionary<string, object> { { "id", "c" + DateTime.UtcNow.Ticks }, { "databaseId", 77 }, { "author", Me() }, { "body", a.First(x => x.StartsWith("body=")).Substring(5) }, { "createdAt", Now() }, { "url", "" } });
                else t["isResolved"] = !query.Contains("unresolve");
              }
              Save(); Out("{}"); return 0;
            }
            if (a[0] == "api") {
              var path = a.First(x => x.StartsWith("repos/"));
              if (path.Contains("/files?")) { var number = path.Split('/')[4]; var page = int.Parse(path.Substring(path.LastIndexOf('=') + 1)); Out(A(Find("prs", number)["pages"]).Skip((page - 1) * 30).Take(30).ToArray()); return 0; }
              if (path.Contains("/commits/")) { Out((string)S["commitDiff"]); return 0; }
              if (path.Contains("/issues/comments/") && a.Contains("PATCH")) { var end = "issuecomment-" + path.Substring(path.LastIndexOf('/') + 1); foreach (var o in A(S["prs"]).Concat(A(S["issues"])).Select(D)) foreach (var c in A(o["comments"]).Select(D).Where(c => c.ContainsKey("url") && ((string)c["url"]).EndsWith(end))) c["body"] = a.Last().Substring(5); Save(); }
              Out("{}"); return 0;
            }
            return Fail("unknown command " + v);
          }
        }
        """;

    /// <summary>Put before the real one, for the daemon that the app starts.</summary>
    public static void Install(JsonObject state)
    {
        var bin = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".local", "bin");
        Directory.CreateDirectory(bin);
        Directory.CreateDirectory(Home);
        File.Delete(Path.Combine(Home, "calls.txt"));
        Write(state);
        var program = Path.Combine(bin, "gh.exe");
        if (!File.Exists(program))
        {
            var source = Path.Combine(bin, "gh.cs");
            File.WriteAllText(source, Source);
            var compiler = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), @"Microsoft.NET\Framework64\v4.0.30319\csc.exe");
            using var p = Process.Start(new ProcessStartInfo(compiler, ["/nologo", "/r:System.Web.Extensions.dll", "/out:" + program, source]) { UseShellExecute = false, RedirectStandardOutput = true, CreateNoWindow = true })!;
            var said = p.StandardOutput.ReadToEnd();
            p.WaitForExit();
            Assert.True(p.ExitCode == 0, said);
        }
        var path = Environment.GetEnvironmentVariable("PATH") ?? "";
        if (!path.StartsWith(bin, StringComparison.OrdinalIgnoreCase)) Environment.SetEnvironmentVariable("PATH", bin + ";" + path);
    }

    public static void Write(JsonObject state) => File.WriteAllText(Path.Combine(Home, "state.json"), state.ToJsonString());

    public static JsonObject Read()
    {
        for (var i = 0; ; i++)
        {
            try { return JsonNode.Parse(File.ReadAllText(Path.Combine(Home, "state.json")))!.AsObject(); }
            catch (Exception e) when (i < 20 && e is IOException or System.Text.Json.JsonException) { Thread.Sleep(100); }
        }
    }

    public static JsonObject Item(string kind, int number) => Read()[kind]!.AsArray().First(p => p!["number"]!.GetValue<int>() == number)!.AsObject();

    /// <summary>Changes one pull request or issue behind the back of the app.</summary>
    public static void Change(string kind, int number, Action<JsonObject> change)
    {
        var state = Read();
        change(state[kind]!.AsArray().First(p => p!["number"]!.GetValue<int>() == number)!.AsObject());
        Write(state);
    }

    public static void Set(string key, JsonNode? value)
    {
        var state = Read();
        state[key] = value;
        Write(state);
    }

    public static string Calls => File.ReadAllText(Path.Combine(Home, "calls.txt"));

    // What it starts with

    private static JsonObject Who(string login) => new() { ["login"] = login };
    private static string Ago(double hours) => DateTime.UtcNow.AddHours(-hours).ToString("yyyy-MM-ddTHH:mm:ssZ");

    public static JsonObject Comment(string by, string body, double hours, string url = "", bool minimized = false) => new()
    {
        ["author"] = Who(by), ["body"] = body, ["createdAt"] = Ago(hours), ["url"] = url, ["isMinimized"] = minimized, ["minimizedReason"] = minimized ? "resolved" : null,
    };

    private static JsonObject Check(string name, string? conclusion, string status = "COMPLETED", string url = "https://github.com/acme/web-shop/actions/runs/42/job/1") => new() { ["name"] = name, ["status"] = status, ["conclusion"] = conclusion, ["detailsUrl"] = url };

    private static JsonObject Label(string name, string color) => new() { ["name"] = name, ["color"] = color };

    public static JsonObject Pull(int number, string title, string head, string by = "ann", string into = "main", string repo = "web-shop", double hours = 5, Action<JsonObject>? with = null)
    {
        var p = new JsonObject
        {
            ["repo"] = repo, ["number"] = number, ["id"] = "PR_" + number, ["title"] = title, ["state"] = "OPEN", ["body"] = "", ["author"] = Who(by), ["headRefName"] = head, ["baseRefName"] = into, ["url"] = $"https://github.com/acme/{repo}/pull/{number}",
            ["isDraft"] = false, ["reviewDecision"] = "", ["additions"] = number % 40 + 1, ["deletions"] = number % 7, ["changedFiles"] = 1, ["createdAt"] = Ago(hours + 20), ["updatedAt"] = Ago(hours), ["mergedAt"] = null, ["closedAt"] = null,
            ["mergeable"] = "MERGEABLE", ["mergeStateStatus"] = "CLEAN", ["labels"] = new JsonArray(), ["reviewRequests"] = new JsonArray(), ["latestReviews"] = new JsonArray(), ["reviews"] = new JsonArray(), ["statusCheckRollup"] = new JsonArray(),
            ["comments"] = new JsonArray(), ["files"] = new JsonArray(), ["commits"] = new JsonArray(), ["headRefOid"] = $"{number:x8}aabbccdd", ["autoMergeRequest"] = null, ["reactionGroups"] = new JsonArray(),
        };
        with?.Invoke(p);
        return p;
    }

    public static JsonObject Issue(int number, string title, string by = "ann", string repo = "web-shop", double hours = 5, Action<JsonObject>? with = null)
    {
        var i = new JsonObject
        {
            ["repo"] = repo, ["number"] = number, ["title"] = title, ["state"] = "OPEN", ["stateReason"] = null, ["body"] = "", ["author"] = Who(by), ["url"] = $"https://github.com/acme/{repo}/issues/{number}", ["labels"] = new JsonArray(), ["assignees"] = new JsonArray(),
            ["createdAt"] = Ago(hours + 30), ["updatedAt"] = Ago(hours), ["closedAt"] = null, ["comments"] = new JsonArray(),
        };
        with?.Invoke(i);
        return i;
    }

    public const string Diff = """
        diff --git a/src/checkout.ts b/src/checkout.ts
        --- a/src/checkout.ts
        +++ b/src/checkout.ts
        @@ -1,8 +1,10 @@
         import { charge } from "./payments";

        -export async function submit(form: Form) {
        +export async function submit(form: Form, draft: Draft) {
        +  draft.save(form.address);
           const result = await charge(form.card);
           if (!result.ok) {
        -    form.reset();
        +    form.card = "";
        +    form.address = draft.address;
             return result.reason;
           }
        @@ -20,3 +22,3 @@
         export function total(items: Item[]) {
        -	return items.reduce((a, b) => a + b.price, 0);
        +  return items.reduce((a, b) => a + b.price, 0);
         }
        diff --git a/src/draft.ts b/src/draft.ts
        new file mode 100644
        --- /dev/null
        +++ b/src/draft.ts
        @@ -0,0 +1,6 @@
        +export class Draft {
        +  address = "";
        +  save(address: string) {
        +    this.address = address;
        +  }
        +}
        diff --git a/tests/checkout.test.ts b/tests/checkout.test.ts
        --- a/tests/checkout.test.ts
        +++ b/tests/checkout.test.ts
        @@ -4,2 +4,3 @@
         test("a refused card", async () => {
        +  expect(form.address).toBe("1 Main Street");
         });

        """;

    public static JsonObject State()
    {
        const string url = "https://github.com/acme/web-shop/pull/101";
        var pulls = new List<JsonObject>
        {
            Pull(101, "Checkout keeps the address when the card is refused", "fix-address", hours: 2, with: p =>
            {
                p["body"] = "The address was lost with the card.\n\n- keeps a **draft** of the form\n- see `src/draft.ts` and #12";
                (p["additions"], p["deletions"], p["changedFiles"], p["reviewDecision"]) = (12, 3, 3, "REVIEW_REQUIRED");
                p["labels"] = new JsonArray(Label("bug", "d73a4a"), Label("checkout", "0e8a16"), Label("ui", "5319e7"));
                p["reviewRequests"] = new JsonArray(Who("dan"));
                p["latestReviews"] = new JsonArray(new JsonObject { ["author"] = Who("carl"), ["state"] = "APPROVED" });
                p["reviews"] = new JsonArray(new JsonObject { ["author"] = Who("carl"), ["state"] = "APPROVED", ["body"] = "Good.", ["submittedAt"] = Ago(3) });
                p["statusCheckRollup"] = new JsonArray(Check("build", "SUCCESS"), Check("lint", "SKIPPED"), Check("unit tests", "SUCCESS"));
                p["comments"] = new JsonArray(Comment("carl", "Does it survive a reload?", 6, url + "#issuecomment-501"), Comment("me", "Yes, the draft is kept.", 5, url + "#issuecomment-502"), Comment("dependabot[bot]", "A new version is there.", 4, url + "#issuecomment-503"),
                    Comment("dan", "Old remark.", 7, url + "#issuecomment-504", true));
                p["files"] = new JsonArray(File("src/checkout.ts", 5, 3), File("src/draft.ts", 6, 0), File("tests/checkout.test.ts", 1, 0));
                p["commits"] = new JsonArray(Commit("a1b2c3d4e5f6", "Keep a draft of the form", 20), Commit("b2c3d4e5f6a1", "Test the refused card", 8));
                p["diff"] = Diff.ReplaceLineEndings("\n");
                p["threads"] = new JsonArray(Thread("PRRT_1", "src/checkout.ts", 4, false, ("carl", "Save after the check?"), ("me", "It must be there before.")), Thread("PRRT_2", "src/draft.ts", 2, true, ("dan", "A better name?")), Thread("PRRT_3", "src/gone.ts", 9, false, ("dan", "This file is not here any more.")));
            }),
            Pull(102, "Checkout shows why a card is refused", "refused-reason", into: "fix-address", hours: 1, with: p => { p["labels"] = new JsonArray(Label("ui", "5319e7")); p["reviewDecision"] = "APPROVED"; p["statusCheckRollup"] = new JsonArray(Check("build", null, "IN_PROGRESS")); }),
            Pull(103, "Try the new payment form", "new-form", "me", hours: 30, with: p => p["isDraft"] = true),
            Pull(104, "Move the prices to cents", "cents", "dan", hours: 9, with: p =>
            {
                (p["mergeable"], p["mergeStateStatus"], p["reviewDecision"]) = ("CONFLICTING", "DIRTY", "CHANGES_REQUESTED");
                p["statusCheckRollup"] = new JsonArray(Check("build", "FAILURE"), Check("deploy preview", "ACTION_REQUIRED"));
                p["autoMergeRequest"] = new JsonObject { ["mergeMethod"] = "SQUASH" };
            }),
            Pull(105, "An idea that did not work", "idea", "dan", hours: 80, with: p => { p["state"] = "CLOSED"; p["closedAt"] = Ago(80); }),
            Pull(106, "Faster search", "search", "carl", hours: 90, with: p => { p["state"] = "MERGED"; p["mergedAt"] = Ago(90); }),
            Pull(107, "Many files", "many", "carl", hours: 60, with: p => { p["changedFiles"] = 45; p["pages"] = new JsonArray([.. Enumerable.Range(1, 45).Select(i => new JsonObject { ["filename"] = $"src/part{i:00}.ts", ["status"] = "modified", ["additions"] = 1, ["deletions"] = 0, ["patch"] = $"@@ -1,1 +1,2 @@\n const a = {i};\n+const b = {i};" })]); }),
            Pull(201, "Limit the public API", "limits", "me", repo: "api-server", hours: 3, with: p => p["statusCheckRollup"] = new JsonArray(Check("build", "SUCCESS"))),
        };
        pulls.AddRange(Enumerable.Range(1, 34).Select(i => Pull(i, $"Small change number {i}", $"small-{i}", i % 3 == 0 ? "carl" : "ann", hours: 100 + i)));
        const string issue = "https://github.com/acme/web-shop/issues/12";
        var issues = new List<JsonObject>
        {
            Issue(12, "The address is lost when the card is refused", hours: 2, with: i =>
            {
                i["body"] = "1. Fill the form\n2. Use a card that is refused\n\nThe address is **empty**.";
                i["labels"] = new JsonArray(Label("bug", "d73a4a"), Label("checkout", "0e8a16"));
                i["assignees"] = new JsonArray(Who("me"));
                i["mentions"] = true;
                i["comments"] = new JsonArray([.. Enumerable.Range(1, 32).Select(n => Comment(n % 2 == 0 ? "carl" : "dan", $"Remark {n}", 60 - n, $"{issue}#issuecomment-{600 + n}"))]);
            }),
            Issue(13, "Dark mode for the invoices", "me", hours: 20, with: i => i["labels"] = new JsonArray(Label("ui", "5319e7"))),
            Issue(14, "Prices are rounded twice", "dan", hours: 40, with: i => { i["state"] = "CLOSED"; i["stateReason"] = "NOT_PLANNED"; i["closedAt"] = Ago(40); }),
            Issue(21, "The API needs a limit", "carl", "api-server", 4),
        };
        return new JsonObject
        {
            ["viewer"] = "me", ["permission"] = "WRITE", ["created"] = "https://github.com/acme/web-shop/pull/300",
            ["people"] = new JsonArray(Who("ann"), Who("carl"), Who("dan"), Who("zoe")), ["labels"] = new JsonArray(Label("bug", "d73a4a"), Label("checkout", "0e8a16"), Label("ui", "5319e7"), Label("later", "fbca04")),
            ["commitDiff"] = "diff --git a/src/draft.ts b/src/draft.ts\n--- a/src/draft.ts\n+++ b/src/draft.ts\n@@ -1,1 +1,2 @@\n const a = 1;\n+const only = \"this commit\";\n",
            ["prs"] = new JsonArray([.. pulls]), ["issues"] = new JsonArray([.. issues]),
        };
        static JsonObject File(string path, int added, int removed) => new() { ["path"] = path, ["additions"] = added, ["deletions"] = removed };
        static JsonObject Commit(string oid, string message, double hours) => new() { ["oid"] = oid, ["messageHeadline"] = message, ["committedDate"] = Ago(hours), ["authors"] = new JsonArray(Who("ann")) };
        static JsonObject Thread(string id, string path, int line, bool resolved, params (string By, string Text)[] all) => new()
        {
            ["id"] = id, ["isResolved"] = resolved, ["isOutdated"] = path.Contains("gone"), ["path"] = path, ["line"] = line, ["diffSide"] = "RIGHT",
            ["all"] = new JsonArray([.. all.Select((c, i) => new JsonObject { ["id"] = $"{id}_{i}", ["databaseId"] = 700 + i, ["author"] = Who(c.By), ["body"] = c.Text, ["createdAt"] = Ago(3 - i), ["url"] = "" })]),
        };
    }
}
