import Foundation

/// What a column row shows of a stuck agent (see `AgentStuckState`), at
/// display granularity.
enum SidebarStuckState: Hashable {
    /// A dialog waiting past the threshold, and for how long ("2h05m").
    case waiting(AgentAttentionReason, duration: String)
    /// The turn failed on an API error. `failedAt` tells the failure a
    /// Resume click was aimed at from any later one.
    case stoppedOnError(kind: String?, detail: String?, failedAt: TimeInterval, resume: Resume)
    case exitedMidTurn(agent: CodingAgent)
    /// Its launch ran as its shell's command, and the shell went on to its
    /// own prompt without the agent (`ShellLaunch.didNotStart`).
    case didNotStart(agent: CodingAgent)
    /// Its launch is still in its shell's startup files past
    /// `ShellLaunch.startupDeadline`: a question there, a passphrase.
    case waitsOnStartup(agent: CodingAgent)
    /// A turn waits on the model with no sign of life, for how long, since
    /// when (`AgentSilence.since`: what Interrupt aims at), and whether
    /// Interrupt may press Esc there.
    case silent(duration: String, since: TimeInterval, interruptible: Bool)

    enum Resume: Hashable {
        /// The button: `continue` can go out.
        case offered
        /// `continue` went out; the next turn has not started yet.
        case sending
        /// The user typed at its prompt since the turn began: their draft,
        /// their Enter.
        case userTyped
        /// The error needs the user first (log in, billing, a limit…).
        case needsFix
        /// Claude is not at its prompt (or not in front).
        case unavailable
        /// A launcher is in front of it: Nirux types nothing there.
        case underLauncher

        init(_ refusal: AgentResumeRefusal?) {
            switch refusal {
            case nil: self = .offered
            case .alreadySent?: self = .sending
            case .userTyped?: self = .userTyped
            case .needsFix?: self = .needsFix
            case .notStopped?, .notClaude?, .notAtPrompt?: self = .unavailable
            }
        }

        /// Where Resume stands, when it isn't the button.
        var status: String? {
            switch self {
            case .offered: return nil
            case .sending: return "Resuming…"
            case .userTyped: return "Typed in its prompt: go on from the terminal"
            case .needsFix: return "Needs a fix in the terminal first"
            case .unavailable: return "Resume once claude is back at its prompt"
            case .underLauncher: return "Under a launcher: go on from the terminal"
            }
        }
    }

    /// The name the row shows: the agent that died, not the shell that
    /// took its place in front.
    var agentName: String? {
        switch self {
        case .exitedMidTurn(let agent), .didNotStart(let agent), .waitsOnStartup(let agent): return agent.rawValue
        default: return nil
        }
    }

    var tooltip: String {
        switch self {
        case .waiting(let reason, let duration):
            let detail = reason.detailLine.flatMap { AgentText.clean($0, maxLength: 300) }
            return (["\(reason.headline) — waiting \(duration)", detail].compactMap { $0 }).joined(separator: " — ")
        case .stoppedOnError(let kind, let detail, _, _):
            let error = AgentAttentionReason.apiError(kind: kind, detail: detail).detailLine
            return ["Stopped on an API error", error].compactMap { $0 }.joined(separator: " — ")
        case .exitedMidTurn(let agent):
            return "\(agent.rawValue) exited in the middle of a turn, without ending its session"
        case .didNotStart(let agent):
            return "\(agent.rawValue) didn't start: its terminal says why. Start again runs its launch once more"
        case .waitsOnStartup(let agent):
            return "\(agent.rawValue) starts once your shell's startup files are done: they wait in its terminal"
        case .silent(let duration, _, _):
            return "Claude has been silent for \(duration). \(AgentAttentionReason.silentAdvice)"
        }
    }

    /// Red when something broke, amber while a dialog waits.
    var isFailure: Bool {
        switch self {
        case .waiting, .waitsOnStartup: false
        default: true
        }
    }
}
