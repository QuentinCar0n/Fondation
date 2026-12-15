import Foundation

/// Turns one request line into one reply line.
///
/// Order: decode, token (every request, control ones included), control requests, then the
/// twelve tools with the stop, lock, takeover and never captured checks. Control requests
/// are handled here without the backend, except `status` and `inspect`.
public final class RequestRouter: Sendable {
    private let backend: any ToolBackend
    private let state: HelperState
    private let token: @Sendable () -> String?

    /// `token` gives the expected token at each request (the file may be rewritten by a
    /// restarted daemon). `nil` refuses every request.
    public init(backend: any ToolBackend, state: HelperState, token: @escaping @Sendable () -> String?) {
        self.backend = backend
        self.state = state
        self.token = token
    }

    public func handle(line: String) async -> String {
        encode(await respond(to: line))
    }

    func respond(to line: String) async -> HelperResponse {
        let data = Data(line.utf8)
        let decoder = JSONDecoder()
        guard let req = try? decoder.decode(HelperRequest.self, from: data) else {
            let id = (try? decoder.decode(IdOnly.self, from: data))?.id ?? ""
            return .failure(id: id, HelperFailure.badRequest.code, HelperFailure.badRequest.message)
        }
        guard TokenAuth.matches(req.token, expected: token()) else {
            return fail(req.id, .badToken)
        }
        do {
            switch req.tool {
            case HelperTools.status:
                return .success(id: req.id, result: try toJSON(await status()))
            case HelperTools.inspect:
                let inner = req.args["tool"]?.stringValue ?? ""
                let args = req.args["args"] ?? .emptyObject
                return .success(
                    id: req.id, result: try toJSON(await backend.inspect(tool: inner, args: args)))
            case HelperTools.setStopped:
                let value = req.args["stopped"]?.boolValue ?? true
                await state.setStopped(value)
                return .success(id: req.id, result: .object(["stopped": .bool(value)]))
            case HelperTools.setBanner:
                guard let raw = req.args["state"]?.stringValue,
                    let phase = BannerState.Phase(rawValue: raw)
                else { return fail(req.id, HelperFailure(.invalidArgs, "bad banner state")) }
                let name = req.args["botName"]?.stringValue ?? ""
                await state.setBanner(BannerState(botName: name, phase: phase))
                return .success(id: req.id)
            case HelperTools.neverCapture:
                var list: [String]?
                if let items = req.args["bundleIds"]?.arrayValue {
                    list = items.compactMap(\.stringValue)
                }
                await state.setNeverCapture(list)
                return .success(id: req.id)
            default:
                return await runTool(req)
            }
        } catch let failure as HelperFailure {
            return fail(req.id, failure)
        } catch {
            return fail(req.id, HelperFailure(.invalidArgs, "bad result"))
        }
    }

    private func status() async -> HelperStatusDTO {
        var st = await backend.status()
        st.running = true
        st.stopped = await state.stopped
        st.takeover = await state.takeover.takenOver
        st.lastUserEventMs = await state.takeover.lastUserEventMs
        st.screenLocked = await state.screenLocked || st.screenLocked
        st.resumeRequested = await state.resumeRequested || st.resumeRequested
        st.stopRequested = await state.stopRequested || st.stopRequested
        return st
    }

    private func runTool(_ req: HelperRequest) async -> HelperResponse {
        guard HelperTools.all.contains(req.tool) else {
            return fail(req.id, HelperFailure(.invalidArgs, "unknown tool"))
        }
        if let refusal = await state.refusal(forTool: req.tool) {
            return fail(req.id, refusal)
        }
        let never = await state.neverCapture
        if req.tool == "ax_tree" || req.tool == "screenshot",
            let app = req.args["app"]?.stringValue, NeverCapture.contains(app, in: never)
        {
            return fail(req.id, .neverCaptured)
        }
        let tool = req.tool
        let context = ToolContext(neverCapture: never) { [state] in
            await state.refusal(forTool: tool)
        }
        let clock = ContinuousClock()
        let start = clock.now
        do {
            let out = try await backend.run(tool: req.tool, args: req.args, context: context)
            let elapsed = clock.now - start
            let ms = elapsed.components.seconds * 1000
                + elapsed.components.attoseconds / 1_000_000_000_000_000
            return HelperResponse(
                id: req.id, ok: true, result: out.result,
                screenshotJpegB64: out.screenshotJpegB64, thumbJpegB64: out.thumbJpegB64,
                durationMs: UInt64(max(0, ms)))
        } catch let failure as HelperFailure {
            return fail(req.id, failure)
        } catch {
            return fail(req.id, HelperFailure(.invalidArgs, "tool failed"))
        }
    }

    private func fail(_ id: String, _ failure: HelperFailure) -> HelperResponse {
        .failure(id: id, failure.code, failure.message)
    }

    private func toJSON<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    private func encode(_ response: HelperResponse) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(response), let text = String(data: data, encoding: .utf8)
        else {
            return #"{"id":"","ok":false,"error":{"code":"invalid_args","message":"bad reply"}}"#
        }
        return text
    }

    private struct IdOnly: Decodable { var id: String }
}
