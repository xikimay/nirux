import AppKit

// MARK: - The card of change_setup (SetupAsk)

/// Whether the user's server lists a paired iPhone, as last read. Nil: it couldn't be, for `problem`.
struct SetupPhone {
    let id = UUID()
    var isPaired: Bool?
    var problem: String?
    var reading: Task<Void, Never>?
    var isReading: Bool { reading != nil }
    /// The Keychain gave no token, and may ask the user for it: read less often.
    var isLocked = false
    /// What the last reading used.
    var access: (server: URL, token: NiruxCloud.ServiceToken)?
    var readAt: TimeInterval?
}

extension NiruxShellView {
    private static func setupPhoneReadInterval(isLocked: Bool) -> TimeInterval { isLocked ? 600 : 30 }

    var setupAskSubject: AskSubject {
        AskSubject(
            answered: { [weak self] ask, _ in self?.setupAnswered(ask) },
            news: { [weak self] ask in self?.setupNews(ask) },
            follow: { [weak self] ask, card in self?.followSetupAsk(ask, card) },
            open: { [weak self] _, line in self?.openSetupStep(line) }
        )
    }

    // MARK: Asking

    /// Asks the user for `ask`, for the agent that called. What it hears; nil: nothing to ask.
    func openSetupAsk(
        _ ask: SetupAsk, for request: LeadChannel.Request, inSpace spaceID: String, again: Bool
    ) -> (text: String, isError: Bool)? {
        let state = setupState(ofSpace: spaceID, for: ask.steps), left = ask.left(in: state, ofSpace: spaceID)
        let titles = left.titles(inSpace: spaceID)
        func say(_ text: String, _ isError: Bool = false) -> (text: String, isError: Bool) {
            let done = ask.subtracting(left).titles(inSpace: spaceID)
            return ((done.isEmpty ? "" : "Done already: \(done.joined(separator: "; ")).\n") + text, isError)
        }
        guard !ask.isEmpty else { return nil }
        guard !left.isEmpty else { return say("") }
        let card = left.card(state, inSpace: spaceID)
        let open = (try? askBook(ofSpace: spaceID))?.open.first { $0.subject == card.subject }
        if let open, open.asker.agentUUID != request.agentUUID, liveColumn(where: { $0.agentUUID == open.asker.agentUUID }) != nil {
            return say("Not asked: another agent’s setup card waits for the user in this space. Ask them to answer it, then call again.", true)
        }
        let asker = Ask.Asker(workspaceID: request.workspaceID, agentUUID: request.agentUUID)
        let column = liveColumn { $0.agentUUID == request.agentUUID }?.column
        let hears = (column?.runningOrDeferredAgent(snapshot: ProcessSnapshot()) ?? column?.startingAgent)?.receivesMissionMessages != false
        let wait = (hears ? "End your turn: their answer comes here as a \(MissionPromptText.prefix) line."
            : "End your turn. Their answer isn’t brought to you: \(SetupTool.name) says what is set since.")
            + " Their yes in a message isn’t the click."
        // What waits on the card already was asked again since.
        let unasked = again ? [] : left.everywhere(inSpace: spaceID).filter { open?.lines.contains($0) != true }
        switch refusedEverywhere(unasked) ?? openAsk(card, by: asker, inSpace: spaceID, again: again) {
        case .asked(let replaced):
            let gone = SetupAsk(lines: replaced, inSpace: spaceID).titles(inSpace: spaceID)
            return say("Asked the user on a card, under “Needs you” on your row:\n" + titles.map { "- " + $0 }.joined(separator: "\n")
                + (gone.isEmpty ? "" : "\nIt replaces your card before, which also asked: \(gone.joined(separator: "; ")).") + "\n" + wait)
        case .alreadyAsked: return say("The same card waits for the user already. " + wait)
        case .beingAnswered: return say("The user is answering a setup card: call again in a moment.", true)
        case .refused(let lines, let at):
            let refused = SetupAsk(lines: lines, inSpace: spaceID).titles(inSpace: spaceID).joined(separator: "; ")
            let day = Date(timeIntervalSince1970: at).formatted(date: .abbreviated, time: .omitted)
            return say("Not asked: the user said no on \(day) to \(refused). Leave it out, and don’t bring it up. If they do, call again with ask_again.", true)
        case .noCard(let reason): return say("Not asked: \(reason). It stays the user’s click in Nirux’s Settings: \(titles.joined(separator: "; ")).", true)
        }
    }

    /// The user said no to them on the setup card of any space.
    private func refusedEverywhere(_ lines: [String]) -> AskOutcome? {
        let now = Date().timeIntervalSince1970
        let books = workspaceStore.profiles.compactMap { space in (try? askBook(ofSpace: space.id)).map { (space.id, $0) } }
        let refused: [(line: String, at: TimeInterval)] = lines.compactMap { line in
            books.compactMap { id, book in book.refusal(of: line, in: .init(kind: SetupAsk.kind, scope: id), at: now) }.max().map { (line, $0) }
        }
        return refused.map(\.at).max().map { .refused(lines: refused.map(\.line), at: $0) }
    }

