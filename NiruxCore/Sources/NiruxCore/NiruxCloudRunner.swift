import Foundation

extension NiruxCloud {
    /// The side that runs a task's agent in a terminal, as the task's
    /// journal sees it. Each wait goes through nirux-cloud's
    /// specs/Answers.tla on its own: the runner writes the waits the agent
    /// is at, takes from the journal the answers that name one of them, and
    /// closes a wait with what the agent got. So an answer reaches the
    /// agent at most once, only at its wait, and the journal says delivered
    /// only for the one it got.
    public struct Runner: Equatable, Sendable {
        public enum Reply: Equatable, Sendable {
            case text(String)
            case permission(allow: Bool)
        }

        /// What the agent asks to do, at a stop for a permission.
        public struct Permission: Equatable, Sendable {
            public let tool: String
            public let summary: String

            public init(tool: String, summary: String) {
                self.tool = tool
                self.summary = summary
            }
        }

        /// A place where the agent waits for the user and Nirux can answer
        /// for a screen: the end of a turn, or `permission`. `name` is
        /// Nirux's name for this stop and no other, the same after a
        /// restart: it names the stop's wait in the journal.
        public struct Stop: Equatable, Sendable {
            public let name: String
            public let permission: Permission?

            public init(name: String, permission: Permission? = nil) {
                self.name = name
                self.permission = permission
            }
        }

        /// An answer from a screen: its journal number, the stop it
        /// answers and what to give the agent there.
        public struct Answer: Equatable, Sendable {
            public let seq: Int
            public let stop: String
            public let reply: Reply

            public init(seq: Int, stop: String, reply: Reply) {
                self.seq = seq
                self.stop = stop
                self.reply = reply
            }
        }

        public enum Event: Equatable, Sendable {
            /// The journal's next entry.
            case journal(Entry)
            /// The agent waits at exactly these stops: it left every other,
            /// or Nirux can no longer answer there.
            case waits(at: [Stop])
            /// Nirux gives the agent the answer numbered `seq`: it types
            /// it at the agent's prompt, or passes its choice on, once what
            /// this writes is kept where a restart finds it. A restart
            /// then never gives an answer twice.
            case gives(seq: Int)
            case status(Status)
            /// The agent wrote `text` to the user.
            case said(String)
            case session(String)
        }

        private struct Wait: Equatable, Sendable {
            let name: String
            let asksPermission: Bool
            var answers: [Answer] = []

            /// With the answers `entries` hold for this wait: they name it
            /// and are what it takes, words at a turn's end, yes or no at
            /// a permission.
            func reading(_ entries: [Entry]) -> Wait {
                var read = self
                read.answers += entries.compactMap { entry in
                    switch entry.data {
                    case .message(.user, let text, name?) where !asksPermission:
                        Answer(seq: entry.seq, stop: name, reply: .text(text))
                    case .permissionAnswered(name, let allow) where asksPermission:
                        Answer(seq: entry.seq, stop: name, reply: .permission(allow: allow))
                    default: nil
                    }
                }
                return read
            }
        }

        /// The last journal entry read.
        public private(set) var seen = 0
        private var open: [Wait] = []
        /// A wait closes once, for good: a stop it named never opens another.
        private var closed: Set<String> = []
        private var status: String?
        private var session: String?

        public init() {}

        /// The waits the agent is at, oldest first.
        public var waits: [String] { open.map(\.name) }

        /// The answer to give the agent now: the oldest a screen sent to a
        /// wait the agent is at.
        public var next: Answer? { open.flatMap(\.answers).min { $0.seq < $1.seq } }

        /// A runner that starts on `journal`, whole, with the agent at
        /// `stops`: a wait the journal left open stays open when its stop
        /// is one of them, with the answers sent meanwhile, and closes
        /// otherwise.
        public static func resuming(_ journal: [Entry], at stops: [Stop]) -> (runner: Runner, write: [EntryData]) {
            var runner = Runner()
            runner.seen = journal.last?.seq ?? 0
            runner.status = journal.compactMap { if case .status(let status) = $0.data { status } else { nil } }.last
            runner.session = journal.compactMap { if case .session(let id) = $0.data { id } else { nil } }.last
            runner.closed = Set(journal.compactMap { if case .waitClosed(let wait, _) = $0.data { wait } else { nil } })
            runner.open = openWaits(journal).map { name in
                let asksPermission = journal.contains { if case .permissionRequested(name, _, _) = $0.data { true } else { false } }
                return Wait(name: name, asksPermission: asksPermission).reading(journal)
            }
            return runner.after(.waits(at: stops))
        }

        /// The runner after `event`, and the entries to write, in order.
        public func after(_ event: Event) -> (runner: Runner, write: [EntryData]) {
            var next = self
            switch event {
            case .journal(let entry):
                guard entry.seq == seen + 1 else { return (self, []) }
                next.seen = entry.seq
                next.open = open.map { $0.reading([entry]) }
                return (next, [])
            case .waits(let stops):
                let left = open.filter { wait in !stops.contains { $0.name == wait.name } }
                var known = closed.union(waits)
                let met = stops.filter { known.insert($0.name).inserted }
                next.open = open.filter { !left.contains($0) } + met.map { Wait(name: $0.name, asksPermission: $0.permission != nil) }
                next.closed.formUnion(left.map(\.name))
                return (next, left.map { .waitClosed($0.name, by: nil) } + met.map { stop in
                    stop.permission.map { .permissionRequested(wait: stop.name, tool: $0.tool, summary: $0.summary) }
                        ?? .waitOpened(stop.name)
                })
            case .gives(let seq):
                guard let wait = open.first(where: { $0.answers.contains { $0.seq == seq } }) else { return (self, []) }
                next.open.removeAll { $0.name == wait.name }
                next.closed.insert(wait.name)
                return (next, [.waitClosed(wait.name, by: seq)])
            case .status(let status):
                guard status.rawValue != self.status else { return (self, []) }
                next.status = status.rawValue
                return (next, [.status(status.rawValue)])
            case .said(let text):
                return (self, [.message(from: .agent, text: text, answers: nil)])
            case .session(let id):
                guard id != session else { return (self, []) }
                next.session = id
                return (next, [.session(id)])
            }
        }
    }
}
