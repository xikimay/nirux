import Foundation

/// What cut a turn Nirux may send on by itself.
enum TurnCut: Equatable, Sendable {
    case sleep, lostConnection, signOut

    /// What the row says of a turn sent on.
    var wentOnText: String {
        switch self {
        case .sleep: "went on after the Mac slept"
        case .lostConnection: "went on after a lost connection"
        case .signOut: "went on after you signed in"
        }
    }
}

/// A Claude turn that ended on an API error (StopFailure): the agent sits
/// at its prompt until someone sends it on.
struct AgentTurnFailure: Equatable, Sendable {
    /// What ended the turn (`rate_limit`, `overloaded`…).
    let kind: String?
    /// The error as the terminal showed it.
    let detail: String?
    /// Epoch seconds.
    let failedAt: TimeInterval
    /// The `claude` that reported it: Resume types into that process only.
    let emitter: ProcessInstance?
    /// See `AgentHookEvent.reachedUsageLimit`.
    var sessionID: String?
    var unverifiedCall = false
    var reachedUsageLimit = false
    /// See `AgentHookEvent.cutBySleep`.
    var cutBySleep = false
    /// See `AgentHookEvent.lostConnection`.
    var lostConnection = false
    /// When Nirux had sent the turn on after a lost connection.
    var sentOnAt: TimeInterval?
    /// Nirux found no network since, or one that didn't resolve Claude's API.
    var sawNetworkDown = false
    /// When Nirux heard that the user signed Claude in again since:
    /// `continue` gets past it.
    var signInHeardAt: TimeInterval?
    /// Nirux doesn't send it on by itself, whatever cut it.
    var leftToUser = false
    /// What last kept Nirux from sending it on by itself.
    var hold: CutTurnHold?
    /// When Resume last typed `continue` (epoch seconds), and the
    /// keystroke time that left: a later keystroke is the user's.
    var resumeSentAt: TimeInterval?
    var resumeKeystrokeAt: TimeInterval?

    /// Errors a `continue` can get past once the service answers again.
    /// The others need the user first (log in, billing, a model, a prompt
    /// too long), and some come with a menu of Claude's own — rate limits,
    /// login — that fires no hook and that Enter would answer.
    static let resumableKinds: Set<String> = ["overloaded", "server_error", "unknown", "max_output_tokens"]

    var isRateLimit: Bool { kind == "rate_limit" }

    var isResumable: Bool { kind.map(Self.resumableKinds.contains) ?? true }

    var isSignedOut: Bool { kind == "authentication_failed" }

    var cut: TurnCut? {
        if cutBySleep { return .sleep }
        if lostConnection { return .lostConnection }
        return signInHeardAt == nil ? nil : .signOut
    }

    /// Nirux may send it on once.
    var waitsToGoOn: Bool { cut != nil && !leftToUser && resumeSentAt == nil }

    /// Sent on, it lost its connection again with no outage Nirux saw nor
    /// sleep (`sleptAt`) in between: a VPN or a gateway may cut each reply.
    func isCutAgain(sleptAt: TimeInterval) -> Bool {
        lostConnection && !sawNetworkDown && sentOnAt.map { sleptAt < $0 } ?? false
    }

    /// What holds it, for its row.
    var holdText: String? { resumeSentAt == nil ? hold?.rowText : nil }

    var reason: AgentAttentionReason { .apiError(kind: kind, detail: detail) }
}

/// An agent process that exited in the middle of a turn, without ending
/// its session (a crash, a kill): recorded when the column's foreground
/// changes and the process is gone.
struct AgentMidTurnExit: Equatable, Sendable {
    let agent: CodingAgent
    /// Epoch seconds the exit was noticed.
    let exitedAt: TimeInterval
    /// Epoch seconds the agent was last seen in front, alive: keystrokes
    /// since may have reached the shell.
    let lastSeenAt: TimeInterval
    /// The conversation it ran, when its own hooks confirmed one: what
    /// Resume Session reopens (else Claude's picker).
    let sessionID: String?
    /// Its argv, for the launch flags a resume keeps.
    let arguments: [String]
    /// This very process fired hooks: it would have sent SessionEnd on a
    /// clean exit.
    let firedHooks: Bool
    /// The alert went out.
    var alerted = false
}

/// A turn that waits on the model past the silence threshold with no sign
/// of life, while its transcript ends waiting on Claude's reply: the
/// request may hang.
struct AgentSilence: Equatable, Sendable {
    /// When the silence began: on the awake clock (`ProcessInfo.systemUptime`,
    /// stopped while the Mac sleeps), what tells one silence from the next;
    /// and in epoch seconds, what the row and ⌘J say.
    let since: TimeInterval
    let startedAt: TimeInterval

    /// Over 800 transcripts, the longest wait on a reply that came was 14
    /// minutes of thinking: a turn reads as silent past 20 minutes at least.
    static let minimumThreshold: TimeInterval = 20 * 60

    /// The stuck-agent setting's dialog threshold, 20 minutes at least; the
    /// setting off leaves the floor.
    static func threshold(waitThreshold: TimeInterval?) -> TimeInterval {
        max(waitThreshold ?? 0, minimumThreshold)
    }
}

/// A Claude agent's last sign of life: a hook event, or its transcript
/// growing. Not terminal output: its spinner redraws while a request hangs.
struct AgentLifeSigns: Equatable, Sendable {
    /// On the awake clock (the threshold's) and in epoch seconds.
    private(set) var lastAt: TimeInterval?
    private(set) var lastWallAt: TimeInterval?
    private(set) var transcript: Transcript?

