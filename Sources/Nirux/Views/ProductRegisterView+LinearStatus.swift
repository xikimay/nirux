import AppKit

// The one thing Nirux writes in Linear: the status of an issue whose task reached another stage, for the teams the user
// turned it on for. `LinearSync` says when.
extension ProductRegisterView {
    struct LinearRefusal {
        let stage: Item.Stage
        let words: String
    }

    private struct LinearWord: Sendable {
        let requestID: UUID
        let workspace: String
        let source: LinearSync.Source
        var access: String { source.access }
        let item: Item
        let issue: LinearIssue
        let status: LinearIssue.State
    }

    var linearSyncFile: URL { store.linearSyncFile }

    private func linearIssue(_ item: Item) -> LinearIssue? { linearReading(item)?.issue }

    func linearStep(_ item: Item) -> LinearSync.Step {
        guard !item.isDropped, let issue = linearIssue(item), let workspace = item.brief.linear?.workspace,
              let access = linearAccess(workspace), linear.sync.teams[issue.team.id]?.workspace == workspace,
              LinearLink(issue.url)?.workspace == workspace else { return .none }
        return linear.sync.step(for: issue, at: item.stage, from: .init(item, access: access))
    }

    /// An issue no task names anymore starts again once linked again.
    func forgetAgreements() {
        let known = linear.sync
        linear.sync.keep(Set(register.items.compactMap(\.issue?.id)))
        if linear.sync != known { try? linear.sync.write(to: linearSyncFile) }
    }

    /// Sends one status, over what was just read: the next one waits for another reading.
    func tellLinear(of ids: [UUID]) {
        var first: LinearWord?
        for item in ids.compactMap(register.item) {
            guard let issue = linearIssue(item), let workspace = item.brief.linear?.workspace, let access = linearAccess(workspace) else { continue }
            switch linearStep(item) {
            case .send where linear.refusals[item.id]?.stage == item.stage: continue
            case .send(let status):
                if first == nil {
                    first = LinearWord(
                        requestID: UUID(), workspace: workspace, source: .init(item, access: access), item: item, issue: issue, status: status
                    )
                }
            case .agree: linear.sync.agree(on: issue, at: item.stage)
            case .none, .conflict: break
            }
            linear.refusals[item.id] = nil
        }
        try? linear.sync.write(to: linearSyncFile)
        guard let word = first, let shell, !shell.sendingLinearStatus, let keys = shell.linearKeys else { return }
        linear.asking = Task { [weak self, transport = shell.linearTransport] in
            var again = false
            defer { if !Task.isCancelled { self?.finishTellingLinear(readAgain: again) } }
            let client: LinearClient
            do {
                let key = try await keys.givenKey(for: word.workspace)
                guard self?.canSend(word) == true else { return }
                client = LinearClient(key: key, transport: transport)
                let issue = try await client.issue(word.issue.id)
                guard try self?.leaves(word, over: issue) == true else { return }
            } catch {
                self?.failedToRead(word, error: error, at: Date())
                return
            }
            guard let shell = self?.shell, let store = self?.store else { return }
            shell.sendingLinearStatus = true
            defer { shell.sendingLinearStatus = false }
            do {
                let updated = try await client.set(status: word.status.id, onIssue: word.issue.id)
                again = self?.hears(updated, to: word, at: Date()) == true
            } catch {
                again = Self.failedToWrite(word, error: error, in: shell, store: store, at: Date())
            }
        }
    }

    private func finishTellingLinear(readAgain: Bool) {
        linear.asking = nil
        guard shell?.productRegister === self else { return }
        if readAgain {
            linear.next = .distantPast
            readLinear()
        }
        render()
    }

    private func hasAccess(_ word: LinearWord) -> Bool {
        guard let shell, shell.linearFailures[word.workspace] == nil, linearAccess(word.workspace) == word.access else { return false }
        return (try? shell.linearKeys?.access(for: word.workspace)) == word.access
    }

