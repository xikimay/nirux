import Foundation

extension NiruxCloud {
    /// The side that runs a task's agent in a terminal, as the task's
    /// journal sees it (nirux-cloud's specs/Answers.tla). It writes each
    /// wait of the agent, takes from the journal the answers that name the
    /// wait the agent is at, and closes a wait with what the agent really
    /// got: so an answer reaches the agent at most once, only at its wait,
    /// and the journal never says delivered for one that didn't.
    public struct Runner: Equatable, Sendable {
        public enum Reply: Equatable, Sendable {
            case text(String)
            case permission(allow: Bool)
        }

        /// An answer from a screen: its journal number and what to give the agent.
        public struct Answer: Equatable, Sendable {
            public let seq: Int
            public let reply: Reply

            public init(seq: Int, reply: Reply) {
                self.seq = seq
                self.reply = reply
            }
        }

        /// What the agent asks to do, at a wait for a permission.
        public struct Permission: Equatable, Sendable {
            public let tool: String
            public let summary: String

            public init(tool: String, summary: String) {
                self.tool = tool
                self.summary = summary
            }
        }

        public enum Event: Equatable, Sendable {
            /// The journal's next entry.
            case journal(Entry)
            /// The agent stopped for the user, at a stop Nirux names
            /// `wait`: the end of a turn, or `permission`.
            case asked(wait: String, permission: Permission?)
            /// Nirux gave the agent the answer numbered `seq`: typed it, or
            /// pressed its choice.
            case gave(seq: Int)
            /// The agent went on with `reply`; nil when Nirux can't tell
            /// what it got.
            case got(Reply?)
            /// The agent wrote `text` to the user.
            case said(String)
            case session(String)
            /// The agent's process ended.
            case stopped
        }

        /// The last journal entry read.
        public private(set) var seen = 0
        /// The wait the agent is at.
        public private(set) var wait: String?
        /// The answers read for that wait and not yet given, oldest first.
        public private(set) var answers: [Answer] = []
        /// The answer Nirux gave, until the agent goes on.
        public private(set) var given: Answer?
        private var asksPermission = false
        private var status: String?
        private var session: String?

        public init() {}

        /// The answer to give the agent now: one at a time.
        public var next: Answer? { given == nil ? answers.first : nil }

        /// A runner that starts on `journal`, and what it writes first: no
        /// wait of an earlier process stands, so each one left open closes
        /// unanswered.
        public static func resuming(_ journal: [Entry]) -> (runner: Runner, write: [EntryData]) {
            var runner = Runner()
            runner.seen = journal.last?.seq ?? 0
            runner.status = journal.compactMap { if case .status(let status) = $0.data { status } else { nil } }.last
            runner.session = journal.compactMap { if case .session(let id) = $0.data { id } else { nil } }.last
            return (runner, openWaits(journal).map { .waitClosed($0, by: nil) })
        }

        /// The runner after `event`, and the entries to write, in order.
        public func after(_ event: Event) -> (runner: Runner, write: [EntryData]) {
            var next = self
            switch event {
            case .journal(let entry):
                guard entry.seq == seen + 1 else { return (self, []) }
                next.seen = entry.seq
                if let reply = reply(in: entry.data) { next.answers.append(Answer(seq: entry.seq, reply: reply)) }
                return (next, [])
            case .asked(let asked, let permission):
                guard asked != wait else { return (self, []) }
                next.wait = asked
                next.asksPermission = permission != nil
                next.answers = []
                next.given = nil
                let opened: EntryData = permission.map { .permissionRequested(wait: asked, tool: $0.tool, summary: $0.summary) }
                    ?? .waitOpened(asked)
                return next.writing(closing(by: nil) + [opened], status: permission == nil ? "idle" : "needs-you")
            case .gave(let seq):
                guard let answer = self.next, answer.seq == seq else { return (self, []) }
                next.given = answer
                return (next, [])
            case .got(let reply):
                next.wait = nil
                next.answers = []
                next.given = nil
                let taken = given.flatMap { $0.reply == reply ? $0 : nil }
                let typedHere: [EntryData] = if case .text(let text) = reply, taken == nil {
                    [.message(from: .user, text: text, answers: nil)]
                } else {
                    []
                }
                return next.writing(typedHere + closing(by: taken?.seq), status: "working")
            case .said(let text):
                return (self, [.message(from: .agent, text: text, answers: nil)])
            case .session(let id):
                guard id != session else { return (self, []) }
                next.session = id
                return (next, [.session(id)])
            case .stopped:
                next.wait = nil
                next.answers = []
                next.given = nil
                return next.writing(closing(by: nil), status: "stopped")
            }
        }

        /// What `data` gives the agent, when it answers the wait the agent
        /// is at in the way that wait takes: words at a turn's end, yes or
        /// no at a permission.
        private func reply(in data: EntryData) -> Reply? {
            switch data {
            case .message(.user, let text, let answered?) where answered == wait && !asksPermission: .text(text)
            case .permissionAnswered(let answered, let allow) where answered == wait && asksPermission: .permission(allow: allow)
            default: nil
            }
        }

        private func closing(by seq: Int?) -> [EntryData] {
            wait.map { [.waitClosed($0, by: seq)] } ?? []
        }

        private func writing(_ entries: [EntryData], status next: String) -> (runner: Runner, write: [EntryData]) {
            guard next != status else { return (self, entries) }
            var changed = self
            changed.status = next
            return (changed, entries + [.status(next)])
        }
    }
}
