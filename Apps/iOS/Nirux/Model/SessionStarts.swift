import Foundation
import NiruxCore

/// What the Macs let this iPhone start, as last read, and how the request on its way goes.
struct SessionStarts {
    fileprivate(set) var listing: NiruxCloud.StartListing?
    fileprivate(set) var readAt: Date?
    fileprivate(set) var failure: String?
    /// Why the request didn't go, or may not have.
    fileprivate(set) var problem: String?
    fileprivate(set) var isSending = false
}

/// The Mac of the agents the server stopped listing: asleep, offline or without Nirux open.
enum AwayMac: Equatable {
    case named(String, since: Date)
    case unnamed
}

extension SessionStarts {
    /// Why: back in front, the app still holds what the server said hours ago.
    func isFresh(at listed: Date) -> Bool { readAt.map { listed.timeIntervalSince($0) < 60 } == true }

    /// The Mac whose agents a list read at `listed` misses.
    func awayMac(at listed: Date) -> AwayMac? {
        guard let listing, isFresh(at: listed) else { return failure == nil ? nil : .unnamed }
        if !listing.macs.isEmpty, listing.macs.allSatisfy(\.active) { return nil }
        // Why: the list doesn't say whose agents are missing, and a Mac whose switch is off speaks once an hour.
        guard listing.macs.count == 1, let mac = listing.macs.first, mac.offer.on, let since = mac.heardAt else { return .unnamed }
        return .named(mac.offer.name, since: since)
    }
}

extension TaskList {
    var awayMac: AwayMac? {
        guard loaded, listed == landed, let silence, let readAt, starts.listing != nil || starts.failure != nil else { return nil }
        switch silence {
        case .agentsMissing: return starts.awayMac(at: readAt)
        case .agentsAway(let agent):
            let mac = starts.listing?.macs.first { $0.source == agent.source }
            // Why: a Mac back awake asks for requests before it tells of its agents.
            if mac?.active == true, starts.isFresh(at: readAt) || starts.failure == nil { return nil }
            guard let mac, let since = agent.heardAt else { return .unnamed }
            return .named(mac.offer.name, since: since)
        }
    }

    /// The request, once the server takes them.
    var start: PhoneStart? { notes.value.start }

    /// The session to open once the Mac shares it.
    var startedTask: String? { start?.receipt.flatMap { $0.state == .started ? $0.taskId : nil } }

    private func callStarts<Answer: Sendable>(
        _ activation: UUID, _ body: @Sendable (NiruxCloudClient) async throws -> Answer
    ) async throws -> Answer {
        let answer = try await link.call(checking: { [weak self] in
            guard await self?.notes.isActive(activation) == true else { throw CancellationError() }
        }, body)
        guard notes.isActive(activation) else { throw CancellationError() }
        return answer
    }

    func loadStarts() async {
        guard let activation = notes.activation else { return }
        do {
            if starts.listing == nil {
                guard try await callStarts(activation, { try await $0.capabilities() }).macStartsV1 == true else {
                    if start?.isOut != true, start?.text.isEmpty != false { notes.value.start = nil }
                    starts.failure = String(localized: "This server doesn’t start sessions. Your request stays on this iPhone.")
                    return
                }
                if start == nil { notes.value.start = PhoneStart() }
            }
            let answered = start?.receipt?.id
            let listing = try await callStarts(activation) { try await $0.starts() }
            (starts.listing, starts.readAt, starts.failure) = (listing, .now, nil)
            settleStart()
            if let receipt = listing.starts.first(where: { $0.id == start?.request?.id }) {
                hear(receipt)
            } else if let answered, answered == start?.request?.id {
                notes.value.start?.lose()
            }
        } catch {
            guard notes.isActive(activation), !Task.isCancelled, !(error is CancellationError) else { return }
            starts.failure = reading(error)
        }
    }

    private func hear(_ receipt: NiruxCloud.StartReceipt) {
        let before = start?.receipt
        notes.value.start?.hear(receipt)
        if start?.receipt != before { starts.problem = nil }
    }

