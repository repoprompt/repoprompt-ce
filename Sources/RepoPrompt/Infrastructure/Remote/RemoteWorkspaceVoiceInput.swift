import Foundation
import RepoPromptRemoteProtocol

/// Call-local projection only. Canonical writers still own requests and replies.
struct RemoteWorkspaceVoiceInput {
    struct Notice: Equatable {
        enum Content: Equatable {
            case question(RemoteQuestionnaire)
            case review
            case finalReview
        }

        struct Key: Hashable {
            let session: UUID
            let occurrence: UUID
            let isFinal: Bool
        }

        struct Binding: Equatable {
            let incarnation: UUID
            let restorationGeneration: UInt64
        }

        let key: Key
        let binding: Binding
        let content: Content
    }

    private(set) var roots: [UUID: Date] = [:]
    private var references: [Notice.Key: (notice: Notice, id: UUID)] = [:]
    private var answered: Set<Notice.Key> = []
    private var callerSpeaking = false
    private var assistantActive = false
    private var lastVoiceActivity: ContinuousClock.Instant?

    mutating func delegated(_ session: UUID, since: Date) {
        roots[session] = since
    }

    /// Discovery only; verify the canonical parent chain before use.
    func candidates(in sessions: [RemoteSessionSummary], workspaceID: UUID) -> Set<UUID> {
        var result = Set(roots.keys)
        var children: [UUID: [UUID]] = [:]
        for session in sessions where UUID(uuidString: session.workspaceID) == workspaceID {
            if let parent = session.parentSessionID, parent != session.sessionID {
                children[parent, default: []].append(session.sessionID)
            }
        }
        var queue = Array(result)
        while let id = queue.popLast() {
            for child in children[id, default: []] where result.insert(child).inserted {
                queue.append(child)
            }
        }
        return result
    }

    func unannounced(_ notices: [Notice]) -> [Notice] {
        notices.filter { references[$0.key]?.notice != $0 && !answered.contains($0.key) }
    }

    mutating func announce(_ notices: [Notice]) {
        for notice in unannounced(notices) {
            references[notice.key] = (notice, UUID())
        }
    }

    func reference(for notice: Notice) -> UUID? {
        guard !answered.contains(notice.key), let issued = references[notice.key], issued.notice == notice else { return nil }
        return issued.id
    }

    mutating func didAnswer(_ key: Notice.Key) {
        answered.insert(key)
    }

    func reply(
        reference: UUID, current: [Notice], workspaceID: UUID,
        answers: [String: RemoteQuestionAnswer]?
    ) throws -> (Notice, RemoteCommandRequest) {
        guard let notice = current.first(where: { self.reference(for: $0) == reference }) else {
            throw ReplyError.stale
        }
        switch notice.content {
        case .review, .finalReview:
            throw ReplyError.trustedReview
        case let .question(form):
            guard let answers, Set(answers.keys) == Set(form.questions.map(\.id)),
                  form.questions.allSatisfy({ question in answers[question.id].map(question.accepts) == true })
            else { throw ReplyError.invalidAnswer }
            return (notice, .init(
                operation: .respond,
                workspaceID: workspaceID.uuidString,
                sessionID: notice.key.session,
                interactionID: notice.key.occurrence,
                questionAnswers: answers
            ))
        }
    }

    enum ReplyError: LocalizedError {
        case stale, trustedReview, invalidAnswer

        var errorDescription: String? {
            switch self {
            case .stale: "That request is no longer current for this voice call."
            case .trustedReview: "Review this request in the trusted RepoPrompt UI."
            case .invalidAnswer: "The answer does not match the current request."
            }
        }
    }

    private var assistantRevision: UInt64 = 0

    enum VoiceEdge {
        case callerStarted, callerEnded, assistantStarted, assistantEnded
    }

    mutating func voice(_ edge: VoiceEdge, at now: ContinuousClock.Instant) {
        lastVoiceActivity = now
        switch edge {
        case .callerStarted: callerSpeaking = true
        case .callerEnded: callerSpeaking = false
        case .assistantStarted:
            assistantRevision &+= 1
            assistantActive = true
        case .assistantEnded:
            assistantRevision &+= 1
            assistantActive = false
        }
    }

    mutating func beginNotice(at now: ContinuousClock.Instant) -> UInt64 {
        voice(.assistantStarted, at: now)
        return assistantRevision
    }

    mutating func rejectNotice(_ revision: UInt64, at now: ContinuousClock.Instant) {
        guard assistantRevision == revision else { return }
        voice(.assistantEnded, at: now)
    }

    func pauseDeadline(ready: Bool, toolBusy: Bool) -> ContinuousClock.Instant? {
        guard ready, !toolBusy, !callerSpeaking, !assistantActive else { return nil }
        return lastVoiceActivity?.advanced(by: .milliseconds(650))
    }

    static func structured(
        _ interaction: RemoteInteractionSummary, session: UUID, binding: Notice.Binding
    ) -> Notice? {
        guard let id = UUID(uuidString: interaction.id) else { return nil }
        let key = Notice.Key(session: session, occurrence: id, isFinal: false)
        let content = ordinaryQuestionnaire(interaction).map(Notice.Content.question) ?? .review
        return Notice(key: key, binding: binding, content: content)
    }

    static func ordinaryQuestionnaire(_ interaction: RemoteInteractionSummary) -> RemoteQuestionnaire? {
        guard interaction.kind == .question, !interaction.requiresSecureEntry,
              interaction.responseUnavailableReason == nil, let form = interaction.questionnaire,
              !form.questions.isEmpty, !form.questions.contains(where: \.isSecret),
              let encoded = try? JSONEncoder().encode(form), encoded.count <= 8000
        else { return nil }
        return form
    }

    /// Accept only clearly addressed requests on the last line of the current completed turn.
    static func explicitFinalQuestion(_ text: String) -> String? {
        let lines = text.split(whereSeparator: \.isNewline)
        guard let last = lines.last else { return nil }
        let fences = lines.dropLast().filter {
            let trimmed = $0.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~")
        }
        guard fences.count.isMultiple(of: 2) else { return nil }
        let line = last.trimmingCharacters(in: .whitespaces)
        for prefix in ["Question for you:", "I need your input:", "Before I continue, I need your answer:"]
            where line.lowercased().hasPrefix(prefix.lowercased())
        {
            let question = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            if !question.isEmpty, question.hasSuffix("?"), question.utf8.count <= 600 { return question }
        }
        return nil
    }
}
