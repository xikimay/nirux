import Foundation

extension NiruxCloud {
    struct TaskMetadata: Equatable, Sendable {
        private var role: Role?
        private var space: Space?

        init(in journal: [Entry] = []) {
            for entry in journal {
                switch entry.data {
                case .role(let value): role = value
                case .space(let value): space = value
                default: break
                }
            }
        }

        mutating func update(role: Role?) -> [EntryData] {
            guard role != self.role else { return [] }
            self.role = role
            return [.role(role)]
        }

        mutating func update(space: Space) -> [EntryData] {
            guard space != self.space else { return [] }
            self.space = space
            return [.space(space)]
        }
    }

    /// The side that runs a task's agent in a terminal, as the task's
    /// journal sees it. Each wait goes through nirux-cloud's
    /// specs/Answers.tla on its own: the runner writes the waits the agent
    /// is at, takes from the journal the answers that name one of them, and
    /// closes a wait with what the agent got. So an answer reaches the
    /// agent at most once, only at its wait, and the journal says delivered
    /// only for the one it got, but for a quit at the moments `gives` and
    /// `resuming` name.
    public struct Runner: Equatable, Sendable {
        public enum Reply: Equatable, Sendable {
            case text(String, images: [UUID] = [])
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
            /// The journal's next entry, as `journal(after: seen)` lists it.
            case journal(Entry)
            /// The agent waits at exactly these stops: it left every other,
            /// or Nirux can no longer answer there. It left a turn's end once
            /// a prompt went in, typed by Nirux too; after a restart, as its
            /// conversation says.
            case waits(at: [Stop])
            /// Nirux gives the agent the answer numbered `seq`, taken from
            /// `toGive`. Words: once the agent can take them, Nirux keeps
            /// what this writes where a restart finds it, then types them.
            /// Owed words write nothing. A choice: once it reached the agent.
            /// So a restart gives words again only if they were never typed,
            /// and a quit while a choice is on its way says it was not
            /// delivered.
            case gives(seq: Int)
            /// The agent never took the answer numbered `seq`, typed at its
            /// prompt: its wait closes undelivered, the agent still at that stop.
            case misses(seq: Int)
            /// Nirux can never type the answer numbered `seq`: the next one
            /// to its wait may be given. The journal says nothing until the
            /// wait closes (not delivered). Words a restart owes were given
            /// once: they are never skipped.
            case skips(seq: Int)
            case status(Status)
            /// The agent wrote `text` to the user.
            case said(String)
            case session(String)
            case role(Role?)
            case space(Space)
            case speaks(Int)
            /// The agent did `steps`, in order.
            case did([Step])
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
                    case .message(.user, let text, name?, let images) where !asksPermission:
                        Answer(seq: entry.seq, stop: name, reply: .text(text, images: images))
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
        /// Words kept but never typed, at a turn's end a restart found the
        /// agent still at (`resuming`).
        private var owed: [Answer] = []
        /// The first entry that answers each stop the agent is still at, given or not.
        private var answered: [String: Int] = [:]
        private var status: String?
        private var metadata = TaskMetadata()
        private var session: String?
        private var announced: Int?

        public init() {}

        /// The waits the agent is at, oldest first.
        public var waits: [String] { open.map(\.name) }

        /// The answers to give the agent now, oldest first: what it is owed,
        /// and the oldest a screen sent to each wait it is at. Each goes in
        /// only at its stop, once the agent can take it there.
        public var toGive: [Answer] { (owed + open.compactMap(\.answers.first)).sorted { $0.seq < $1.seq } }

        /// The last journal entry the agent's conversation can hold: an answer to a stop it is still at, typed but unsent too, isn't there.
        public var given: Int { answered.values.min().map { $0 - 1 } ?? seen }

        private static func stop(answeredBy entry: Entry) -> String? {
            switch entry.data {
            case .message(.user, _, let stop, _): stop
            case .permissionAnswered(let stop, _): stop
            default: nil
            }
        }

