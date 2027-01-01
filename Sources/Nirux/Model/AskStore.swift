import Foundation

/// A question of Nirux's own, which a click on its card answers
/// (docs/design/agreements.md, "The card"; Specs/Agreements/Asks.tla), as the
/// space's file keeps it: without its words, so that none written there by
/// something else ever shows.
struct Ask: Codable, Equatable, Sendable {
    /// One ask is open for each at a time.
    struct Subject: Codable, Hashable, Sendable {
        /// Names who handles it (`AskSubject`).
        let kind: String
        /// What it is about: "acme/widgets".
        let scope: String
    }

    struct Asker: Codable, Hashable, Sendable {
        let workspaceID: String
        let agentUUID: String
    }

    enum End: String, Codable, Sendable {
        /// The user's click.
        case agreed, refused
        /// Its object is gone.
        case dropped
        /// Another ask, for the new version, took its place.
        case replaced
    }

    let id: String
    let subject: Subject
    /// What its subject needs to ask it again: a queue's cadence.
    let option: String?
    /// Its lines' ids, each a thing and its version.
    fileprivate(set) var lines: [String]
    let asker: Asker
    /// Epoch seconds, as every time here.
    let openedAt: TimeInterval
    fileprivate(set) var end: End?
    fileprivate(set) var endedAt: TimeInterval?
    /// The lines the click agreed to, and those it said no to: unticked, or
    /// all of them.
    fileprivate(set) var yes: [String]?
    fileprivate(set) var no: [String]?
    /// The right that would have merged these without asking (`MergeRight`), once a queue started with them.
    fileprivate(set) var spared: String?
    /// Refused here, and agreed to since.
    fileprivate(set) var lifted: [String]?
    /// Of an open one, the things whose tick is off: a quit forgets its card, not these.
    fileprivate(set) var unticked: [String]?
    /// When the user said, right after it, a no or a Stop that no ask holds.
    fileprivate(set) var rowEndedAt: TimeInterval?
    /// An agreed one was used, or asked again.
    fileprivate(set) var isOver: Bool?
    /// Its agent heard of its end.
    fileprivate(set) var toldAt: TimeInterval?

    fileprivate var refused: [String] { (no ?? []) + (lifted ?? []) }
    fileprivate var isRefusal: Bool { end == .refused || !refused.isEmpty }

    /// A yes nothing came of yet.
    var isUnused: Bool { end == .agreed && isOver != true }

    init(card: AskCard, by asker: Asker, id: String, at time: TimeInterval) {
        self.init(about: card.lines.map(\.id), of: card.subject, option: card.option, by: asker, id: id, at: time)
    }

    fileprivate init(about lines: [String], of subject: Subject, option: String?, by asker: Asker, id: String, at time: TimeInterval) {
        (self.id, self.subject, self.option, self.lines, self.asker, openedAt) = (id, subject, option, lines, asker, time)
    }

    fileprivate mutating func end(as end: End, at time: TimeInterval, isOver: Bool = true) {
        (self.end, endedAt, self.isOver) = (end, time, isOver)
    }
}

/// What the user reads and ticks: worded by this run of Nirux, never by an
/// agent, and never read from a file.
struct AskCard: Equatable, Sendable {
    struct Line: Equatable, Sendable {
        /// The thing and its version: another version is another line.
        let id: String
        /// The thing alone.
        let thing: String
        let title: String
        let detail: String
        /// What a yes covers and the user should know first.
        let warnings: [String]
        /// Read on hover.
        let notes: [String]
        /// Whether it comes ticked: taking that tick off is a no.
        let startsTicked: Bool
        var isTicked: Bool
        /// What only the user can do has no tick: this button opens where (`AskSubject.open`).
        let button: String?
        /// The line it does nothing without: ticked only beside it.
        let needs: String?

        init(
            id: String, thing: String, title: String, detail: String = "", warnings: [String] = [], notes: [String] = [],
            startsTicked: Bool = true, button: String? = nil, needs: String? = nil
        ) {
            (self.id, self.thing, self.title, self.detail, self.warnings, self.notes) = (id, thing, title, detail, warnings, notes)
            self.needs = needs
            (self.startsTicked, isTicked, self.button) = (startsTicked && button == nil, startsTicked && button == nil, button)
        }
    }

