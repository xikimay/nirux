import Foundation

/// The session being asked of a Mac from this iPhone.
public struct PhoneStart: Codable, Equatable, Sendable {
    public static let maxLength = 8_000

    public struct Destination: Codable, Hashable, Sendable {
        public var source: String
        public var space: String
        public var place: String?
        public var agent: NiruxCloud.Agent
        /// Nil: the Mac `source` names.
        public var machine: String?

        public init(source: String, space: String, place: String?, agent: NiruxCloud.Agent, machine: String? = nil) {
            self.source = source
            self.space = space
            self.place = place
            self.agent = agent
            self.machine = machine
        }

        public func with<Value>(_ field: WritableKeyPath<Self, Value>, _ value: Value) -> Self {
            var changed = self
            changed[keyPath: field] = value
            return changed
        }
    }

    public var text = ""
    public var destination: Destination?
    /// Saved before it goes.
    public private(set) var request: NiruxCloud.StartRequest?
    public private(set) var receipt: NiruxCloud.StartReceipt?
    /// The last receipt the user has read.
    public private(set) var seen: NiruxCloud.StartReceipt?

    public init() {}

    /// Whether a session may still come of `request`: until then it only goes again as it is.
    public var isOut: Bool {
        guard request != nil else { return false }
        return switch receipt?.state {
        case .refused, .cancelled, .expired: false
        case nil, .queued, .claimed, .started, .uncertain: true
        }
    }

    /// Nothing more can be asked of the server about it.
    public var canClose: Bool { receipt?.state == .started || receipt?.state == .uncertain }

    public var failedUnseen: Bool { (receipt?.state == .refused || receipt?.state == .expired) && receipt != seen }

    public mutating func see() { seen = receipt }

    public var words: String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { "\n\r\t".unicodeScalars.contains($0) || $0.properties.generalCategory != .control }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isTooLong: Bool { words.unicodeScalars.count > Self.maxLength }

    /// Makes the request to save, then send.
    public mutating func ask(id: UUID) -> Bool {
        guard !isOut, let destination, !words.isEmpty, !isTooLong else { return false }
        request = .init(
            id: id, source: destination.source, space: destination.space, place: destination.place, agent: destination.agent,
            machine: destination.machine, text: words
        )
        receipt = nil
        return true
    }

    /// An answer read late never takes back a later one.
    public mutating func hear(_ heard: NiruxCloud.StartReceipt) {
        guard heard.id == request?.id, receipt.map({ Self.rank($0) <= Self.rank(heard) }) ?? true else { return }
        receipt = heard
    }

    /// The server no longer lists a request it had answered about: no one can say what came of it.
    public mutating func lose() {
        guard let receipt else { return }
        hear(.init(id: receipt.id, state: .uncertain))
    }

    private static func rank(_ receipt: NiruxCloud.StartReceipt) -> Int {
        switch receipt.state {
        case .queued: 0
        case .claimed: 1
        case .uncertain: 2
        case .started: receipt.taskId == nil ? 3 : 4
        case .refused, .cancelled, .expired: 4
        }
    }
}

extension NiruxCloud.StartListing {
    /// Where the sessions of a space can run now: its Mac, or a machine.
    public struct Host: Identifiable, Equatable, Sendable {
        public enum ID: Hashable, Sendable {
            case mac
            case machine(String)

            public init(_ machine: String?) { self = machine.map(ID.machine) ?? .mac }

            public var machine: String? { if case .machine(let id) = self { id } else { nil } }
        }

        public let id: ID
        public let name: String
        /// A machine's own words for its system.
        public let system: String?
        public let places: [NiruxCloud.StartOffer.Place]
        public let takesNewFolder: Bool
        public let agents: [NiruxCloud.Agent]

        init(_ mac: Mac, _ space: NiruxCloud.StartOffer.Space) {
            id = .mac
            name = mac.offer.name
            system = nil
            places = space.places
            takesNewFolder = space.places.isEmpty
            agents = space.agents
        }

        init(_ machine: NiruxCloud.Machine, _ space: NiruxCloud.StartOffer.Space) {
            id = .machine(machine.id)
            name = machine.name
            system = machine.system
            places = space.places.filter { $0.repository != nil }
            takesNewFolder = true
            // The space's usual one first.
            agents = space.agents.filter(machine.agents.contains) + machine.agents.filter { !space.agents.contains($0) }
        }