    func setupState(ofSpace spaceID: String, for steps: [SetupAsk.Step]) -> SetupAsk.State {
        SetupAsk.State(
            values: setupValues(ofSpace: spaceID),
            gitHub: steps.contains(.gitHub) ? sideEffects.gitHubStatus(sideEffects.homeDirectory()) : .signedOut,
            hasPhone: setupPhone.isPaired == true
        )
    }

    /// `again`: while its card waits, with the same token. The Keychain may ask the user for one: off the main
    /// thread, and one reading for all who want it meanwhile.
    @discardableResult
    func readSetupPhone(again: Bool = false) -> Task<Void, Never> {
        if let reading = setupPhone.reading { return reading }
        let reading = Task { await takeSetupPhone(again: again) }
        setupPhone.reading = reading
        return reading
    }

    private func takeSetupPhone(again: Bool) async {
        var phone = setupPhone
        let server = Self.currentCloudServer(), kept = again ? phone.access : nil
        (phone.reading, phone.isLocked, phone.access) = (nil, false, nil)
        defer {
            phone.readAt = Date().timeIntervalSince1970
            // Not when Settings changed the server or its token since.
            if setupPhone.id == phone.id { setupPhone = phone }
        }
        guard let server else { return phone.isPaired = false }
        var token = kept.flatMap { $0.server == server ? $0.token : nil }
        do {
            if token == nil { token = try await Task.detached(operation: { [read = sideEffects.cloudToken] in try read(server) }).value }
        } catch {
            (phone.isPaired, phone.isLocked) = (nil, true)
            phone.problem = cloudProblem(on: server, token: .failure(error))
            return NiruxDebugLog.log("Setup: no token to read the paired phones: \(error)")
        }
        guard let token else { return phone.isPaired = false }
        do {
            let client = NiruxCloudClient(server: server, token: token, transport: sideEffects.cloudTransport)
            phone.isPaired = !Self.leadPhones(try await client.devices()).isEmpty
            phone.access = (server, token)
        } catch {
            phone.isPaired = nil
            // Turned down, the token is read again: the user may have saved another.
            if !noteTurnedDown(error, sentWith: token, to: server) { phone.access = (server, token) }
            phone.problem = cloudProblem(on: server, token: .success(token)) ?? "Nirux couldn’t reach their Nirux Cloud server."
            NiruxDebugLog.log("Setup: could not read the paired phones: \(error)")
        }
    }

    // MARK: While it waits

    /// What is set or done since leaves the card; a card from before the last quit is worded again.
    private func followSetupAsk(_ ask: Ask, _ card: AskCard?) {
        guard let spaceID = asks.space(of: ask.id) else { return }
        let asked = SetupAsk(ask, ask.lines.filter { ask.no?.contains($0) != true }, inSpace: spaceID)
        if asked.steps.contains(.iPhone),
           Date().timeIntervalSince1970 - (setupPhone.readAt ?? 0) >= Self.setupPhoneReadInterval(isLocked: setupPhone.isLocked) {
            readSetupPhone(again: true)
        }
        // Unread, the file says nothing of what is set.
        if !asked.settings.isEmpty, let problem = SpaceDefaultsStore(spaceID: spaceID)?.load().problem {
            if card == nil {
                tellAskWaits(ask, saying: "Nirux restarted, and can’t show the setup card again yet: \(problem) It keeps trying: end your turn.")
            }
            return
        }
        let state = setupState(ofSpace: spaceID, for: asked.steps), left = asked.left(in: state, ofSpace: spaceID)
        let done = asked.subtracting(left).titles(inSpace: spaceID).joined(separator: "; ")
        guard !left.isEmpty else {
            return settleAsk(ask, saying: done.isEmpty ? nil : "Done, and the user isn’t asked any more: \(done).")
        }
        let next = left.card(state, inSpace: spaceID)
        guard card?.asAsked != next else { return }
        guard case .asked = openAsk(next, by: ask.asker, inSpace: spaceID, again: true, following: ask.id), !done.isEmpty else { return }
        asks.toldWaiting.remove(ask.id)
        tellAskWaits(ask, saying: "Done: \(done). The card still asks the user: \(left.titles(inSpace: spaceID).joined(separator: "; ")).")
    }

    private func openSetupStep(_ line: String) {
        closeInbox(.toTask)
        closeCallout(.toTask)
        switch SetupAsk.Step.allCases.first(where: { $0.line == line }) {
        case .gitHub:
            sideEffects.gitHubStatus(sideEffects.homeDirectory()) == .missing(canInstall: false)
                ? sideEffects.openURL(OnboardingChecklist.homebrewURL) : install(.gitHub)
        case .iPhone:
            setupPhone.isLocked = false
            sideEffects.pairPhone()
        case nil: break
        }
    }

