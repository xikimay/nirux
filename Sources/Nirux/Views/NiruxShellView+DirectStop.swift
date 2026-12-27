import Foundation
import NiruxCore

/// A Stop asked from a phone: one Esc, into the turn it names and no other.
extension NiruxShellView {
    typealias StopOutcome = (state: NiruxCloud.DirectInterrupt.State, reason: NiruxCloud.DirectReason?)

    /// How long what the agent wrote and its hooks may take to be read before the Esc.
    private static let stopPatience: TimeInterval = 1
    /// How long the agent may take to report the end of its turn.
    private static let turnEndPatience: TimeInterval = 4
    /// Codex starts on a message it held 4 ms after it stops (0.178).
    private static let codexResumeDelay: TimeInterval = 0.2

    /// Presses Esc in `turn` if it still runs, with no dialog for the Esc to
    /// answer, and reads from the agent itself what that did.
    func stopTurn(
        _ turn: PtySession.TurnMark, in task: WorkspaceState, journal: CloudJournal, binding: CloudJournal.Conversation
    ) async -> StopOutcome {
        let until = Date().addingTimeInterval(Self.stopPatience)
        var refusal: NiruxCloud.DirectReason?
        var unanswered = 0
        while directAllowed(task, journal: journal), unanswered < PtySession.readWrittenTries {
            let hooksRead = hooksReadBeforeTyping()
            let snapshot = readsProcesses()
            if let (column, pty, front) = directAgent(task, binding: binding, process: turn.process, snapshot: snapshot) {
                let isWhole = pty.readWritten()
                unanswered = isWhole == nil ? unanswered + 1 : 0
                // Nothing runs between this look and the Esc.
                if hooksRead, isWhole == true {
                    if pty.showsDialog(front) { return (.refused, .question) }
                    guard pty.stoppableTurn(of: front) == turn else { return (.refused, .turnOver) }
                    guard !sideEffects.sharesTerminalInput(snapshot, front.instance) else { return (.refused, nil) }
                    return await pressStop(column, pty, front, snapshot: snapshot, binding: binding)
                        ?? (.refused, away(turn.process, from: task, snapshot: readsProcesses()))
                }
                refusal = nil
            } else {
                refusal = away(turn.process, from: task, snapshot: snapshot)
            }
            guard Date() < until else { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return (.refused, refusal)
    }

    /// `.agentGone` unless `agent` is still in front: then its terminal was only busy.
    private func away(_ agent: ProcessInstance, from task: WorkspaceState, snapshot: ProcessSnapshot) -> NiruxCloud.DirectReason? {
        guard case .foreground(_, _, let front)? = cloudAgent(in: task, snapshot: snapshot), front.instance == agent else { return .agentGone }
        return nil
    }

    /// nil when the Esc didn't go in.
    private func pressStop(
        _ column: ColumnState, _ pty: PtySession, _ front: ForegroundProcess, snapshot: ProcessSnapshot, binding: CloudJournal.Conversation
    ) async -> StopOutcome? {
        let endedAt = pty.agentLastTurnEndedAt
        let sentAt = Date()
        let outcome: StopOutcome
        if front.interactiveAgent == .agy {
            guard let turn = pty.agyTurn, pty.pressEsc(keepingInFront: front.instance) else { return nil }
            let result = await agyStopped(pty, turn: turn)
            if result.state == .interrupted { turnInterrupted(in: column, at: sentAt) }
            return result
        } else if front.interactiveAgent == .codex {
            var reader = codexRollout(of: binding, heldBy: front.instance, in: snapshot).map { CodexTurnReader(path: $0, tailBytes: 1) }
            _ = reader?.readAppended()
            guard pty.pressEsc(keepingInFront: front.instance) else { return nil }
            guard let reader else { return (.uncertain, nil) }
            outcome = await codexStopped(reader)
            if outcome.state == .interrupted {
                pty.noteCodexStopped(goesOn: outcome.reason == .resumed)
                turnInterrupted(in: column, at: sentAt)
            }
        } else {
            let transcript = column.claudeTranscript.flatMap { $0.process == front.instance ? $0.follower.path : nil }
            let offset = transcript.map(TranscriptLastMessage.size(of:)) ?? 0
            let promptAt = pty.agentLastPromptAt
            guard pty.pressEsc(keepingInFront: front.instance) else { return nil }
            guard let transcript, let promptAt else { return (.uncertain, nil) }
            outcome = await claudeStopped(
                SentInterrupt(column: column, pty: pty, transcript: transcript, offset: offset, sentAt: sentAt, promptAt: promptAt)
            )
        }
        // Its end crossed the Esc, which then found an empty prompt.
        if outcome.state == .uncertain, pty.agentLastTurnEndedAt != endedAt { return (.refused, .turnOver) }
        return outcome
    }

    /// Esc ends a running turn with idle. A key after done also says idle,
    /// but the turn keeps its first end.
    private func agyStopped(_ pty: PtySession, turn: AgentStatusMachine.AgyTurn) async -> StopOutcome {
        let until = Date().addingTimeInterval(Self.turnEndPatience)
        while let current = pty.agyTurn, current.process == turn.process, current.startedAt == turn.startedAt {
            if let end = current.ended {
                return end == .idle ? (.interrupted, nil) : (.refused, .turnOver)
            }
            guard !pty.hasExited, Date() < until else { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return (.uncertain, nil)
    }

    private func claudeStopped(_ esc: SentInterrupt) async -> StopOutcome {
        let (progress, report) = AsyncStream.makeStream(of: InterruptProgress.self)
        followInterrupt(esc) { step, _ in report.yield(step) }
        for await step in progress {
            switch step {
            case .interrupted: return (.interrupted, nil)
            case .superseded: return (.interrupted, .resumed)
            case .promptGivenBack: return (.interrupted, .returned)
            case .notShownYet, .ignored, .columnClosed, .terminalRestarted: return (.uncertain, nil)
            }
        }
        return (.uncertain, nil)
    }

    private func codexStopped(_ reader: CodexTurnReader) async -> StopOutcome {
        var reader = reader
        var until = Date().addingTimeInterval(Self.turnEndPatience)
        var stopped = false
        while Date() < until {
            try? await Task.sleep(for: .milliseconds(50))
            _ = reader.readAppended(budget: Self.cloudStepBudget)
            if reader.parser.wasStopped == false { return (.refused, .turnOver) }
            if reader.parser.wasStopped == true, reader.parser.startedAgain { return (.interrupted, .resumed) }
            if reader.parser.wasStopped == true, !stopped {
                stopped = true
                until = Date().addingTimeInterval(Self.codexResumeDelay)
            }
        }
        return stopped ? (.interrupted, nil) : (.uncertain, nil)
    }
}