    struct Transcript: Equatable, Sendable {
        let path: String
        let size: Int64
        /// What its end waits on Claude for, once read at this size.
        var awaited: TranscriptLastMessage.AwaitedReply?
    }

    mutating func note(awake: TimeInterval, wall: TimeInterval) {
        lastAt = awake
        lastWallAt = wall
    }

    /// The transcript at `path` measures `size` now: a change since the
    /// last look at it is a sign. The first look only takes its measure.
    mutating func noteTranscript(path: String, size: Int64, awake: TimeInterval, wall: TimeInterval) {
        guard transcript?.path != path || transcript?.size != size else { return }
        if transcript?.path == path { note(awake: awake, wall: wall) }
        transcript = Transcript(path: path, size: size)
    }

    mutating func noteAwaited(_ awaited: TranscriptLastMessage.AwaitedReply) {
        transcript?.awaited = awaited
    }

    mutating func forgetTranscript() {
        transcript = nil
    }
}

/// An agent that won't go on by itself, beyond the ordinary attention
/// states. Unlike `.needsAttention`, it outlasts focusing the column and
/// activating the app: it ends only when the agent moves again.
enum AgentStuckState: Equatable, Sendable {
    /// A dialog has waited on the user longer than the threshold.
    case waiting(AgentAttentionReason, since: TimeInterval)
    case stoppedOnError(AgentTurnFailure)
    case exitedMidTurn(AgentMidTurnExit)
    /// A turn has waited on the model past the silence threshold, with no
    /// sign of life: the request may hang.
    case silent(AgentSilence)
}

/// What Interrupt would do in a turn gone silent.
enum SilentInterruptPlan: Equatable, Sendable {
    case refused(AgentInterruptRefusal)
    /// The transcript ends on a prompt typed at its box that Claude hasn't
    /// begun answering: the Esc gives it back, and Claude writes nothing.
    case givesBackPrompt
    /// The turn went past a tool result: Claude writes its interrupt.
    case stops

    var offersEsc: Bool {
        if case .refused = self { return false }
        return true
    }
}

/// What Interrupt did in a turn gone silent.
enum SilentInterrupt: Equatable, Sendable {
    /// Esc went: the prompt is back in the box, and the turn over.
    case promptGivenBack
    /// Esc went: the turn of `promptAt` is over once the transcript shows
    /// Claude's interrupt.
    case stopping(promptAt: TimeInterval)
    /// Not the silence the button showed: the agent moved on, or another
    /// silence began.
    case notSilent
    /// The process table couldn't be read.
    case noProcesses
    case refused(AgentInterruptRefusal)
}

/// Why Resume won't type `continue` into a column.
enum AgentResumeRefusal: Equatable, Sendable {
    /// No failed turn waits (the agent moved on, or never failed).
    case notStopped
    /// The foreground process is not the interactive `claude` whose turn
    /// failed.
    case notClaude
    /// Claude is not back at its prompt: a dialog may be open, or work
    /// goes on.
    case notAtPrompt
    /// The user typed at the prompt since the failed turn's prompt went
    /// in: `continue` would join their draft, and Enter would send it.
    case userTyped
    /// The error needs the user first (see `AgentTurnFailure.isResumable`).
    case needsFix
    /// `continue` went out moments ago.
    case alreadySent
}

/// Why Nirux doesn't send a cut turn on by itself now.
enum CutTurnHold: Equatable, Sendable {
    case screenOff
    /// Its task is being resumed, or moves to or from Nirux Cloud.
    case taskMoves
    /// Its task is archived or on Nirux Cloud.
    case taskStays
    /// Its space's "Resume work on relaunch" is off.
    case spaceStays
    /// Its task is over the week's, or the week's usage isn't read yet.
    case budget
    /// A kept agent's, as for its wakes.
    case dailyCap, mergeTrain
    /// Nirux Cloud hasn't said lately that the session is still this Mac's.
    case cloudSilent
    /// Another agent's message started it.
    case agentMessage
    /// Claude may still draw an offer.
    case justEnded
    /// The user pressed Esc in it.
    case interrupted
    /// Nirux sent the agent on once since the Mac last slept.
    case sentOnAlready
    /// See `AgentTurnFailure.isCutAgain`.
    case cutAgain
    case refused(AgentResumeRefusal)
    case dialog
    case offer
    case askingNetwork
    case noNetwork
    /// Connected, but Claude's API doesn't resolve: no Internet, or a proxy
    /// that resolves names itself.
    case unresolved
    case hooksUnread

    /// Nil: over within seconds, or said by the row's Resume (`refused`).
    var rowText: String? {
        switch self {
        case .noNetwork: "Goes on once the network is back"
        case .budget: "Waits for its budget"
        case .dailyCap: "Past its day’s wakes"
        case .mergeTrain: "Waits for the merge train"
        case .cloudSilent: "Waits for Nirux Cloud’s word"
        case .unresolved: "Goes on once api.anthropic.com resolves"
        case .taskStays: "Was archived or on Nirux Cloud"
        case .spaceStays: "“Resume work on relaunch” was off"
        case .agentMessage: "Another agent’s message started it"
        case .interrupted: "Esc was pressed in it"
        case .sentOnAlready, .cutAgain: "Went on once, then stopped again"
        case .dialog, .offer: "Claude asks something in its terminal"
        case .screenOff, .taskMoves, .justEnded, .refused, .askingNetwork, .hooksUnread: nil
        }
    }
}