    let subject: Ask.Subject
    var option: String?
    /// After who asks: "wants to merge".
    let verb: String
    /// The question in one line, where there is no room for the card.
    let question: String
    /// Under the lines: what a yes does with them.
    let text: String
    /// What that rests on beside the lines: with other terms, a yes is none.
    var terms: [String] = []
    /// What a yes covers, of all the lines.
    var warnings: [String] = []
    var lines: [Line]
    /// The button that agrees.
    let yes: String
    /// A line that came unticked and stays so is a no too.
    var leavingIsNo = false
    /// What the button beside it opens (`AskSubject.review`).
    var review: String?

    func canTick(_ line: Line) -> Bool { line.needs.map { needed in lines.contains { $0.id == needed && $0.isTicked } } ?? true }

    var ticked: AskCard {
        var card = self
        card.lines.removeAll { !$0.isTicked }
        return card
    }

    /// Their ticks taken off, or never put: a no, once the card is answered.
    var leftOut: [Line] { lines.filter { !$0.isTicked && ($0.startsTicked || leavingIsNo && $0.button == nil) } }

    /// As it was asked, before the user's ticks.
    var asAsked: AskCard {
        var card = self
        for index in card.lines.indices { card.lines[index].isTicked = card.lines[index].startsTicked }
        return card
    }

    /// A yes to this card is one to `other`: the same versions, with nothing
    /// to warn of that this one didn't say.
    func covers(_ other: AskCard) -> Bool {
        subject == other.subject && option == other.option && terms == other.terms && Set(other.warnings).isSubset(of: warnings)
            && other.lines.allSatisfy { line in
                lines.contains { $0.id == line.id && Set(line.warnings).isSubset(of: $0.warnings) }
            }
    }
}

/// What became of a call to ask.
enum AskOutcome: Equatable, Sendable {
    /// `inPlaceOf`: the lines of the card it took the place of, not on it.
    case asked(inPlaceOf: [String])
    /// The same card waits already, or its click is being followed.
    case alreadyAsked(since: TimeInterval)
    /// The click on another card for its subject, about `lines`, is being
    /// followed: to ask once that is over.
    case beingAnswered(lines: [String])
    /// The user said no to these lines, in these versions.
    case refused(lines: [String], at: TimeInterval)
    /// No card can show; why.
    case noCard(String)
}

/// The asks of one space in this run of Nirux: read from the file once, then
/// only written there. What holds a yes is `clicked`, never the file.
struct AskBook: Equatable, Sendable {
    /// A refusal holds this long for its version.
    static let refusalLifetime: TimeInterval = 90 * 24 * 3600
    /// An end older than this is told to nobody.
    static let newsLifetime: TimeInterval = 24 * 3600
    /// Ended ones kept at most.
    static let maxEnded = 200

    private(set) var asks: [Ask]
    /// Those worded in this run, by ask: no other shows.
    private(set) var cards: [String: AskCard] = [:]
    /// Agreed by a click of this run, not used yet.
    private(set) var clicked: Set<String> = []

    init(_ asks: [Ask]) { self.asks = asks }

    var open: [Ask] { asks.filter { $0.end == nil } }
    /// On screen, oldest first.
    var shown: [(ask: Ask, card: AskCard)] {
        open.sorted { $0.openedAt < $1.openedAt }.compactMap { ask in cards[ask.id].map { (ask, $0) } }
    }
    /// Asked or agreed before the last quit: to be read again.
    var leftOver: [Ask] { asks.filter { ($0.end == nil && cards[$0.id] == nil) || ($0.isUnused && !clicked.contains($0.id)) } }

    func untold(at now: TimeInterval) -> [Ask] {
        asks.filter { $0.toldAt == nil && $0.isOver == true && now - ($0.endedAt ?? 0) < Self.newsLifetime }
    }

    subscript(_ id: String) -> Ask? { asks.first { $0.id == id } }