        /// A runner that starts on `journal`, whole, with the agent at
        /// `stops`: a wait the journal left open stays open when its stop
        /// is one of them, with the answers sent meanwhile, and closes
        /// otherwise. A turn's end whose wait the journal closed with an
        /// answer is owed those words: the agent would have left it otherwise.
        /// Give them before anyone can type there: if the agent leaves that
        /// turn's end first, or never comes back to it, the journal keeps
        /// saying they were delivered.
        /// `journal` is read once every entry Nirux kept is written; the
        /// caller then says how the agent stands (`status`).
        public static func resuming(_ journal: [Entry], at stops: [Stop]) -> (runner: Runner, write: [EntryData]) {
            var runner = Runner()
            runner.seen = journal.last?.seq ?? 0
            runner.status = journal.compactMap { if case .status(let status) = $0.data { status } else { nil } }.last
            runner.session = journal.compactMap { if case .session(let id) = $0.data { id } else { nil } }.last
            runner.metadata = TaskMetadata(in: journal)
            runner.closed = Set(journal.compactMap { if case .waitClosed(let wait, _) = $0.data { wait } else { nil } })
            runner.open = openWaits(journal).map { name in
                let asksPermission = journal.contains { if case .permissionRequested(name, _, _) = $0.data { true } else { false } }
                return Wait(name: name, asksPermission: asksPermission).reading(journal)
            }
            let bySeq = Dictionary(journal.map { ($0.seq, $0) }) { first, _ in first }
            runner.owed = journal.flatMap { entry -> [Answer] in
                guard case .waitClosed(let name, let by?) = entry.data else { return [] }
                return Wait(name: name, asksPermission: false).reading(bySeq[by].map { [$0] } ?? []).answers
            }
            runner.answered = Dictionary(journal.compactMap { entry in stop(answeredBy: entry).map { ($0, entry.seq) } }) { first, _ in first }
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
                if let stop = Self.stop(answeredBy: entry), waits.contains(stop), answered[stop] == nil { next.answered[stop] = entry.seq }
                return (next, [])
            case .waits(let stops):
                let left = open.filter { wait in !stops.contains { $0.name == wait.name } }
                var known = closed.union(waits)
                let met = stops.filter { known.insert($0.name).inserted }
                next.open = open.filter { !left.contains($0) } + met.map { Wait(name: $0.name, asksPermission: $0.permission != nil) }
                next.closed.formUnion(left.map(\.name))
                next.owed = owed.filter { answer in stops.contains { $0.name == answer.stop } }
                next.answered = answered.filter { answer in stops.contains { $0.name == answer.key } }
                return (next, left.map { .waitClosed($0.name, by: nil) } + met.map { stop in
                    stop.permission.map { .permissionRequested(wait: stop.name, tool: $0.tool, summary: $0.summary) }
                        ?? .waitOpened(stop.name)
                })
            case .gives(let seq), .misses(let seq):
                next.owed = owed.filter { $0.seq != seq }
                guard let wait = open.first(where: { $0.answers.contains { $0.seq == seq } }) else { return (next, []) }
                next.open.removeAll { $0.name == wait.name }
                next.closed.insert(wait.name)
                return (next, [.waitClosed(wait.name, by: event == .gives(seq: seq) ? seq : nil)])
            case .skips(let seq):
                next.open = open.map { wait in
                    var wait = wait
                    wait.answers.removeAll { $0.seq == seq }
                    return wait
                }
                return (next, [])
            case .status(let status):
                guard status.rawValue != self.status else { return (self, []) }
                next.status = status.rawValue
                return (next, [.status(status.rawValue)])
            case .said(let text):
                return (self, [.message(from: .agent, text: text, answers: nil)])
            case .did(let steps):
                return (self, steps.isEmpty ? [] : [.steps(steps, skipped: 0)])
            case .role(let role):
                let write = next.metadata.update(role: role)
                return (next, write)
            case .session(let id):
                guard id != session else { return (self, []) }
                next.session = id
                return (next, [.session(id)])
            case .speaks(let version):
                guard version != announced else { return (self, []) }
                next.announced = version
                return (next, [.speaks(.mac, version: version)])
            case .space(let space):
                let write = next.metadata.update(space: space)
                return (next, write)
            }
        }
    }
}
