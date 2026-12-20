import AppKit
import NiruxCore

extension Notification.Name {
    static let liveScreenAvailabilityDidChange = Notification.Name("Nirux.liveScreenAvailabilityDidChange")
}

@MainActor
final class CloudLiveScreens {
    struct Consent: Codable, Equatable {
        let server: URL
        let installation: UUID
    }

    var installation: Consent?
    var suspended = false
    var revoked = false
    var generation = UUID()

    var sessionAvailable: () -> Bool = {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session[kCGSessionOnConsoleKey as String] as? Bool == true
            && session["CGSSessionScreenIsLocked"] as? Bool != true && CGDisplayIsAsleep(CGMainDisplayID()) == 0
    }

    var setting: Bool? {
        guard let installation, let settings = Persistence.load()?.settings,
              settings.cloudServer == installation.server.absoluteString else { return nil }
        return !revoked && settings.liveScreenConsent == installation
    }
}

/// One authenticated watch, within one durable output interval.
@MainActor
final class LiveScreenReader {
    struct Terminal: Equatable {
        let generation, surfaceGeneration: UUID
        let space: String
        let line: UUID
        let agent: NiruxCloud.Agent
        let turn: PtySession.TurnMark
        let binding: CloudJournal.Conversation
        let input: TimeInterval
        let changes: Int
        let surface: TerminalScreenText.ActiveSurface
    }

    private let capture: (PtySession, TerminalScreenText.ActiveSurface) -> String?
    private weak var session: PtySession?
    private var terminal: Terminal?
    private var revision: UInt64?
    private var previous: LiveScreenText?

    private var withheld = false

    init(capture: @escaping (PtySession, TerminalScreenText.ActiveSurface) -> String? = {
        TerminalScreenText.strictActiveScreen($0.terminalSession, on: $1)
    }) {
        self.capture = capture
    }

    func reset() {
        session = nil
        terminal = nil
        revision = nil
        previous = nil
    }

    func read(_ pty: PtySession, terminal current: Terminal, stillCurrent: () -> Bool) -> String? {
        guard !withheld else { return nil }
        if let terminal, terminal != current || session !== pty {
            reset()
            return nil
        }
        let next = pty.screenRevision
        if next != revision {
            let session = pty.terminalSession
            guard session.pendingOutputByteCount == 0,
                  let screen = capture(pty, current.surface),
                  let frame = LiveScreenText(screen, agent: current.agent, after: previous, onSecret: { withheld = true }),
                  stillCurrent() else {
                reset()
                return nil
            }
            self.session = pty
            terminal = current
            previous = frame
            revision = next
        }
        guard let text = previous?.text, !text.isEmpty, text.utf8.count <= 16_376 else { return nil }
        return text
    }
}
