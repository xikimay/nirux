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

        /// What `previous` chose, where this space still has it.
        public func destination(keeping previous: PhoneStart.Destination? = nil) -> PhoneStart.Destination? {
            guard let first = space.agents.first else { return nil }
            let kept = previous.flatMap { $0.source == source && $0.space == space.id ? $0 : nil }
            return .init(
                source: source, space: space.id,
                place: (space.places.first { $0.id == kept?.place } ?? space.places.first)?.id,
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

    /// Why a Mac takes nothing.
    public enum Obstacle: Hashable, Sendable {
        case noMac
        case off(mac: String)
        case away(mac: String)
        case nothingShared(mac: String)
    }

    public var obstacles: [Obstacle] {
        guard !macs.isEmpty else { return [.noMac] }
        return macs.compactMap { mac in
            // Why: a Mac whose switch is off is heard from once an hour, so it reads as away too.
            if !mac.offer.on { return .off(mac: mac.offer.name) }
            if !mac.active { return .away(mac: mac.offer.name) }
            return mac.offer.spaces?.isEmpty == false ? nil : .nothingShared(mac: mac.offer.name)
        }
    }

    public func name(of source: String) -> String? { macs.first { $0.source == source }?.offer.name }
}