        public func takes(_ destination: PhoneStart.Destination) -> Bool {
            agents.contains(destination.agent)
                && (destination.place == nil ? takesNewFolder : places.contains { $0.id == destination.place })
        }
    }

    public struct Option: Identifiable, Equatable, Sendable {
        public struct ID: Hashable, Sendable {
            public let source: String
            public let space: String

            public init(_ destination: PhoneStart.Destination) { self.init(source: destination.source, space: destination.space) }

            init(source: String, space: String) {
                self.source = source
                self.space = space
            }
        }

        public let source: String
        public let mac: String
        public let space: NiruxCloud.StartOffer.Space
        /// The Mac first, once it is awake. Never empty.
        public let hosts: [Host]
        public var id: ID { ID(source: source, space: space.id) }

        public func host(of destination: PhoneStart.Destination) -> Host? {
            hosts.first { $0.id == Host.ID(destination.machine) }
        }

        /// Whether all of `destination` is still offered here.
        public func takes(_ destination: PhoneStart.Destination) -> Bool {
            ID(destination) == id && host(of: destination)?.takes(destination) == true
        }

        /// This space's usual place, on the same host and with the same agent as `previous`; its own place where that is this space's.
        /// Not always one this takes: only a person picks another host or place.
        public func destination(keeping previous: PhoneStart.Destination? = nil) -> PhoneStart.Destination? {
            let kept = previous.flatMap { ID($0) == id ? $0 : nil }
            let machine = previous.map(\.machine) ?? hosts.first?.id.machine
            let agents = hosts.first { $0.id == Host.ID(machine) }?.agents ?? []
            let same = previous.flatMap { agents.isEmpty || agents.contains($0.agent) ? $0.agent : nil }
            return (same ?? agents.first).map {
                .init(
                    source: source, space: space.id, place: kept.map(\.place) ?? space.places.first?.id,
                    agent: $0, machine: machine
                )
            }
        }
    }

    /// Where a session can start now.
    public var options: [Option] {
        let machines = machines.filter { $0.active && !$0.agents.isEmpty }
        return macs.flatMap { mac in
            (mac.offer.spaces ?? []).compactMap { space in
                let hosts = (mac.active && !space.agents.isEmpty ? [Host(mac, space)] : []) + machines.map { Host($0, space) }
                return hosts.isEmpty ? nil : Option(source: mac.source, mac: mac.offer.name, space: space, hosts: hosts)
            }
            .sorted { ($0.space.order, $0.space.name, $0.space.id) < ($1.space.order, $1.space.name, $1.space.id) }
        }
    }

    /// Why a Mac or a machine takes nothing.
    public enum Obstacle: Hashable, Sendable {
        case noMac
        case off(mac: String)
        case away(mac: String)
        case nothingShared(mac: String)
        case machineAway(name: String)
        case noAgent(machine: String, why: String?)
    }

    /// What stands in the way of them all, or of the one picked while another is ready.
    public func obstacles(to picked: PhoneStart.Destination?) -> [Obstacle] {
        guard !macs.isEmpty else { return [.noMac] }
        let none = options.isEmpty
        return macs.filter { none || $0.source == picked?.source && picked?.machine == nil }.compactMap(obstacle)
            + machines.filter { none || $0.id == picked?.machine }.compactMap(obstacle)
    }

    private func obstacle(_ mac: Mac) -> Obstacle? {
        // Why: a Mac whose switch is off is heard from once an hour, so it reads as away too.
        if !mac.offer.on { return .off(mac: mac.offer.name) }
        if !mac.active { return .away(mac: mac.offer.name) }
        return mac.offer.spaces?.isEmpty == false ? nil : .nothingShared(mac: mac.offer.name)
    }

    private func obstacle(_ machine: NiruxCloud.Machine) -> Obstacle? {
        if !machine.active { return .machineAway(name: machine.name) }
        return machine.agents.isEmpty ? .noAgent(machine: machine.name, why: machine.troubles.first) : nil
    }

    public func name(of source: String) -> String? { macs.first { $0.source == source }?.offer.name }

    /// Where `request` starts.
    public func host(of request: NiruxCloud.StartRequest) -> String? {
        request.machine.map { id in machines.first { $0.id == id }?.name } ?? name(of: request.source)
    }
}
