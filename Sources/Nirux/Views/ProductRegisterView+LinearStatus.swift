import AppKit

// The one thing Nirux writes in Linear: the status of an issue whose task reached another stage, for the teams the user
// turned it on for. `LinearSync` says when.
extension ProductRegisterView {
    struct LinearRefusal {
        let stage: Item.Stage
        let words: String
    }

    private struct LinearWord: Sendable {
        let workspace: String
        let access: String
        let item: UUID
        let issue: String
        let stage: Item.Stage
        let status: LinearIssue.State
    }

    var linearSyncFile: URL { store.linearSyncFile }

    private func linearIssue(_ item: Item) -> LinearIssue? { linearReading(item)?.issue }

    func linearStep(_ item: Item) -> LinearSync.Step {
        guard !item.isDropped, let issue = linearIssue(item) else { return .none }
        return linear.sync.step(for: issue, at: item.stage)
    }

    /// An issue no task names anymore starts again once linked again.
    func forgetAgreements() {
        let known = linear.sync
        linear.sync.keep(Set(register.items.compactMap(\.issue?.id)))
        if linear.sync != known { try? linear.sync.write(to: linearSyncFile) }
    }

    /// Sends one status, over what was just read: the next one waits for another reading.
    func tellLinear(of ids: [UUID]) {
        var words: [LinearWord] = []
        for item in ids.compactMap(register.item) {
            guard let issue = linearIssue(item), let workspace = item.brief.linear?.workspace, let access = linearAccess(workspace) else { continue }
            switch linearStep(item) {
            case .send where linear.refusals[item.id]?.stage == item.stage: continue
            case .send(let status):
                words.append(.init(workspace: workspace, access: access, item: item.id, issue: issue.id, stage: item.stage, status: status))
            case .agree: linear.sync.agree(on: issue, at: item.stage)
            case .none, .conflict: break
            }
            linear.refusals[item.id] = nil
        }
        try? linear.sync.write(to: linearSyncFile)
        guard let word = words.first, let shell, let keys = shell.linearKeys else { return }
        linear.asking = Task { [weak self, transport = shell.linearTransport] in
            var answer: Result<LinearIssue, any Error>?
            do {
                let key = try await keys.givenKey(for: word.workspace)
                if !Task.isCancelled, self?.leaves(word) == true {
                    answer = .success(try await LinearClient(key: key, transport: transport).set(status: word.status.id, onIssue: word.issue))
                }
            } catch { answer = .failure(error) }
            guard !Task.isCancelled, let self else { return }
            linear.asking = nil
            // Closed meanwhile, it knows less than the file does.
            guard self.shell?.productRegister === self else { return }
            if let answer, hears(answer, to: word, at: Date()) {
                linear.next = .distantPast
                readLinear()
            }
            render()
        }
    }

    /// Whether `word` still holds once its key is read. From then on Linear may have it, whatever comes back.
    private func leaves(_ word: LinearWord) -> Bool {
        guard shell?.productRegister === self, let item = register.item(word.item), item.stage == word.stage,
              linearStep(item) == .send(word.status), let issue = linearIssue(item), issue.id == word.issue,
              (try? shell?.linearKeys?.access(for: word.workspace)) == word.access else { return false }
        linear.sync.ask(word.status, of: issue)
        try? linear.sync.write(to: linearSyncFile)
        return true
    }

    /// Whether Linear can be asked again at once.
    private func hears(_ answer: Result<LinearIssue, any Error>, to word: LinearWord, at date: Date) -> Bool {
        switch answer {
        case .success(let issue):
            // A link removed meanwhile, even made again since, names no issue until the next reading.
            guard register.item(word.item)?.issue?.id == word.issue else { return true }
            linear.readings.issues[issue.id] = .init(issue: issue, date: date, access: word.access)
            linear.sync.agree(on: issue, at: word.stage)
            try? linear.readings.write(to: linearCopy)
            try? linear.sync.write(to: linearSyncFile)
        case .failure(let error):
            let refusal: String? = switch error {
            // It has just read with this key.
            case LinearClient.Failure.keyRefused, LinearClient.Failure.forbidden:
                "This key can’t change the issue: connect with one that has the Write permission."
            case LinearClient.Failure.notFound: "Linear has no status “\(word.status.name)” for this issue anymore: choose again."
            case LinearClient.Failure.answered(let message): "Linear kept its status: \(message)"
            default: nil
            }
            guard let refusal else {
                shell?.linearFailures[word.workspace] = LinearFailure(error, at: date, with: word.access)
                return false
            }
            linear.refusals[word.item] = LinearRefusal(stage: word.stage, words: refusal)
            if let issue = linear.readings.issues[word.issue]?.issue { linear.sync.overrule(issue) }
            try? linear.sync.write(to: linearSyncFile)
        }
        return true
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
                    [weak self] in self?.settleLinear(item, sending: choice.1)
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

    private func settleLinear(_ item: Item, sending: Bool) {
        guard let issue = linearIssue(item) else { return }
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
        let message = "When a task linked to a “\(team.name)” issue changes stage here, Nirux sets the status of the issue. It sends nothing "
            + "now, and asks you first when someone changed that status in Linear. What Linear says still moves nothing here. The key needs "
            + "the Write permission."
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