    /// Opens an ask for `card`, in the place of its subject's open one, whose
    /// ticks it keeps, unless the same agent asks the same. The user's last word on one of its lines was a no:
    /// nothing opens, unless they want to be asked `again`. `following`: the
    /// ask whose click or whose earlier run this goes on from.
    mutating func ask(
        _ card: AskCard, by asker: Ask.Asker, id: String, again: Bool, following: String?, at now: TimeInterval
    ) -> AskOutcome {
        let lines = card.lines.map(\.id)
        if let answered = asks.first(where: { $0.subject == card.subject && clicked.contains($0.id) && $0.id != following }) {
            return Set(lines).isSubset(of: answered.lines) ? .alreadyAsked(since: answered.openedAt) : .beingAnswered(lines: answered.lines)
        }
        if let same = asks.first(where: {
            $0.subject == card.subject && $0.end == nil && $0.asker.agentUUID == asker.agentUUID && cards[$0.id]?.asAsked == card
        }) {
            return .alreadyAsked(since: same.openedAt)
        }
        // What waits already was asked again since.
        let waiting = asks.first { $0.subject == card.subject && $0.end == nil }?.lines ?? []
        let refused = lines.filter { !waiting.contains($0) }.compactMap { line in
            refusal(of: line, in: card.subject, at: now).map { (line: line, at: $0) }
        }
        if !again, let at = refused.map(\.at).max() { return .refused(lines: refused.map(\.line), at: at) }
        var card = card
        let before = asks.first { $0.subject == card.subject && $0.end == nil }, wasShown = before.flatMap { cards[$0.id] }
        for index in card.lines.indices where wasShown == nil && before?.unticked?.contains(card.lines[index].thing) == true {
            card.lines[index].isTicked = false
        }
        for line in wasShown?.lines ?? [] {
            guard let index = card.lines.firstIndex(where: { $0.thing == line.thing }) else { continue }
            // Another agent, another version or more to warn of isn't agreed to by the tick of this one: only its absence stays.
            let isTheSame = before?.asker.agentUUID == asker.agentUUID && card.lines[index].id == line.id
                && Set(card.lines[index].warnings).isSubset(of: line.warnings)
            card.lines[index].isTicked = line.isTicked && (isTheSame || card.lines[index].isTicked)
        }
        // The same as before the last quit: that ask goes on.
        let kept = asks.first {
            $0.subject == card.subject && $0.end == nil && $0.asker.agentUUID == asker.agentUUID && cards[$0.id] == nil && $0.lines == lines
                && $0.option == card.option
        }
        for index in asks.indices where asks[index].subject == card.subject && asks[index].id != kept?.id {
            if asks[index].end == nil {
                asks[index].end(as: .replaced, at: now)
                asks[index].toldAt = now
            } else if asks[index].isUnused {
                asks[index].isOver = true
                // From another run: asked again here, or its agent hears of it.
                let isAskedAgain = asks[index].id == following || Set(asks[index].yes ?? []).isSubset(of: lines)
                if !clicked.contains(asks[index].id), isAskedAgain { asks[index].toldAt = now }
            }
            forget(asks[index].id)
        }
        if kept == nil { asks.append(Ask(card: card, by: asker, id: id, at: now)) }
        show(card, for: kept?.id ?? id)
        return .asked(inPlaceOf: before?.lines.filter { !lines.contains($0) } ?? [])
    }

    mutating func tick(_ line: String, of id: String) {
        guard var card = cards[id], let index = card.lines.firstIndex(where: { $0.id == line && $0.button == nil }),
              card.canTick(card.lines[index]) else { return }
        card.lines[index].isTicked.toggle()
        for other in card.lines.indices where !card.canTick(card.lines[other]) { card.lines[other].isTicked = false }
        show(card, for: id)
    }

    private mutating func show(_ card: AskCard, for id: String) {
        cards[id] = card
        guard let index = asks.firstIndex(where: { $0.id == id }) else { return }
        let unticked = card.lines.filter { !$0.isTicked }.map(\.thing)
        asks[index].unticked = unticked.isEmpty ? nil : unticked
    }

    /// The click on its card: nil when there is none, or nothing ticked to
    /// agree to. `AskCard.leftOut` is a no.
    mutating func answer(_ id: String, isYes: Bool, at now: TimeInterval) -> (ask: Ask, card: AskCard)? {
        guard let index = asks.firstIndex(where: { $0.id == id && $0.end == nil }), let card = cards[id] else { return nil }
        let yes = isYes ? card.lines.filter(\.isTicked) : []
        guard !isYes || !yes.isEmpty else { return nil }
        let no = isYes ? card.leftOut : card.lines
        asks[index].end(as: isYes ? .agreed : .refused, at: now, isOver: !isYes)
        (asks[index].yes, asks[index].no) = (yes.map(\.id), no.map(\.id))
        forget(id)
        if isYes { clicked.insert(id) }
        return (asks[index], card.ticked)
    }