    private func canSend(_ word: LinearWord) -> Bool {
        guard !Task.isCancelled, let shell, shell.productRegister === self, shell.activeProfileID == space.id,
              hasAccess(word), let item = register.linkedItem(word.item), item.stage == word.item.stage,
              linearIssue(item) == word.issue else { return false }
        return linearStep(item) == .send(word.status)
    }

    /// The batch and the Keychain can both have kept this issue waiting. Only the last read can authorize a write.
    private func leaves(_ word: LinearWord, over issue: LinearIssue) throws -> Bool {
        guard canSend(word) else { return false }
        guard issue.id == word.issue.id, LinearLink(issue.url)?.workspace == word.workspace else { throw LinearClient.Failure.unreadable }
        let stage = word.item.stage
        guard issue.team.id == word.issue.team.id, issue.state.id == word.issue.state.id,
              linear.sync.step(for: issue, at: stage, from: word.source) == .send(word.status) else {
            linear.readings.issues[issue.id] = .init(issue: issue, date: Date(), access: word.access)
            switch linearStep(word.item) {
            case .agree: linear.sync.agree(on: issue, at: stage)
            // A lost answer can leave two plausible statuses. Only the one just seen was about to be replaced.
            case .send: linear.sync.overrule(word.issue)
            case .none, .conflict: break
            }
            try? linear.readings.write(to: linearCopy)
            try? linear.sync.write(to: linearSyncFile)
            return false
        }
        var sync = linear.sync
        sync.ask(word.status, of: issue, requestID: word.requestID, from: word.source)
        try sync.write(to: linearSyncFile)
        linear.sync = sync
        return true
    }

    /// Retry-After belongs to the access, even if the task changed while Linear answered.
    private func recordDelay(_ error: any Error, for word: LinearWord, at date: Date) {
        guard case LinearClient.Failure.rateLimited = error, hasAccess(word) else { return }
        shell?.linearFailures[word.workspace] = LinearFailure(error, at: date, with: word.access)
    }

    private func failedToRead(_ word: LinearWord, error: any Error, at date: Date) {
        guard canSend(word) else { return recordDelay(error, for: word, at: date) }
        switch error {
        case LinearClient.Failure.notFound, LinearClient.Failure.forbidden, LinearClient.Failure.answered, LinearClient.Failure.unreadable:
            linear.troubles[word.item.id] = Self.words(for: error)
            linear.readings.issues[word.issue.id] = nil
            try? linear.readings.write(to: linearCopy)
        default:
            shell?.linearFailures[word.workspace] = LinearFailure(error, at: date, with: word.access)
            renewRefusedKeys()
        }
    }

    private func hears(_ issue: LinearIssue, to word: LinearWord, at date: Date) -> Bool {
        guard canSend(word), issue.id == word.issue.id, issue.team.id == word.issue.team.id,
              LinearLink(issue.url)?.workspace == word.workspace else { return false }
        linear.readings.issues[issue.id] = .init(issue: issue, date: date, access: word.access)
        try? linear.readings.write(to: linearCopy)
        guard issue.state.id == word.status.id else { return false }
        linear.sync.agree(on: issue, at: word.item.stage)
        try? linear.sync.write(to: linearSyncFile)
        return true
    }

