import Observation
import SwiftUI

// The words of a sound or a video (#29), only when the person asks. The daemon listens to the file and
// keeps the text. Contract: docs/specs/2026-12-23-artifacts-and-media.md.

struct MediaTranscriptDTO: Decodable, Sendable {
    struct Segment: Decodable, Hashable, Sendable {
        let startMs: Int
        let text: String

        enum CodingKeys: String, CodingKey { case text, startMs = "start_ms" }
        var start: Double { Double(startMs) / 1_000 }
    }

    let state: String
    var progress: Double?
    var segments: [Segment]?
    var error: String?
}

@MainActor @Observable
final class MediaTranscript {
    enum State: Equatable {
        /// 0 to 1.
        case working(Double)
        case ready([MediaTranscriptDTO.Segment])
        case failed(String)
    }

    private(set) var state = State.working(0)
    @ObservationIgnored private let url: URL
    @ObservationIgnored private let send: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    @ObservationIgnored private let pause: Duration

    init(_ ref: MediaFileRef, pause: Duration = .seconds(1),
         send: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await DaemonClient.shared.data(for: $0) }) {
        url = ref.baseURL.appending(path: "api/media/transcripts/\(ref.hash)")
        self.pause = pause
        self.send = send
    }

    /// Reads the text, asks for it when nobody did, and follows the work. `again`: the last one failed.
    func load(again: Bool = false) async {
        state = .working(0)
        do {
            var answer = try await ask(again ? "POST" : "GET")
            if answer.state == "none" { answer = try await ask("POST") }
            while answer.state == "working" || answer.state == "none" {
                state = .working(min(max(answer.progress ?? 0, 0), 1))
                try await Task.sleep(for: pause)
                answer = try await ask("GET")
            }
            state = answer.state == "ready" ? .ready(answer.segments ?? []) : .failed(answer.error ?? "The transcript could not be made.")
        } catch {
            if !Task.isCancelled { state = .failed(MediaFileError.of(error).message) }
        }
    }

    private func ask(_ method: String) async throws -> MediaTranscriptDTO {
        var tries = 0
        while true {
            var request = URLRequest(url: url)
            request.httpMethod = method
            do {
                let (data, response) = try await send(request)
                let status = DaemonClient.status(response)
                if (200..<300).contains(status), let answer = try? JSONDecoder().decode(MediaTranscriptDTO.self, from: data) { return answer }
                guard status == 0 || status >= 500 else { throw MediaFileError.refused(DaemonClient.errorText(data) ?? "The host refused this file.") }
                throw MediaFileError.offline
            } catch let error as MediaFileError where error != .offline {
                throw error
            } catch {
                // The work goes on without the app: a lost second is no reason to stop.
                guard tries < 3 else { throw MediaFileError.offline }
                tries += 1
                try await Task.sleep(for: pause * tries)
            }
        }
    }

    /// One paragraph for each part, for the clipboard.
    static func text(_ segments: [MediaTranscriptDTO.Segment]) -> String { segments.map(\.text).joined(separator: "\n\n") }
}

/// Shows the words over the conversation: a sheet on iPhone and iPad, a popover on the Mac.
struct MediaTranscriptPresenter: ViewModifier {
    let file: MediaFile
    @Binding var reading: Bool
    let play: (Double) -> Void

    func body(content: Content) -> some View {
        #if os(iOS)
        content.sheet(isPresented: $reading) {
            if case .daemon(let ref) = file.place {
                MediaTranscriptView(file: file, model: MediaTranscript(ref), play: play) { reading = false }
                    .presentationDetents([.medium, .large])
            }
        }
        #else
        content.popover(isPresented: $reading, arrowEdge: .trailing) {
            if case .daemon(let ref) = file.place {
                MediaTranscriptView(file: file, model: MediaTranscript(ref), play: play) { reading = false }
                    .frame(width: 400, height: 440)
            }
        }
        #endif
    }
}

struct MediaTranscriptView: View {
    let file: MediaFile
    @State var model: MediaTranscript
    /// Plays the file from a time.
    let play: (Double) -> Void
    let close: () -> Void
    @State private var attempt = 0
    @State private var copied = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    private var segments: [MediaTranscriptDTO.Segment] { if case .ready(let all) = model.state { all } else { [] } }

    var body: some View {
        framed
            .task(id: attempt) { await model.load(again: attempt > 0) }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("fd.media.transcript")
    }

    #if os(iOS)
    private var framed: some View {
        NavigationStack {
            content
                .navigationTitle("Transcript")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: close) { Image(systemName: "xmark") }.accessibilityLabel("Close")
                    }
                    ToolbarItem(placement: .primaryAction) { copyButton }
                }
        }
        .presentationBackground(FStyle.canvas(scheme)) // opaque: its words lie over the film of the chat
    }
    #else
    private var framed: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Transcript").textFont(15, weight: .semibold).accessibilityAddTraits(.isHeader)
                Spacer()
                copyButton.buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            Divider()
            content
        }
        .background(FStyle.canvas(scheme))
    }
    #endif

    private var copyButton: some View {
        Button(action: copy) { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
            .accessibilityLabel(copied ? "Copied" : "Copy transcript")
            .disabled(segments.isEmpty)
    }

    @ViewBuilder private var content: some View {
        let working = if case .working = model.state { true } else { false }
        MediaWait(waiting: working) { waiting in
            Group {
                if waiting || working {
                    wait.opacity(waiting ? 1 : 0)
                } else if case .failed(let why) = model.state {
                    MediaNote(text: why, what: "transcript") { attempt += 1 }
                } else if segments.isEmpty {
                    Text("No words were heard").textFont(17).foregroundStyle(DataSurface.secondary(scheme))
                } else {
                    words
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var wait: some View {
        let part = if case .working(let part) = model.state { part } else { 1.0 }
        return ProgressView(value: part) { Text("Transcribing") } currentValueLabel: { Text(part, format: .percent.precision(.fractionLength(0))) }
            .monospacedDigit()
            .padding(.horizontal, 32)
    }

    private var words: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    Button { play(segment.start) } label: { row(segment) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(segment.text)
                        .accessibilityValue(MediaTime.spoken(segment.start))
                        .accessibilityHint("Plays from here")
                }
            }
            .padding(.vertical, 8)
        }
    }

    private func row(_ segment: MediaTranscriptDTO.Segment) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        return layout {
            ZStack(alignment: .trailing) {
                Text(MediaTime.text(segments.last?.start ?? 0)).hidden()
                Text(MediaTime.text(segment.start))
            }
            .monospacedDigit()
            .foregroundStyle(FStyle.hex(ArtifactTokens.linkHex(scheme)))
            Text(segment.text).foregroundStyle(DataSurface.primary(scheme)).frame(maxWidth: .infinity, alignment: .leading)
        }
        .textFont(17)
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private func copy() {
        MediaExport.copy(MediaTranscript.text(segments))
        #if os(iOS)
        Haptics.success()
        #endif
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }
}