    /// Nothing more comes of it: its yes was used or taken back; or, still
    /// open, its object is gone, or the user answered elsewhere.
    mutating func settle(_ id: String, yes: [String], no: [String], at now: TimeInterval) {
        guard let index = asks.firstIndex(where: { $0.id == id && ($0.end == nil || $0.isUnused) }) else { return }
        if asks[index].end == nil {
            asks[index].end(as: yes.isEmpty ? .dropped : .agreed, at: now)
            (asks[index].yes, asks[index].no) = (yes, no)
        }
        asks[index].isOver = true
        forget(id)
    }

    /// These leave the open card, answered or gone. `rest`: with the others,
    /// nil to read them again before they show.
    mutating func take(_ lines: [String], off id: String, leaving rest: AskCard?) {
        guard let index = asks.firstIndex(where: { $0.id == id && $0.end == nil }) else { return }
        asks[index].lines.removeAll(where: lines.contains)
        if asks[index].lines.isEmpty { asks.remove(at: index) }
        cards[id] = rest
    }

    /// The user's word on these, said without a click on their card. A yes is
    /// followed as a click is.
    mutating func note(
        isYes: Bool, to lines: [String], of subject: Ask.Subject, option: String? = nil, by asker: Ask.Asker, id: String, at now: TimeInterval
    ) -> Ask {
        // Refused again, only the last no counts.
        if !isYes {
            forgetNo(to: lines, in: subject)
            asks.removeAll { $0.end == .refused && $0.no?.isEmpty == true && $0.toldAt != nil }
        }
        var ask = Ask(about: lines, of: subject, option: option, by: asker, id: id, at: now)
        ask.end(as: isYes ? .agreed : .refused, at: now, isOver: !isYes)
        (ask.yes, ask.no) = isYes ? (lines, []) : ([], lines)
        asks.append(ask)
        if isYes { clicked.insert(id) }
        return ask
    }

    mutating func noteTold(_ id: String, at now: TimeInterval) {
        guard let index = asks.firstIndex(where: { $0.id == id }) else { return }
        asks[index].toldAt = now
    }

    /// The user agreed to these since, on no card: their no holds no more.
    mutating func forgetNo(to lines: [String], in subject: Ask.Subject) {
        for index in asks.indices where asks[index].subject == subject {
            let lifted = asks[index].no?.filter(lines.contains) ?? []
            guard !lifted.isEmpty else { continue }
            asks[index].no?.removeAll(where: lifted.contains)
            asks[index].lifted = (asks[index].lifted ?? []) + lifted
        }
    }

    /// A no no ask may hold, or a Stop: the yeses before it are in no row any more.
    mutating func endRow(at now: TimeInterval) {
        guard let last = mergeWords.first, let index = asks.firstIndex(where: { $0.id == last.id }) else { return }
        asks[index].rowEndedAt = now
    }

    /// What could not be done of a yes: it counts as never said.
    mutating func dropYes(_ id: String, to lines: [String]) {
        guard let index = asks.firstIndex(where: { $0.id == id }) else { return }
        asks[index].yes?.removeAll(where: lines.contains)
    }

    /// The user's to merges, latest first.
    private var mergeWords: [Ask] {
        asks.filter { $0.subject.kind == MergeVersion.kind && [.agreed, .refused].contains($0.end) }.sorted { $0.endedAt ?? 0 > $1.endedAt ?? 0 }
    }

    /// Whether the user ever said no to a line `isMeant` picks, agreed to since or not.
    func hadNo(in subject: Ask.Subject, on isMeant: (String) -> Bool) -> Bool {
        asks.contains { $0.subject == subject && $0.refused.contains(where: isMeant) }
    }

    /// Whether they said no to a merge since, whichever it was.
    func hadNo(since: Date) -> Bool {
        mergeWords.contains { max($0.isRefusal ? $0.endedAt ?? 0 : 0, $0.rowEndedAt ?? 0) >= since.timeIntervalSince1970 }
    }

    mutating func noteSpared(_ id: String, by right: MergeRight) {
        guard let index = asks.firstIndex(where: { $0.id == id }) else { return }
        asks[index].spared = right.rawValue
    }

    /// The user's last yeses to merges that `right` would have spared them, latest first, with no no in between, since the
    /// last rule that gave it (Specs/Agreements/Rule.tla, "Row").
    func yesesInARow(sparedBy right: MergeRight, at now: Date) -> [Ask] {
        let since = max(givenAt(right) ?? 0, now.timeIntervalSince1970 - MergeRule.lifetime)
        return mergeWords.prefix { $0.endedAt ?? 0 > since && !$0.isRefusal && $0.rowEndedAt == nil }.filter { $0.spared == right.rawValue }
    }

