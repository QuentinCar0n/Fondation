import Foundation

/// Text a person writes outside the composer: a comment on a changed file, a reply in a notification (#16).
@MainActor
extension FondationStoreViewModel {
    /// It waits on this device like a typed message, then leaves by itself. The chat keeps its own provider
    /// and permission mode. nil: no chat to write to, or nothing written.
    @discardableResult
    public func sendThroughOutbox(_ text: String, to chat: String? = nil, outbox: MessageOutbox = .shared) -> Task<Void, Never>? {
        guard let id = chat ?? selectedThreadId, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var m = OutboxMessage(threadId: id, text: text)
        m.environment = outboxEnvironment
        outbox.add(m, connected: isConnected)
        return Task { await outbox.run(id, host: self) }
    }
}

extension OutboxMessage {
    /// The files that leave with it, in one line: the name of one, or how many. nil without a file.
    public var filesLine: String? {
        guard let files = attachments, let first = files.first else { return nil }
        return files.count > 1 ? "\(files.count) files" : first.filename.isEmpty ? "1 file" : first.filename
    }
}

/// What a reply typed in a notification is, once the chat was read.
public enum NotificationReply: Equatable, Sendable {
    /// A message for the chat.
    case message
    /// The answer to its open question.
    case answer(requestId: String)
    /// A question waits and could not be read: the text goes back to the composer.
    case draft
    /// The question takes no free text (which saved password to use, #2): the text is kept nowhere, a
    /// password written there would stay on the device.
    case refused

    /// `page`: nil when the chat could not be read. `awaitsInput`: what the lists say of it.
    public static func of(page: TimelinePage?, awaitsInput: Bool) -> Self {
        guard let page else { return awaitsInput ? .draft : .message }
        let open = page.items.last { $0.kind.type == "user_input_request" && $0.kind.requestId != nil && $0.kind.answer == nil && $0.kind.answers == nil }
        guard let kind = open?.kind, let id = kind.requestId, (kind.questions ?? []).count <= 1, kind.multiSelect != true else { return .message }
        return kind.questions?.first?.allowsCustomAnswer == false ? .refused : .answer(requestId: id)
    }
}