    // MARK: The click

    /// Sets what is ticked, as Settings does. The steps left stay on a card of their own.
    private func setupAnswered(_ ask: Ask) {
        guard ask.end == .agreed, let spaceID = asks.space(of: ask.id) else { return }
        let ticked = SetupAsk(ask, ask.yes ?? [], inSpace: spaceID), all = SetupAsk(ask, inSpace: spaceID)
        let known = SetupSetting.named(inSpace: spaceID), before = setupValues(ofSpace: spaceID)
        func setting(_ asked: [SetupAsk.Setting]) -> SetupSetting.Values { asked.reduce(into: before) { known[$1.name]?.set($1.value, &$0) } }
        let unread = SpaceDefaultsStore(spaceID: spaceID)?.load().problem, able = unread == nil ? ticked.settings : []
        let wanted = setting(able), idle = able.filter { known[$0.name]?.idles($0.value, wanted) != nil }
        let agreed = able.filter { !idle.contains($0) }, after = setting(agreed)
        let (saved, stopped) = save(agreed.compactMap { known[$0.name] }, from: after, inSpace: spaceID)
        let alone = idle.compactMap { asked in
            known[asked.name].flatMap { setting in setting.idles(asked.value, wanted).map { "“\(setting.title)” \($0)." } }
        }
        let problem = (alone + [ticked.settings.isEmpty ? nil : unread, stopped].compactMap(\.self)).joined(separator: " ")
        let everywhere = SetupAsk(settings: agreed).everywhere(inSpace: spaceID)
        for other in workspaceStore.profiles.map(\.id) where other != spaceID && !everywhere.isEmpty {
            forgetRefusals(of: everywhere, in: .init(kind: SetupAsk.kind, scope: other), inSpace: other)
        }
        if !saved.isEmpty {
            if let row = askPlace(of: ask.asker, inSpace: spaceID)?.workspace {
                note(saved, before: before, after: after, inSpace: spaceID, by: row)
            } else {
                showToast("It is set. The task that asked is closed, so there is no Undo: change it back in Settings.")
            }
        }
        if !problem.isEmpty { showToast("Not everything was set: \(problem)", tone: .error) }

        let steps = SetupAsk(steps: all.steps), stepTitles = steps.titles(inSpace: spaceID).joined(separator: "; ")
        // The Lead brings its team, unticked or not.
        let unticked = SetupAsk(settings: all.settings).subtracting(ticked)
        let leftOut = unread == nil ? unticked.left(in: SetupAsk.State(values: setupValues(ofSpace: spaceID)), ofSpace: spaceID) : unticked
        let brought = unticked.subtracting(leftOut).settings.map(\.line)
        if !brought.isEmpty { forgetRefusals(of: brought, in: ask.subject, inSpace: spaceID) }
        func news(stepsWait: Bool) -> String {
            [
                saved.isEmpty ? nil : "The user agreed on the card, and Nirux set: \(saved.map { $0.line(after) }.joined(separator: "; ")).",
                problem.isEmpty ? nil : saved.isEmpty ? "The user agreed on the card, but nothing is set: \(problem)"
                    : "The rest of what they agreed to isn’t set: \(problem)",
                leftOut.isEmpty ? nil : "They left out: \(leftOut.titles(inSpace: spaceID).joined(separator: "; ")). Don’t bring it up again unless they do.",
                steps.isEmpty ? nil : stepsWait ? "Still theirs to do, on a card: \(stepTitles). A line comes once it is done."
                    : "Still theirs to do, but Nirux couldn’t keep a card for it: \(stepTitles).",
            ].compactMap(\.self).joined(separator: " ")
        }
        if !steps.isEmpty {
            asks.news[ask.id] = news(stepsWait: true)
            let card = steps.card(setupState(ofSpace: spaceID, for: steps.steps), inSpace: spaceID)
            if case .asked = openAsk(card, by: ask.asker, inSpace: spaceID, again: true, following: ask.id) { return }
        }
        settleAsk(ask, saying: news(stepsWait: false))
    }

    /// From the ask alone: a refusal, or what a quit cut short.
    private func setupNews(_ ask: Ask) -> String? {
        guard let spaceID = asks.space(of: ask.id) else { return nil }
        let isRefused = ask.end == .refused
        let stillAsked = isRefused ? nil : (try? askBook(ofSpace: spaceID))?.open.first { $0.subject == ask.subject }
        let over = SetupAsk(ask, inSpace: spaceID).subtracting(SetupAsk(lines: stillAsked?.lines ?? [], inSpace: spaceID))
        guard !over.isEmpty else { return nil }
        let titles = over.titles(inSpace: spaceID).joined(separator: "; ")
        return isRefused
            ? "The user said Not Now on the setup card to: \(titles). Don’t bring it up again unless they do, then call with ask_again."
            : "The user isn’t asked any more about: \(titles). Nirux quit before you heard what came of it: \(SetupTool.name) says what is set."
    }
}
