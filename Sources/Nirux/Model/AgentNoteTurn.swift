import Foundation

enum AgentNoteTurn {
    enum Delivery {
        case typed(ProcessInstance, inputAt: TimeInterval)
        case launch
    }

    case expected(digest: String, context: AgentNoteSource.Context, at: TimeInterval, delivery: Delivery)
    case running(sessionID: String, context: AgentNoteSource.Context, at: TimeInterval, inputAt: TimeInterval)

    init(_ prompt: String, context: AgentNoteSource.Context, at time: TimeInterval, delivery: Delivery) {
        self = .expected(digest: CodexLaunch.promptDigest(prompt), context: context, at: time, delivery: delivery)
    }

    func after(_ event: AgentHookEvent, process: ProcessInstance, inputAt: TimeInterval) -> Self? {
        guard event.agentID == nil else { return self }
        switch self {
        case .running(_, _, let start, _):
            let ends = [.userPromptSubmit, .sessionStart, .sessionEnd, .stop, .stopFailure].contains(event.name)
            return ends && event.timestamp >= start ? nil : self
        case let .expected(digest, context, sentAt, delivery):
            guard event.name == .userPromptSubmit, event.timestamp >= sentAt else { return self }
            switch delivery {
            case .typed(let sender, let lastInput):
                guard process == sender, inputAt == lastInput else { return nil }
            case .launch:
                guard process.startedAt >= sentAt else { return self }
            }
            guard event.notePromptDigest == digest, let sessionID = event.sessionID else { return nil }
            return .running(sessionID: sessionID, context: context, at: event.timestamp, inputAt: inputAt)
        }
    }

    func context(for sessionID: String, at time: TimeInterval, inputAt: TimeInterval) -> AgentNoteSource.Context? {
        guard case let .running(session, context, start, lastInput) = self,
              session == sessionID, start <= time, lastInput == inputAt else { return nil }
        return context
    }
}
