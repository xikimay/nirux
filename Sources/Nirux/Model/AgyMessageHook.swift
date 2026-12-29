import Foundation
import NiruxCore

/// A phone's message for an Antigravity at work. Nothing is typed in the
/// middle of its turn, where Enter can approve a dialog before anything tells
/// of it: the message waits in a mailbox, and agy's own PreInvocation hook
/// takes it before the next model call.
enum AgyMessageHook {
    static let folderName = "phone-mailbox"

    static func mailbox(stateDirectory: URL = Persistence.stateDirectory) -> MissionMailbox {
        MissionMailbox(root: stateDirectory.appendingPathComponent(folderName, isDirectory: true))
    }

    /// One conversation in one process: neither a subagent nor the same
    /// conversation resumed later takes its message.
    static func address(_ conversation: String, in agy: ProcessInstance) -> String { "\(conversation).\(agy.pid)" }

    /// What the hook of `payload` prints: `bricks`, its answer so far, then
    /// the messages waiting for that conversation of `agy`.
    static func output(
        payload: [String: Any], from agy: ProcessInstance?, after bricks: Data?, now: TimeInterval, mailbox: MissionMailbox = mailbox()
    ) -> Data? {
        guard payload["hookEventName"] as? String == "PreInvocation", let conversation = payload["conversationId"] as? String, let agy
        else { return bricks }
        let messages = mailbox.claim(address(conversation, in: agy), at: now)
        guard !messages.isEmpty else { return bricks }
        return adding(messages.map { ["userMessage": $0.text] }, to: bricks)
    }

    /// A hook's `answer` so far, with `steps` after its own.
    static func adding(_ steps: [[String: Any]], to answer: Data?) -> Data? {
        let before = answer.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        return try? JSONSerialization.data(withJSONObject: ["injectSteps": (before?["injectSteps"] as? [Any] ?? []) + steps])
    }

    /// Done with the message `id`: true when its hook hadn't taken it, and
    /// no longer can.
    static func takeBack(_ id: String, from address: String, mailbox: MissionMailbox = mailbox()) -> Bool {
        let isBack = (try? mailbox.retract(id, from: address)) == .retracted
        if isBack { try? mailbox.markTyped(id, in: address) }
        for claim in mailbox.claims() where claim.letter.id == id { try? mailbox.forget(claim) }
        return isBack
    }

    /// At launch: the agents those messages were for went with the last run.
    static func clear() {
        try? FileManager.default.removeItem(at: mailbox().root)
    }
}

/// Whether an Antigravity conversation took in `text`, given by a hook.
struct AgyPromptParser: TranscriptLineParser {
    var text = ""
    private(set) var isRead = false

    mutating func consume(line: Data) {
        guard !isRead, let step = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              step["type"] as? String == "USER_INPUT", step["source"] as? String == "SYSTEM_SDK" else { return }
        isRead = (step["content"] as? String)?.hasPrefix("<USER_REQUEST>\n\(text)\n</USER_REQUEST>") == true
    }
}

typealias AgyPromptReader = TranscriptLineReader<AgyPromptParser>