    /// The view that sent the request may be gone. Clear only its marker, in the latest file and the view now open.
    private static func failedToWrite(
        _ word: LinearWord, error: any Error, in shell: NiruxShellView, store: ProductRegister.Store, at date: Date
    ) -> Bool {
        // A locked Keychain cannot disprove a refusal for the exact request and access saved before sending.
        if let access = try? shell.linearKeys?.access(for: word.workspace), access != word.access { return false }
        let refusal: String?
        switch error {
        case LinearClient.Failure.keyRefused, LinearClient.Failure.forbidden:
            refusal = "This key can’t change the issue: connect with one that has the Write permission."
        case LinearClient.Failure.notFound:
            refusal = "Linear has no status “\(word.status.name)” for this issue anymore: choose again."
        case LinearClient.Failure.answered(let message):
            refusal = "Linear kept its status: \(message)"
        case LinearClient.Failure.rateLimited:
            shell.linearFailures[word.workspace] = LinearFailure(error, at: date, with: word.access)
            refusal = nil
        default:
            // No answer: Linear may have set the status.
            if let view = shell.productRegister, view.store.fileURL == store.fileURL, view.canSend(word) {
                shell.linearFailures[word.workspace] = LinearFailure(error, at: date, with: word.access)
            }
            return false
        }

        guard let item = try? store.load().linkedItem(word.item), item.issue?.id == word.issue.id else { return false }
        var saved = LinearSync(contentsOf: store.linearSyncFile)
        guard saved.refuse(word.requestID, of: word.issue, from: word.source) else { return false }
        do { try saved.write(to: store.linearSyncFile) }
        catch { shell.showToast(error.localizedDescription, tone: .error) }

        guard let view = shell.productRegister, view.store.fileURL == store.fileURL,
              view.linear.sync.refuse(word.requestID, of: word.issue, from: word.source) else { return false }
        if let refusal, item.stage == word.item.stage, view.linearAccess(word.workspace) == word.access,
           view.linearIssue(item)?.team.id == word.issue.team.id {
            view.linear.refusals[item.id] = LinearRefusal(stage: item.stage, words: refusal)
        }
        view.render()
        return refusal != nil
    }

    /// The tasks whose issue waits for the user.
    var linearConflicts: [UUID] {
        register.items.filter { item in
            if case .conflict = linearStep(item) { true } else { false }
        }.map(\.id)
    }

    func selectNextLinearConflict() {
        let conflicts = linearConflicts
        let next = selection.id.flatMap(conflicts.firstIndex).map { conflicts[($0 + 1) % conflicts.count] } ?? conflicts.first
        guard let next else { return }
        show(register, selecting: next)
        // Linear is at the end of the sheet.
        let page = inspector.page
        page.scrollToVisible(NSRect(x: 0, y: page.frame.height - 1, width: 1, height: 1))
    }

    func drawLinearStatus(_ item: Item, at top: CGFloat, width: CGFloat) -> CGFloat {
        guard !item.isDropped, let issue = linearIssue(item), let workspace = item.brief.linear?.workspace else { return top }
        let page = inspector.page
        let inner = width - 42
        func line(_ text: String, _ color: NSColor, at y: CGFloat) -> CGFloat {
            page.label(text, NSRect(x: 20, y: y, width: inner, height: 200), color: color, wrap: true).frame.maxY + 6
        }
        var y = top
        if let refusal = linear.refusals[item.id], refusal.stage == item.stage { y = line(refusal.words, Theme.Color.error, at: y) }
        if case .conflict(let status) = linearStep(item) {
            y = line("Linear says \(issue.state.name). This stage says \(status.name).", Theme.Color.accent, at: y)
            let half = floor((inner - 8) / 2)
            for (index, choice) in [("Keep \(issue.state.name)", false), ("Send \(status.name)", true)].enumerated() {
                let button = page.button(choice.0, NSRect(x: 20 + CGFloat(index) * (half + 8), y: y, width: half, height: 24), kind: .secondary) {
                    [weak self] in self?.settleLinear(item, issue: issue, status: status, sending: choice.1)
                }
                button.lineBreakMode = .byTruncatingTail
            }
            y += 32
        }
        if let team = linear.sync.teams[issue.team.id] {
            let says = Item.Stage.allCases.compactMap { stage in team.says[stage].map { "\(stage.rawValue.capitalized) → \($0.name)" } }
            y = line("Nirux sends  " + says.joined(separator: "  ·  "), Theme.Color.textSecondary, at: y)
            page.button("Stop sending", NSRect(x: 14, y: y, width: 102, height: 22), small: true) { [weak self] in
                self?.changeLinearSync { $0.turnOff(team: issue.team.id) }
            }
        } else if item.isClosed {
            return y
        } else {
            let title = linear.choosing == nil ? "Send its stage…" : "Reading…"
            page.button(title, NSRect(x: 14, y: y, width: 118, height: 22), small: true) { [weak self] in
                self?.chooseLinearStatuses(for: issue.team, in: workspace)
            }.isEnabled = linear.choosing == nil
        }
        return y + 26
    }