    /// The user's last click on a card that gave `right`.
    func givenAt(_ right: MergeRight) -> TimeInterval? { rules(giving: right).map(\.at).max() }

    /// Whether "full autonomy" gave `right` until then: its end offers nothing.
    func wasMorning(_ right: MergeRight, until end: Date) -> Bool { rules(giving: right).contains { $0.rule.way == .morning && $0.rule.end == end } }

    private func rules(giving right: MergeRight) -> [(rule: MergeRule, at: TimeInterval)] {
        asks.filter { $0.end == .agreed }.compactMap { ask in
            MergeRule(ask, ask.yes ?? []).flatMap { $0.rights.contains(right) ? ($0, ask.endedAt ?? 0) : nil }
        }
    }

    /// Without the ended ones no refusal or news needs any more: a no is kept its whole life, however many came since.
    mutating func prune(at now: TimeInterval) {
        let ended = asks.filter { $0.end != nil && !$0.isUnused }.sorted { ($0.endedAt ?? 0) > ($1.endedAt ?? 0) }
        let old = ended.filter { $0.no?.isEmpty != false }.dropFirst(Self.maxEnded) + ended.filter { now - ($0.endedAt ?? 0) >= Self.refusalLifetime }
        let gone = Set(old.map(\.id))
        asks.removeAll { gone.contains($0.id) }
    }

    private mutating func forget(_ id: String) {
        cards[id] = nil
        clicked.remove(id)
    }

    /// When the user said no to `line`, if that is their last word on it.
    func refusal(of line: String, in subject: Ask.Subject, at now: TimeInterval) -> TimeInterval? {
        lastWord(in: subject, at: now) { $0 == line }.flatMap { $0.isNo ? $0.at : nil }
    }

    /// The user's last word on the lines `isMeant` picks.
    func lastWord(in subject: Ask.Subject, at now: TimeInterval, on isMeant: (String) -> Bool) -> (at: TimeInterval, isNo: Bool)? {
        asks.compactMap { ask in
            guard ask.subject == subject, let at = ask.endedAt, now - at < Self.refusalLifetime else { return nil }
            let isNo = ask.no?.contains(where: isMeant) == true
            return isNo || ask.yes?.contains(where: isMeant) == true ? (at, isNo) : nil
        }.max { $0.at < $1.at }
    }
}

/// `<state dir>/projects/<space id>/asks.json`, beside the rules' proposals
/// and kept as they are (`RuleProposalStore`): 0600, replaced whole, never
/// written over when it can't be read or a newer Nirux wrote it.
struct AskStore: Sendable {
    static let fileName = "asks.json"
    static let schemaVersion = 1
    static let maxFileBytes = 1024 * 1024

    let fileURL: URL

    /// Nil for a space id that isn't a plain name (see `SpaceBrief.directory`).
    init?(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) {
        guard let folder = SpaceBrief.directory(spaceID: spaceID, stateDirectory: stateDirectory) else { return nil }
        fileURL = folder.appendingPathComponent(Self.fileName)
    }

    private struct File: Codable {
        var schemaVersion: Int
        var asks: [Ask]
    }

    enum Problem: Error, Equatable {
        case unreadable, notAFile, newer

        var text: String {
            switch self {
            case .unreadable: "\(AskStore.fileName) can’t be read just now"
            case .notAFile: "\(AskStore.fileName) isn’t a small regular file"
            case .newer: "a newer Nirux keeps this space’s asks"
            }
        }
    }

    func load() throws(Problem) -> [Ask] {
        switch RegularFileRead.read(fileURL, maxBytes: Self.maxFileBytes) {
        case .missing: return []
        case .unreadableBytes: throw .unreadable
        case .tooLarge, .notARegularFile: throw .notAFile
        case .data(let data):
            struct Version: Decodable { let schemaVersion: Int }
            if let version = try? JSONDecoder().decode(Version.self, from: data), version.schemaVersion > Self.schemaVersion { throw .newer }
            return (try? JSONDecoder().decode(File.self, from: data))?.asks ?? []
        }
    }

    /// Never one `load` would refuse.
    func save(_ asks: [Ask]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(File(schemaVersion: Self.schemaVersion, asks: asks))
        guard data.count <= Self.maxFileBytes else { throw Problem.notAFile }
        try PrivateFileWrite.write(data, to: fileURL)
    }
}
