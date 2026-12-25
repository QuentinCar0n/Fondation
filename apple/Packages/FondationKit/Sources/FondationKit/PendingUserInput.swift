import Foundation

// Questions à plusieurs volets : modèles du fil et règles de
// réponse portées packages/client-runtime/src/state/pendingUserInput.ts. Le daemon revérifie
// les réponses (fondation_protocol::validate_user_input_answers) et répond 400 sinon.

/// Une question d'une demande.
public struct UserInputQuestionDTO: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let header: String
    public let question: String
    public let options: [UserInputOptionDTO]
    public let multiSelect: Bool
    public let minSelections: Int?
    public let allowCustomAnswer: Bool?
    public let initialAnswer: String?
    public let required: Bool?

    public init(id: String, header: String = "", question: String, options: [UserInputOptionDTO] = [],
                multiSelect: Bool = false, minSelections: Int? = nil, allowCustomAnswer: Bool? = nil,
                initialAnswer: String? = nil, required: Bool? = nil) {
        self.id = id; self.header = header; self.question = question; self.options = options
        self.multiSelect = multiSelect; self.minSelections = minSelections
        self.allowCustomAnswer = allowCustomAnswer; self.initialAnswer = initialAnswer; self.required = required
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        header = try c.decodeIfPresent(String.self, forKey: .header) ?? ""
        question = try c.decode(String.self, forKey: .question)
        options = try c.decodeIfPresent([UserInputOptionDTO].self, forKey: .options) ?? []
        multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
        minSelections = try c.decodeIfPresent(Int.self, forKey: .minSelections)
        allowCustomAnswer = try c.decodeIfPresent(Bool.self, forKey: .allowCustomAnswer)
        initialAnswer = try c.decodeIfPresent(String.self, forKey: .initialAnswer)
        required = try c.decodeIfPresent(Bool.self, forKey: .required)
    }

    enum CodingKeys: String, CodingKey {
        case id, header, question, options, required
        case multiSelect = "multi_select"
        case minSelections = "min_selections"
        case allowCustomAnswer = "allow_custom_answer"
        case initialAnswer = "initial_answer"
    }

    /// Un champ libre sous les options sauf `allowCustomAnswer == false`.
    public var allowsCustomAnswer: Bool { allowCustomAnswer != false }
}

/// Une option.
public struct UserInputOptionDTO: Codable, Sendable, Equatable, Hashable {
    public let label: String
    public let description: String?
    public let value: String?
    public let preview: String?

    public init(label: String, description: String? = nil, value: String? = nil, preview: String? = nil) {
        self.label = label; self.description = description; self.value = value; self.preview = preview
    }