    /// The space of the request, the one on screen or the only one when none is picked, and where the request goes there.
    func startChoice() -> (option: NiruxCloud.StartListing.Option, destination: PhoneStart.Destination)? {
        let options = starts.listing?.options ?? []
        if let picked = start?.destination { return options.first { $0.id == .init(picked) }.map { ($0, picked) } }
        let shown = options.filter { $0.space.id == shownSpace?.id }
        let near = shown.isEmpty ? options : shown
        // Why: two Macs' General spaces share an id; the awake one is the one in use.
        let option = [near.filter { $0.hosts.first?.id == .mac }, near].first { $0.count == 1 }?.first
        return option.flatMap { option in option.destination().map { (option, $0) } }
    }

    /// That space, once all of the choice is offered.
    func startOption() -> NiruxCloud.StartListing.Option? {
        startChoice().flatMap { $0.option.takes($0.destination) ? $0.option : nil }
    }

    /// The first words settle where they go: a later offer never moves them.
    func writeStart(_ text: String) {
        notes.value.start?.text = text
        settleStart()
    }

    private func settleStart() {
        guard let start, start.destination == nil, !start.text.isEmpty, startOption() != nil else { return }
        notes.value.start?.destination = startChoice()?.destination
    }

    /// On disk before it goes: a relaunch sends the same one again.
    func startSession() async {
        guard !starts.isSending, var asked = start, startOption() != nil else { return }
        asked.destination = startChoice()?.destination
        guard asked.ask(id: UUID()) else { return }
        let saved = notes.commit {
            $0.start = asked
            return true
        }
        guard saved else { return starts.problem = String(localized: "Couldn’t save the request on this iPhone. Nothing was sent.") }
        await sendStart()
    }

    /// Sends the saved request, as many times as asked: the server keeps one.
    func sendStart() async {
        guard let request = start?.request, start?.isOut == true else { return }
        await exchangeStart(refused: {
            // Why: an earlier copy may still be on its way, and must start nothing once another is offered.
            let receipt = try await $0.cancelStart(request.id)
            return (receipt, receipt.state == .cancelled)
        }) { try await $0.start(request) }
    }

    func cancelStart() async {
        guard let request = start?.request, start?.isOut == true else { return }
        await exchangeStart { try await $0.cancelStart(request.id) }
    }

    private func exchangeStart(
        refused: (@Sendable (NiruxCloudClient) async throws -> (NiruxCloud.StartReceipt, wasRefused: Bool))? = nil,
        _ body: @Sendable (NiruxCloudClient) async throws -> NiruxCloud.StartReceipt
    ) async {
        guard let activation = notes.activation, !starts.isSending else { return }
        starts.isSending = true
        defer { starts.isSending = false }
        starts.problem = nil
        do {
            do {
                hear(try await callStarts(activation, body))
            } catch let failure as NiruxCloudClient.Failure where failure.isConflict && refused != nil {
                guard let refused else { return }
                let (receipt, wasRefused) = try await callStarts(activation, refused)
                hear(receipt)
                if wasRefused {
                    starts.problem = refusal(failure)
                    await loadStarts()
                }
            }
        } catch {
            guard notes.isActive(activation) else { return }
            starts.problem = reading(error)
        }
    }

    private func refusal(_ failure: NiruxCloudClient.Failure) -> String {
        let isOffered = if case .turnedDown(.notOffered, _) = failure { false } else { true }
        guard isOffered, let request = start?.request, request.machine != nil else {
            return String(localized: "The Mac no longer takes sessions there. Nothing started. Choose again, then press Start.")
        }
        let host = starts.listing?.host(of: request) ?? String(localized: "The server")
        if let words = failure.words(on: host) { return words }
        return switch failure {
        case .turnedDown(_, let words), .answered(_, .some(let words)): String(localized: "\(host) refused: \(words)")
        default: String(localized: "\(host) refused the request. Nothing started.")
        }
    }

    /// The machine a new session can start on while its Mac is away.
    var spareMachine: String? {
        guard let readAt, starts.isFresh(at: readAt), let options = starts.listing?.options,
              options.allSatisfy({ $0.hosts.first?.id != .mac }) else { return nil }
        return options.first?.hosts.first?.name
    }

    /// Clears a request the server has nothing more to say about.
    func closeStart() {
        guard start?.canClose == true else { return }
        notes.value.start = PhoneStart()
        starts.problem = nil
    }
}
