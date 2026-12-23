import Foundation

/// The session being asked of a Mac from this iPhone.
public struct PhoneStart: Codable, Equatable, Sendable {
    public static let maxLength = 8_000

    public struct Destination: Codable, Hashable, Sendable {
        public var source: String
        public var space: String
        public var place: String?
        public var agent: NiruxCloud.Agent

        public init(source: String, space: String, place: String?, agent: NiruxCloud.Agent) {
            self.source = source
            self.space = space
            self.place = place
            self.agent = agent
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
            id: id, source: destination.source, space: destination.space, place: destination.place, agent: destination.agent, text: words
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
    public struct Option: Identifiable, Equatable, Sendable {
        public struct ID: Hashable, Sendable {
            public let source: String
            public let space: String
        }

        public let source: String
        public let mac: String
        public let space: NiruxCloud.StartOffer.Space
        public var id: ID { ID(source: source, space: space.id) }

        /// Whether all of `destination` is still offered here.
        public func takes(_ destination: PhoneStart.Destination) -> Bool {
            destination.source == source && destination.space == space.id && space.agents.contains(destination.agent)
                && (space.places.isEmpty ? destination.place == nil : space.places.contains { $0.id == destination.place })
        }

        /// `previous` where this space takes it, else its first repository, with the same agent if it can.
        public func destination(keeping previous: PhoneStart.Destination? = nil) -> PhoneStart.Destination? {
            if let previous, takes(previous) { return previous }
            guard let first = space.agents.first else { return nil }
            return .init(
                source: source, space: space.id, place: space.places.first?.id,
                agent: previous.flatMap { space.agents.contains($0.agent) ? $0.agent : nil } ?? first
            )
        }
    }

    /// Where a session can start now.
    public var options: [Option] {
        macs.filter(\.active).flatMap { mac in
            (mac.offer.spaces ?? []).map { Option(source: mac.source, mac: mac.offer.name, space: $0) }
                .sorted { ($0.space.order, $0.space.name, $0.space.id) < ($1.space.order, $1.space.name, $1.space.id) }
        }
    }

    /// The Mac heard from last, once none answers.
    public var away: Mac? {
        // Why: a Mac whose switch is off is heard from once an hour, so its silence says nothing.
        macs.contains(where: \.active) ? nil : macs.first(where: \.offer.on)
    }

    /// Why a Mac takes nothing.
    public enum Obstacle: Hashable, Sendable {
        case noMac
        case off(mac: String)
        case away(mac: String)
        case nothingShared(mac: String)
    }

    /// What stands in the way of every Mac, or of the one picked while another is ready.
    public func obstacles(to picked: PhoneStart.Destination?) -> [Obstacle] {
        guard !macs.isEmpty else { return [.noMac] }
        return (options.isEmpty ? macs : macs.filter { $0.source == picked?.source }).compactMap { mac in
            // Why: a Mac whose switch is off is heard from once an hour, so it reads as away too.
            if !mac.offer.on { return .off(mac: mac.offer.name) }
            if !mac.active { return .away(mac: mac.offer.name) }
            return mac.offer.spaces?.isEmpty == false ? nil : .nothingShared(mac: mac.offer.name)
        }
    }

    public func name(of source: String) -> String? { macs.first { $0.source == source }?.offer.name }
}
