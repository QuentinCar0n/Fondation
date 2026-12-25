import FondationKit
import SwiftUI

// Settings > Customize > Widgets on the Mac: the Home Screen widgets the user made ("Make your own widgets").
// The iPhone draws them; here they are listed and managed (refresh, delete, add a template). Data comes from
// the daemon (/api/widgets, crates/fondation-remote/src/widgets).

struct MacCustomWidget: Identifiable, Equatable {
    var id: String
    var name: String
    var description: String
    var families: [String]
    var sources: [String]
    var errors: [String]
    var updatedAtMs: Int64

    init?(_ o: [String: Any]) {
        guard let id = o["id"] as? String else { return nil }
        self.id = id
        name = o["name"] as? String ?? "Widget"
        description = o["description"] as? String ?? ""
        families = ["small", "medium", "large"].filter { (o["layouts"] as? [String: Any])?[$0] != nil }
        sources = ((o["sources"] as? [String: Any])?.keys).map { Array($0).sorted() } ?? []
        let resolved = o["resolved"] as? [String: Any]
        errors = ((resolved?["errors"] as? [String: Any]) ?? [:]).map { "\($0.key): \($0.value)" }.sorted()
        updatedAtMs = (resolved?["updatedAtMs"] as? NSNumber)?.int64Value ?? 0
    }
}

@Observable @MainActor
final class MacWidgetsModel {
    var widgets: [MacCustomWidget] = []
    var templates: [(id: String, name: String)] = []
    var error: String?
    var loaded = false

    private func call(_ base: URL, _ path: String, method: String = "GET") async throws -> Any {
        var req = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 40)
        req.httpMethod = method
        let (data, resp) = try await DaemonClient.shared.data(for: req)
        guard (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true else {
            throw URLError(.badServerResponse)
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    func load(_ base: URL) async {
        do {
            let list = try await call(base, "api/widgets") as? [String: Any]
            widgets = (list?["widgets"] as? [[String: Any]] ?? []).compactMap(MacCustomWidget.init)
            if templates.isEmpty, let t = try await call(base, "api/widgets/templates") as? [String: Any] {
                templates = (t["templates"] as? [[String: Any]] ?? []).compactMap { o in
                    guard let id = o["id"] as? String, let name = o["name"] as? String else { return nil }
                    return (id, name)
                }
            }
            error = nil
        } catch {
            self.error = "Could not reach the daemon."
        }
        loaded = true
    }

    func refresh(_ base: URL, _ w: MacCustomWidget) async {
        _ = try? await call(base, "api/widgets/\(w.id)/refresh", method: "POST")
        await load(base)
    }

    func delete(_ base: URL, _ w: MacCustomWidget) async {
        _ = try? await call(base, "api/widgets/\(w.id)", method: "DELETE")
        await load(base)
    }

    func install(_ base: URL, _ template: String) async {
        _ = try? await call(base, "api/widgets/templates/\(template)", method: "POST")
        await load(base)
    }
}

struct WidgetsSettingsSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    let baseURL: URL
    @State private var model = MacWidgetsModel()
    @State private var infoNotes = PageInfoNotes()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Widgets").textFont(FStyle.heading(20, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                    PageNote("Home Screen widgets for your iPhone and iPad. Ask any agent to make one, or add a template.")
                        .settingsFont(12.5).foregroundStyle(SettingsColors.muted(scheme))
                }
                Spacer()
                PageInfoNotesButton(pageTitle: "Widgets", notes: infoNotes)
                Menu {
                    ForEach(model.templates, id: \.id) { t in
                        Button(t.name) { Task { await model.install(baseURL, t.id) } }
                    }
                } label: { ControlTitle("Add template") }
                .fixedSize()
                .disabled(model.templates.isEmpty)
            }
            SettingsNavCard {
                if model.widgets.isEmpty {
                    Text(model.loaded ? "No widgets yet." : "Loading...")
                        .settingsFont(13).foregroundStyle(SettingsColors.muted(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
                ForEach(Array(model.widgets.enumerated()), id: \.element.id) { i, w in
                    if i > 0 { SettingsNavSeparator().padding(.leading, 12) }
                    row(w)
                }
            }
            if let e = model.error { Text(e).settingsFont(12).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .frame(minHeight: 320, alignment: .top)
        .pageInfoHost(infoNotes)
        .task { await model.load(baseURL) }
    }

    private func row(_ w: MacCustomWidget) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "square.grid.2x2.fill").glyphFont(15).foregroundStyle(FStyle.accent(scheme))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(w.name).settingsFont(13.5, .semibold).foregroundStyle(SettingsColors.strong(scheme))
                if !w.description.isEmpty {
                    Text(w.description).settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                }
                Text(([w.families.joined(separator: ", ")] + (w.sources.isEmpty ? [] : ["sources: " + w.sources.joined(separator: ", ")]))
                    .joined(separator: "  ·  "))
                    .textFont(FStyle.status(11)).foregroundStyle(SettingsColors.muted(scheme))
                ForEach(w.errors, id: \.self) { e in
                    Label(e, systemImage: "exclamationmark.triangle.fill").settingsFont(11.5).foregroundStyle(.orange).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if !w.sources.isEmpty {
                Button { Task { await model.refresh(baseURL, w) } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Read its data again")
            }
            Button(role: .destructive) { Task { await model.delete(baseURL, w) } } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless).help("Delete")
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}