    /// Valeur renvoyée : `value`, sinon le libellé sans espaces autour.
    public var answerValue: String { value ?? label.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Description affichée seulement quand elle diffère du libellé.
    public var shownDescription: String? {
        guard let description, !description.isEmpty, description != label else { return nil }
        return description
    }
}

/// Réponse à une question : un texte ou les options cochées.
public enum UserInputAnswerDTO: Codable, Sendable, Equatable, Hashable {
    case text(String)
    case choices([String])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { self = .text(s) } else { self = .choices(try c.decode([String].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .text(let s): try c.encode(s)
        case .choices(let v): try c.encode(v)
        }
    }

    /// Texte affiché dans l'historique : options jointes par ", ", "None selected" si rien n'est coché.
    public var display: String {
        switch self {
        case .text(let s): return s
        case .choices(let v): return v.isEmpty ? "None selected" : v.joined(separator: ", ")
        }
    }

    /// The same, with the words of the options: a value can be a number the person never saw.
    func display(_ options: [UserInputOptionDTO]) -> String {
        func words(_ value: String) -> String { options.first { $0.value == value }?.label ?? value }
        switch self {
        case .text(let s): return words(s)
        case .choices(let v): return v.isEmpty ? display : v.map(words).joined(separator: ", ")
        }
    }

    var jsonValue: Any {
        switch self {
        case .text(let s): return s
        case .choices(let v): return v
        }
    }
}

/// Brouillon d'une question.
public struct PendingUserInputDraft: Codable, Sendable, Equatable {
    public var selectedOptionValues: [String] = []
    public var customAnswer: String?
    public init(selectedOptionValues: [String] = [], customAnswer: String? = nil) {
        self.selectedOptionValues = selectedOptionValues
        self.customAnswer = customAnswer
    }
}

public enum PendingUserInput {
    private static func trimmed(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    /// Valeur d'option offerte, exacte ; une option sans `value` se retrouve par son libellé.
    private static func resolve(_ q: UserInputQuestionDTO, _ value: String) -> String? {
        if q.options.contains(where: { $0.value == value }) { return value }
        let label = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !label.isEmpty && q.options.contains(where: { $0.value == nil && $0.label.trimmingCharacters(in: .whitespacesAndNewlines) == label }) ? label : nil
    }

    /// Sélections du brouillon qui nomment une option offerte, sans doublon, dans l'ordre de sélection.
    public static func normalizedSelections(_ q: UserInputQuestionDTO, _ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.compactMap { resolve(q, $0) }.filter { seen.insert($0).inserted }
    }

    /// Réponse à envoyer pour une question, nil tant qu'elle n'est pas répondue.
    public static func answer(_ q: UserInputQuestionDTO, _ draft: PendingUserInputDraft?) -> UserInputAnswerDTO? {
        let selectionsRequired = q.multiSelect && q.required == true && q.minSelections != nil
        let custom: String? = !q.allowsCustomAnswer ? nil
            : (q.initialAnswer != nil ? draft?.customAnswer : trimmed(draft?.customAnswer))
        if let custom, !custom.isEmpty, !selectionsRequired { return .text(custom) }
        if q.required == false && q.options.isEmpty { return .text("") }
        let selected = normalizedSelections(q, draft?.selectedOptionValues ?? [])
        let fallback: UserInputAnswerDTO? = custom.map { .text($0) }
        if q.multiSelect {
            // Ne rien cocher répond "aucune" sauf si le fournisseur exige un choix.
            if selected.isEmpty {
                if selectionsRequired { return nil }
                return fallback ?? (q.required == true ? nil : .choices([]))
            }
            return selected.count >= (q.minSelections ?? 1) ? .choices(selected) : nil
        }
        if let first = selected.first { return .text(first) }
        return fallback
    }

    public static func isSelected(_ q: UserInputQuestionDTO, _ draft: PendingUserInputDraft?, _ value: String) -> Bool {
        if q.allowsCustomAnswer, trimmed(draft?.customAnswer) != nil { return false }
        guard let v = resolve(q, value) else { return false }
        return normalizedSelections(q, draft?.selectedOptionValues ?? []).contains(v)
    }

    /// Coche ou décoche une option ; une option inconnue rend le brouillon tel quel.
    public static func toggle(_ q: UserInputQuestionDTO, _ draft: PendingUserInputDraft?, _ value: String) -> PendingUserInputDraft {
        guard let v = resolve(q, value) else { return draft ?? PendingUserInputDraft() }
        guard q.multiSelect else { return PendingUserInputDraft(selectedOptionValues: [v], customAnswer: "") }
        let current = normalizedSelections(q, draft?.selectedOptionValues ?? [])
        let next = current.contains(v) ? current.filter { $0 != v } : current + [v]
        return PendingUserInputDraft(selectedOptionValues: next, customAnswer: "")
    }

    /// Texte libre saisi : il remplace les options cochées dès qu'il n'est pas vide.
    public static func setCustom(_ q: UserInputQuestionDTO, _ draft: PendingUserInputDraft?, _ text: String) -> PendingUserInputDraft {
        guard q.allowsCustomAnswer else { return draft ?? PendingUserInputDraft() }
        let keep = q.initialAnswer != nil || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? [] : normalizedSelections(q, draft?.selectedOptionValues ?? [])
        return PendingUserInputDraft(selectedOptionValues: keep, customAnswer: text)
    }

    /// Id of the one question made from a request without `questions`.
    static let plainId = "answer"

    /// A plain question (prompt and options) as a questionnaire of one question.
    public static func plainQuestion(prompt: String, options: [String], multiSelect: Bool) -> UserInputQuestionDTO {
        UserInputQuestionDTO(id: plainId, question: prompt, options: options.map { UserInputOptionDTO(label: $0, value: $0) },
                             multiSelect: multiSelect, required: true)
    }

    /// The text a plain question sends (`respond_user_input.answer`): the free text or the option, or
    /// the options checked, joined by ", " in the order they are offered.
    public static func plainAnswer(_ answers: [String: UserInputAnswerDTO], options: [String]) -> String? {
        switch answers[plainId] {
        case .text(let s): return s
        case .choices(let v): return v.isEmpty ? nil : options.filter(v.contains).joined(separator: ", ")
        case nil: return nil
        }
    }

    /// Réponses par question, nil tant qu'une question attend encore.
    public static func answers(_ questions: [UserInputQuestionDTO], _ drafts: [String: PendingUserInputDraft]) -> [String: UserInputAnswerDTO]? {
        var out: [String: UserInputAnswerDTO] = [:]
        for q in questions {
            guard let a = answer(q, drafts[q.id]) else {
                if q.required == false { continue }
                return nil
            }
            out[q.id] = a
        }
        return out
    }
}

public extension FondationStoreViewModel {
    /// Répond à une demande à plusieurs questions (`respond_user_input.answers`). Renvoie nil si le daemon
    /// a accepté, sinon son message (réponse incomplète, demande close, droit manquant).
    func respondUserInput(threadId: String, requestId: String, answers: [String: UserInputAnswerDTO]) async -> String? {
        await userInputDispatch([
            "type": "respond_user_input",
            "thread_id": threadId,
            "request_id": requestId,
            "answer": "",
            "answers": answers.mapValues(\.jsonValue)
        ], threadId: threadId)
    }

    /// "Dismiss without answering" d'une demande refusable (`dismiss_user_input`).
    func dismissUserInput(threadId: String, requestId: String) async -> String? {
        await userInputDispatch(["type": "dismiss_user_input", "thread_id": threadId, "request_id": requestId],
                                threadId: threadId)
    }

    private func userInputDispatch(_ command: [String: Any], threadId: String) async -> String? {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let envelope: [String: Any] = ["idempotency_key": "k_\(UUID().uuidString)", "command": command]
        req.httpBody = try? JSONSerialization.data(withJSONObject: envelope)
        guard let (data, resp) = try? await daemonData(for: req) else {
            return "The connection to the host was lost."
        }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            return String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "Could not submit answers."
        }
        await loadThread(threadId, includeDiff: false, select: false)
        return nil
    }
}