    /// In every space: they share the key.
    func turnOffLinearSync(with workspace: String) throws {
        linear.sync.turnOff(workspace: workspace)
        let others = (shell?.profiles ?? []).compactMap { ProductRegister.Store(spaceID: $0.id)?.linearSyncFile }
        for file in Set(others + [linearSyncFile]) {
            let sync = LinearSync(contentsOf: file)
            var off = sync
            off.turnOff(workspace: workspace)
            if off != sync { try off.write(to: file) }
        }
    }

    private func changeLinearSync(_ change: (inout LinearSync) -> Void) {
        do {
            var sync = linear.sync
            change(&sync)
            try sync.write(to: linearSyncFile)
            let refused = linear.refusals.keys.compactMap(register.item).map { (item: $0, step: linearStep($0)) }
            // What it was about to send no longer holds.
            linear.asking?.cancel()
            (linear.asking, linear.sync, linear.next) = (nil, sync, .distantPast)
            for (item, step) in refused where linearStep(item) != step { linear.refusals[item.id] = nil }
            readLinear()
            render()
        } catch { shell?.showToast(error.localizedDescription, tone: .error) }
    }

    private func settleLinear(_ item: Item, issue: LinearIssue, status: LinearIssue.State, sending: Bool) {
        guard let current = register.linkedItem(item), current.stage == item.stage, linearIssue(current) == issue,
              linearStep(current) == .conflict(status) else { return }
        changeLinearSync { sending ? $0.overrule(issue) : $0.agree(on: issue, at: item.stage) }
    }

    private func chooseLinearStatuses(for team: LinearIssue.Team, in workspace: String) {
        guard linear.choosing == nil, let shell, let keys = shell.linearKeys else { return }
        linear.choosing = Task { [weak self, transport = shell.linearTransport] in
            let answer: Result<[LinearStatus], any Error>
            do {
                let key = try await keys.givenKey(for: workspace)
                answer = .success(try await LinearClient(key: key, transport: transport).statuses(ofTeam: team.id))
            } catch { answer = .failure(error) }
            guard !Task.isCancelled, let self else { return }
            linear.choosing = nil
            render()
            switch answer {
            case .success(let statuses): choose(among: statuses, for: team, in: workspace)
            case .failure(let error): self.shell?.showToast(Self.words(for: error), tone: .error)
            }
        }
        render()
    }

    private func choose(among statuses: [LinearStatus], for team: LinearIssue.Team, in workspace: String) {
        let form = ProductForm()
        let suggested = LinearSync.suggestion(among: statuses)
        let choices = [Item.Stage.build, .proof, .delivered].map { stage in
            let popup = form.popup(stage.rawValue.capitalized, ["Send nothing"] + statuses.enumerated().map { "\($0.offset + 1)   \($0.element.name)" })
            popup.selectItem(at: statuses.firstIndex { $0.id == suggested[stage]?.id }.map { $0 + 1 } ?? 0)
            return (stage, popup)
        }
        let message = "When a linked task changes stage, Nirux sends the status you choose for “\(team.name)”. It sends nothing now. "
            + "Nirux checks the status before sending and asks if it changed. A change between that check and the update can still be overwritten. "
            + "The key needs the Write permission."
        present(form, title: "Send the stage to Linear  ·  \(team.name)", message: message, action: "Turn on", focus: form) { [weak self] in
            let says = Dictionary(uniqueKeysWithValues: choices.compactMap { stage, popup in
                popup.indexOfSelectedItem > 0 ? (stage, statuses[popup.indexOfSelectedItem - 1].state) : nil
            })
            guard !says.isEmpty else { throw ProductRegister.Problem("Choose the status of one stage at least.") }
            self?.changeLinearSync { $0.turnOn(says, forTeam: team.id, in: workspace) }
        }
    }
}

extension ProductRegister.Store {
    var linearSyncFile: URL { fileURL.deletingLastPathComponent().appendingPathComponent("linear-sync.json") }
}
