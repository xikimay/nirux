import AppKit

// MARK: - The card of change_setup (SetupAsk)

/// The way to a paired iPhone, and what the next reading of it goes by.
struct SetupPhone {
    let id = UUID()
    var found = PhoneSetup()
    var reading: Task<Void, Never>?
    var isReading: Bool { reading != nil }
    /// No token that works, and the Keychain may ask the user for one: read less often.
    var isLocked = false
    /// Settings changed during the reading: its answer may be from before.
    var isOutdated = false
    /// What the last reading used.
    var access: Access?
    var readAt: TimeInterval?

    struct Access {
        let server: URL
        var mac: NiruxCloud.ServiceToken?
        var phones: NiruxCloud.ServiceToken?
        /// The token it is about isn't asked for again before `rest`.
        var refusal: PhoneSetup.KeychainRefusal?
    }

    static let rest: TimeInterval = 600
    var isDue: Bool { Date().timeIntervalSince1970 - (readAt ?? 0) >= (isLocked ? Self.rest : 30) }

    /// The user acted on it: the Keychain may be asked again.
    mutating func unlock() {
        isLocked = false
        access?.refusal = nil
    }
}

extension NiruxShellView {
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
        func say(_ text: String, _ isError: Bool = false) -> (text: String, isError: Bool) {
            let done = ask.subtracting(left).titles(inSpace: spaceID), next = afterPhone(ask, left, state, inSpace: spaceID).map { $0 + "\n" }
            return ((done.isEmpty ? "" : "Done already: \(done.joined(separator: "; ")).\n") + (next ?? "") + text, isError)
        }
        guard !ask.isEmpty else { return nil }
        guard !left.isEmpty else { return say("") }
        let card = left.card(state, inSpace: spaceID), titles = card.lines.map(\.title)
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
            phone: setupPhone.found
        )
    }

    /// `again`: with the same tokens, and without the one the Keychain just refused. It may ask the user for one:
    /// off the main thread, and one reading for all who want it meanwhile.
    func readSetupPhone(again: Bool = false) {
        guard !setupPhone.isReading else { return }
        setupPhone.reading = Task { await takeSetupPhone(again: again) }
    }

    /// Reads it for an agent's call, which goes on `setupPhonePatience` later without an answer.
    func withSetupPhone(again: Bool, _ then: @escaping @MainActor (NiruxShellView) -> Void) {
        readSetupPhone(again: again)
        let end = ContinuousClock.now + setupPhonePatience
        Task { [weak self] in
            while self?.setupPhone.isReading == true, .now < end { try? await Task.sleep(for: .milliseconds(50)) }
            if let self { then(self) }
        }
    }

    /// The server or its token changed. The card keeps its words until the next reading.
    func forgetSetupPhone() { setupPhone = SetupPhone(found: PhoneSetup(step: setupPhone.found.step)) }

    /// The user checked their server or changed its phones in Settings: the card doesn't wait for its next reading.
    func readSetupPhoneSoon() {
        setupPhone.unlock()
        (setupPhone.readAt, setupPhone.isOutdated) = (nil, setupPhone.isReading)
        setupPhone.access?.phones = nil
    }

    private func takeSetupPhone(again: Bool) async {
        var phone = setupPhone
        let kept = again ? phone.access : nil
        var refusedAt: TimeInterval?
        (phone.reading, phone.isLocked, phone.isOutdated, phone.access) = (nil, false, false, nil)
        if let server = Self.currentCloudServer() {
            var access = kept.flatMap { $0.server == server ? $0 : nil } ?? .init(server: server)
            do {
                phone.found = try await phoneSetup(with: &access)
                phone.isLocked = phone.found.step == .newToken
            } catch {
                // Behind the user, whatever comes next.
                let isDone = phone.found.step == .server || phone.found.step == .token && access.mac != nil
                phone.found = PhoneSetup(step: isDone ? nil : phone.found.step, problem: PhoneSetup.problem(error))
                if let refusal = error as? PhoneSetup.KeychainRefusal {
                    (access.refusal, refusedAt, phone.isLocked) = (refusal, refusal.at, true)
                }
                NiruxDebugLog.log("Setup: could not read the paired phones: \(error)")
            }
            phone.access = access
        } else {
            phone.found = .waits(.server)
        }
        // Not when Settings changed the server or its token since.
        guard setupPhone.id == phone.id else { return }
        let isOutdated = setupPhone.isOutdated
        // From the refusal, however often an agent called since.
        phone.readAt = refusedAt ?? Date().timeIntervalSince1970
        setupPhone = phone
        if isOutdated { readSetupPhoneSoon() }
    }

    private func phoneSetup(with access: inout SetupPhone.Access) async throws -> PhoneSetup {
        let server = access.server, refusal = access.refusal
        func keychain(_ name: String, _ read: @escaping @Sendable (URL) throws -> NiruxCloud.ServiceToken?) async throws -> NiruxCloud.ServiceToken? {
            if let refusal, refusal.token == name, Date().timeIntervalSince1970 - refusal.at < SetupPhone.rest { throw refusal }
            do { return try await Task.detached { try read(server) }.value } catch { throw PhoneSetup.KeychainRefusal(token: name, reason: error) }
        }
        func client(_ token: NiruxCloud.ServiceToken) -> NiruxCloudClient {
            NiruxCloudClient(server: server, token: token, transport: sideEffects.cloudTransport)
        }
        if access.mac == nil { access.mac = try await keychain("the server’s token", sideEffects.cloudToken) }
        guard let mac = access.mac else { return .waits(.token) }
        do {
            let phones = try await client(mac).capabilities().phones
            // The tasks don't wait out a refusal that is over.
            if cloudJournalCenter.turnedDown[server] != nil { cloudJournalCenter.recheck(server) }
            switch phones {
            case nil: return .waits(.serverUpdate)
            case false?: return .waits(.serverPhones)
            case true?: if try await !Self.leadPhones(client(mac).devices()).isEmpty { return .init(isPaired: true) }
            }
        } catch where PhoneSetup.isRefusal(error) {
            _ = noteTurnedDown(error, sentWith: mac, to: server)
            return .waits(.newToken)
        }
        if access.phones == nil { access.phones = try await keychain("the phones’ token", sideEffects.phonesToken) }
        guard let phones = access.phones else { return .waits(.phonesToken) }
        do { _ = try await client(phones).phones() } catch where PhoneSetup.isRefusal(error) { return .waits(.newPhonesToken) }
        return .waits(.pairing)
    }

    /// What comes after an iPhone paired since, for the agent. Nil: none was asked for, or the user was asked for the rest.
    private func afterPhone(_ asked: SetupAsk, _ left: SetupAsk, _ state: SetupAsk.State, inSpace spaceID: String) -> String? {
        guard asked.steps.contains(.iPhone), !left.steps.contains(.iPhone) else { return nil }
        let showsTasks = state.values.showsTasksInCloud, now = Date().timeIntervalSince1970
        let refusal = (try? askBook(ofSpace: spaceID))?.refusal(of: SetupAsk.sharesTasks, in: .init(kind: SetupAsk.kind, scope: spaceID), at: now)
        guard showsTasks || refusal == nil && !left.settings.map(\.line).contains(SetupAsk.sharesTasks) else { return nil }
        return state.phone.news(showsTasks: showsTasks)
    }

    // MARK: While it waits

    /// What is set or done since leaves the card; a card from before the last quit is worded again.
    private func followSetupAsk(_ ask: Ask, _ card: AskCard?) {
        guard let spaceID = asks.space(of: ask.id) else { return }
        let asked = SetupAsk(ask, ask.lines.filter { ask.no?.contains($0) != true }, inSpace: spaceID)
        // Turned down, the token is read again: the user may have saved another.
        if asked.steps.contains(.iPhone), setupPhone.isDue { readSetupPhone(again: !setupPhone.isLocked) }
        // Unread, the file says nothing of what is set.
        if !asked.settings.isEmpty, let problem = SpaceDefaultsStore(spaceID: spaceID)?.load().problem {
            if card == nil {
                tellAskWaits(ask, saying: "Nirux restarted, and can’t show the setup card again yet: \(problem) It keeps trying: end your turn.")
            }
            return
        }
        let state = setupState(ofSpace: spaceID, for: asked.steps), left = asked.left(in: state, ofSpace: spaceID)
        let done = asked.subtracting(left).titles(inSpace: spaceID).joined(separator: "; "), after = afterPhone(asked, left, state, inSpace: spaceID)
        guard !left.isEmpty else {
            return settleAsk(ask, saying: done.isEmpty ? nil : ["Done, and the user isn’t asked any more: \(done).", after]
                .compactMap(\.self).joined(separator: " "))
        }
        let next = left.card(state, inSpace: spaceID)
        guard card?.asAsked != next else { return }
        guard case .asked = openAsk(next, by: ask.asker, inSpace: spaceID, again: true, following: ask.id) else { return }
        let news = [done.isEmpty ? nil : "Done: \(done).", after, SetupAsk.Step.phoneNews(from: card, to: next)].compactMap(\.self)
        guard !news.isEmpty else { return }
        asks.toldWaiting.remove(ask.id)
        let titles = next.lines.map(\.title).joined(separator: "; ")
        tellAskWaits(ask, saying: news.joined(separator: " ") + " The card still asks the user: \(titles).")
    }

    private func openSetupStep(_ line: String) {
        closeInbox(.toTask)
        closeCallout(.toTask)
        switch SetupAsk.Step.allCases.first(where: { $0.line == line }) {
        case .gitHub:
            sideEffects.gitHubStatus(sideEffects.homeDirectory()) == .missing(canInstall: false)
                ? sideEffects.openURL(OnboardingChecklist.homebrewURL) : install(.gitHub)
        case .iPhone:
            setupPhone.unlock()
            setupPhone.found.stepLeft(hasServer: Self.currentCloudServer() != nil) == .pairing
                ? sideEffects.pairPhone() : sideEffects.openCloudSettings()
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

        let steps = SetupAsk(steps: all.steps), card = steps.card(setupState(ofSpace: spaceID, for: steps.steps), inSpace: spaceID)
        let stepTitles = card.lines.map(\.title).joined(separator: "; ")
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
                !agreed.map(\.line).contains(SetupAsk.sharesTasks) || !after.showsTasksInCloud || steps.steps.contains(.iPhone) ? nil
                    : setupPhone.isDue ? "\(SetupTool.name) says whether an iPhone shows them." : setupPhone.found.news(showsTasks: true),
            ].compactMap(\.self).joined(separator: " ")
        }
        if !steps.isEmpty {
            asks.news[ask.id] = news(stepsWait: true)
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
