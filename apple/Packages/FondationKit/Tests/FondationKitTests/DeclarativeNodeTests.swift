import Foundation
import Testing
@testable import FondationKit

/// The Swift side of the declarative UI schema (`crates/fondation-protocol/src/ext_ui.rs`). The
/// fixture is written by the Rust test `shared_fixture_matches_the_schema`.
@MainActor
struct DeclarativeNodeTests {
    static var fixtureURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/ui_nodes.json")
    }

    @Test func decodesEverySharedFixture() throws {
        let nodes = UINode.decodeList(try Data(contentsOf: Self.fixtureURL))
        #expect(nodes.count == 15)
        #expect(nodes[0] == .text("hello from echo", style: "headline"))
        #expect(nodes[1] == .list([.text("one", style: nil)]))
        guard case let .form(id, fields, submit) = nodes[2] else { Issue.record("form"); return }
        #expect(id == "settings" && submit.id == "save")
        #expect(fields.map(\.kind) == [.text, .toggle])
        #expect(nodes[3] == .button(title: "Ping", action: UINodeAction(id: "ping"), role: nil))
        guard case let .timeChart(series, unit) = nodes[4] else { Issue.record("chart"); return }
        #expect(series.first?.points.count == 2 && unit == "%")
        #expect(nodes[5] == .gauge(UINodeGauge(value: 0.4, label: "Memory")))
        #expect(nodes[6] == .table(columns: ["Name", "Value"], rows: [["a", "1"]]))
        #expect(nodes[7] == .image(assetURL: "/ext/dev.fondation.echo/assets/logo.png", alt: "Logo"))
        #expect(nodes[8] == .videoStream(streamURL: "/ext/dev.fondation.jumpspace/stream", codecHint: "h264"))
        #expect(nodes[9] == .approvalCard(requestId: "req_1"))
        #expect(nodes[10] == .stack(axis: .horizontal, children: [.text("left", style: nil)]))
        #expect(nodes[11] == .gauge(UINodeGauge(value: 0.9, label: "Disk", style: "ring", valueLabel: "90%", tone: .warning)))
        let bars = UINodeBars(series: [UINodeBarSeries(name: "User"), UINodeBarSeries(name: "System", tone: .secondary)],
                              bars: [[0.1, 0.05], [0.08, 0.04]], max: 1, maxLabel: "100%", period: "Last 60 s", summary: "12% now")
        #expect(nodes[12] == .tabs([UINodeTab(id: "cpu", title: "CPU", child: .section(title: "Processor", trailing: "12%", child: .stackedBars(bars)))]))
        #expect(nodes[13] == .meterList([UINodeMeterRow(label: "Xcode", value: "42%", fraction: 0.42, tone: .critical),
                                         UINodeMeterRow(label: "Uptime", value: "3 days")]))
        #expect(nodes[14] == .unknown)
    }

    @Test func unreadableTabChildKeepsItsPlace() {
        let tabs = UINode.decode(Data(#"{"type":"tabs","items":[{"id":"a","child":{"type":"hologram"}},{"id":"b","title":"B"}]}"#.utf8))
        #expect(tabs == .tabs([UINodeTab(id: "a", title: "a", child: .unknown), UINodeTab(id: "b", title: "B", child: .unknown)]))
        let row = UINode.decode(Data(#"{"type":"meter_list","rows":[{"label":"x","value":"1","tone":"sparkling"}]}"#.utf8))
        #expect(row == .meterList([UINodeMeterRow(label: "x", value: "1")]))
    }

    @Test func unknownNodeRendersPlaceholder() {
        #expect(UINode.decode(Data(#"{"type":"hologram","depth":3}"#.utf8)) == .unknown)
        #expect(UINode.decode(Data(#"{"type":"text"}"#.utf8)) == .unknown) // missing field
        #expect(UINode.decode(Data("42".utf8)) == .unknown)
        // The rest of a list survives an unknown or unreadable member.
        let list = UINode.decode(Data(#"{"type":"list","items":[{"type":"hologram"},7,{"type":"text","text":"ok"}]}"#.utf8))
        #expect(list == .list([.unknown, .unknown, .text("ok", style: nil)]))
        let stack = UINode.decode(Data(#"{"type":"stack","axis":"depth","children":[]}"#.utf8))
        #expect(stack == .stack(axis: .unknown, children: []))
    }

    @Test func actionCallbackCarriesFormValues() {
        let fields = [UINodeField(id: "name", label: "Name", value: "echo"), UINodeField(id: "loud", label: "Loud", kind: .toggle)]
        let model = DeclarativeFormModel(fields: fields)
        #expect(model.values == ["name": "echo", "loud": "false"])
        model.binding("name").wrappedValue = "hello"
        model.toggle("loud").wrappedValue = true
        var sent: (String, [String: String])?
        model.submit(UINodeAction(id: "save")) { sent = ($0, $1) }
        #expect(sent?.0 == "save")
        #expect(sent?.1 == ["name": "hello", "loud": "true"])
    }

    @Test func surfaceLoadsAndPostsActions() async throws {
        let model = DeclarativeSurfaceModel(store: nil, extensionId: "dev.fondation.echo", contributionId: "main")
        var requests: [URLRequest] = []
        model.send = { req in
            requests.append(req)
            let body = req.httpMethod == "POST" ? #"{"ui":{"type":"text","text":"pong"}}"# : #"{"type":"text","text":"hello from echo"}"#
            return (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        await model.load()
        #expect(model.phase == .ready(.text("hello from echo", style: nil)))
        #expect(requests.last?.url?.path == "/ext/dev.fondation.echo/ui/main")
        await model.invoke("ping", values: ["a": "1"])
        #expect(requests.last?.url?.path == "/ext/dev.fondation.echo/actions/ping")
        let body = try #require(requests.last?.httpBody)
        let obj = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(obj["values"] as? [String: String] == ["a": "1"])
        #expect(model.phase == .ready(.text("pong", style: nil)))
        model.send = { req in (Data(), HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!) }
        await model.load()
        #expect(model.phase == .failed("This extension is turned off."))
    }
}
