import AppKit

// What Linear says of the issues linked here, read with a key the user gives. Nothing it says moves a task.
extension ProductRegisterView {
    struct LinearSight {
        static let interval: TimeInterval = 60

        var readings = LinearReadings()
        /// What the key of each linked workspace opens (`LinearKeyStore.access`).
        var access: [String: String] = [:]
        /// Why the Keychain doesn't say which keys are there.
        var keychain: String?
        /// The one whose new key is being tried.
        var checking: String?
        /// Why a task's link can't be followed.
        var troubles: [UUID: String] = [:]
        var sync = LinearSync()
        /// The statuses Linear refused to set. Not insisted on.
        var refusals: [UUID: LinearRefusal] = [:]
        /// Reads the statuses to choose from.
        var choosing: Task<Void, Never>?
        var next: Date = .distantPast
        var asking: Task<Void, Never>?
    }

    /// Why a workspace couldn't be read last time, and when it may be asked again.
    struct LinearFailure {
        let words: String
        let retry: Date
        let isRefusedKey: Bool
        /// The one it was asked with.
        let access: String?

        init(_ error: any Error, at date: Date, with access: String? = nil) {
            self.access = access
            words = ProductRegisterView.words(for: error)
            (retry, isRefusedKey) = switch error {
            case LinearClient.Failure.keyRefused, LinearClient.Failure.forbidden: (.distantFuture, true)
            case LinearClient.Failure.rateLimited(let wait): (date.addingTimeInterval(wait ?? LinearSight.interval), false)
            default: (date, false)
            }
        }
    }

    /// The open tasks linked to one workspace.
    private struct LinearAsk: Sendable {
        let workspace: String
        let access: String
        let items: [Item]

        /// Each task's issue: by its id or, the first time, by the key in the link. What Linear refuses about one issue
        /// keeps none of the others from being read.
        func answer(_ keys: any LinearKeyStore, _ transport: @escaping NiruxCloudClient.Transport) async throws -> LinearAnswer {
            guard let key = try keys.key(for: workspace) else { throw LinearClient.Failure.keyRefused }
            let client = LinearClient(key: key, transport: transport)
            let known = try await client.issues(items.compactMap(\.issue?.id))
            var found: LinearAnswer = [:]
            for item in items {
                if let id = item.issue?.id {
                    found[item.id] = known.first { $0.id == id }.map(Result.success) ?? .failure(.notFound)
                } else if let key = item.brief.linearKey {
                    do {
                        found[item.id] = .success(try await client.issue(key))
                    } catch let failure as LinearClient.Failure {
                        switch failure {
                        case .notFound, .forbidden, .answered, .unreadable: found[item.id] = .failure(failure)
                        case .keyRefused, .rateLimited, .unavailable: throw failure
                        }
                    }
                }
            }
            return found
        }
    }

    private typealias LinearAnswer = [UUID: Result<LinearIssue, LinearClient.Failure>]

    var linearCopy: URL { store.fileURL.deletingLastPathComponent().appendingPathComponent("linear.json") }

    func readLinear(at date: Date = Date()) {
        guard let shell, let keys = shell.linearKeys, linear.asking == nil, date >= linear.next,
              linear.next == .distantPast || shell.sideEffects.appIsActive() else { return }
        linear.next = date.addingTimeInterval(LinearSight.interval)
        let linked = Dictionary(grouping: register.items.filter { $0.brief.linear != nil }) { $0.brief.linear?.workspace ?? "" }
        renewRefusedKeys()
        var sight = linear
        do {
            (sight.access, sight.keychain) = (try linked.keys.reduce(into: [:]) { $0[$1] = try keys.access(for: $1) }, nil)
        } catch { sight.keychain = Self.words(for: error) }
        if (sight.access, sight.keychain) != (linear.access, linear.keychain) {
            linear = sight
            render()
        }
        // Until the Keychain answers, nothing is known to be gone.
        guard linear.keychain == nil else { return }
        forgetReadings()
        let asks = linear.access.sorted { $0.key < $1.key }.compactMap { workspace, access -> LinearAsk? in
            guard shell.linearFailures[workspace].map({ $0.retry <= date }) ?? true else { return nil }
            let items = linked[workspace, default: []].filter(readsAgain)
            return items.isEmpty ? nil : LinearAsk(workspace: workspace, access: access, items: items)
        }
        guard !asks.isEmpty else { return }
        linear.asking = Task { [weak self, transport = shell.linearTransport] in
            var answers: [(LinearAsk, Result<LinearAnswer, any Error>)] = []
            for ask in asks {
                do { answers.append((ask, .success(try await ask.answer(keys, transport)))) } catch { answers.append((ask, .failure(error))) }
            }
            guard !Task.isCancelled, let self else { return }
            linear.asking = nil
            take(answers, started: date, at: Date())
        }
    }

    /// An open task is read each minute, a closed one until it is read and Linear knows its stage. A link that led
    /// nowhere waits for Product to reopen or for a link to change.
    private func readsAgain(_ item: Item) -> Bool {
        if item.issue != nil, !item.isClosed || linearStep(item) != .none { return true }
        return linear.troubles[item.id] == nil && (!item.isClosed || item.issue != nil && linearReading(item) == nil)
    }

    /// Gives a key Linear refused another access, so that no space shows what it read, also once Nirux restarts.
    func renewRefusedKeys() {
        guard let shell, let keys = shell.linearKeys else { return }
        for (workspace, failure) in shell.linearFailures where failure.isRefusedKey && (try? keys.access(for: workspace)) == failure.access {
            try? keys.renewAccess(for: workspace)
        }
    }

    /// Whether the key `ask` was made with is still there, as far as the Keychain says.
    private func isCurrent(_ ask: LinearAsk) -> Bool {
        do { return try shell?.linearKeys?.access(for: ask.workspace) == ask.access } catch { return true }
    }

    /// Removing and restoring the same URL starts a new link in the task's journal.
    func linkedItem(_ asked: Item) -> Item? {
        guard let item = register.item(asked.id), let link = item.brief.linear, link == asked.brief.linear,
              !item.events.dropFirst(asked.events.count).contains(where: { if case .linked = $0.change { true } else { false } })
        else { return nil }
        return item
    }

    private func take(_ answers: [(LinearAsk, Result<LinearAnswer, any Error>)], started: Date, at date: Date) {
        guard let shell else { return }
        let shown = (register, selected.map(linearLines), linearConflicts)
        // A late batch cannot clear a newer Retry-After or speak for a replacement key.
        let answers = answers.filter { ask, _ in
            isCurrent(ask) && (shell.linearFailures[ask.workspace].map { $0.retry <= started } ?? true)
        }
        for case (let ask, .failure(let error)) in answers {
            shell.linearFailures[ask.workspace] = LinearFailure(error, at: date, with: ask.access)
        }
        renewRefusedKeys()
        guard shell.productRegister === self, shell.activeProfileID == space.id else { return }
        var read: [UUID] = []
        for case (let ask, .success(let found)) in answers {
            shell.linearFailures[ask.workspace] = nil
            for asked in ask.items {
                guard let item = linkedItem(asked), let link = item.brief.linear,
                      let answer = found[item.id] else { continue }
                do {
                    let issue = try answer.get()
                    try follow(issue, through: link, for: item, at: date)
                    linear.readings.issues[issue.id] = .init(issue: issue, date: date, access: ask.access)
                    linear.troubles[item.id] = nil
                    read.append(item.id)
                } catch {
                    if let issue = item.issue, error as? LinearClient.Failure == .notFound { linear.readings.issues[issue.id] = nil }
                    linear.troubles[item.id] = Self.words(for: error)
                }
            }
        }
        forgetReadings()
        try? linear.readings.write(to: linearCopy)
        tellLinear(of: read)
        if shown != (register, selected.map(linearLines), linearConflicts) { rebuild(reveal: false) }
    }

    private func follow(_ issue: LinearIssue, through link: LinearLink, for item: Item, at date: Date) throws {
        var read = register
        try read.identify(item.id, as: issue, through: link, at: date)
        if read != register { accept(try store.update { try $0.identify(item.id, as: issue, through: link, at: date) }) }
    }

    /// What the key of `workspace` opens; nil without a key, or once Linear refused it.
    func linearAccess(_ workspace: String) -> String? {
        shell?.linearFailures[workspace]?.isRefusedKey == true ? nil : linear.access[workspace]
    }

    /// The issue as last read with the key there now; nil while the Keychain doesn't say which that is.
    func linearReading(_ item: Item) -> LinearReadings.Reading? {
        guard linear.keychain == nil, let workspace = item.brief.linear?.workspace, let access = linearAccess(workspace),
              let reading = item.issue.flatMap({ linear.readings.issues[$0.id] }) else { return nil }
        return reading.access == access ? reading : nil
    }

    /// Keeps only what a task here may still show.
    private func forgetReadings() {
        let shown = Set(register.items.filter { linearReading($0) != nil }.compactMap(\.issue?.id))
        guard !shown.isSuperset(of: linear.readings.issues.keys) else { return }
        linear.readings.issues = linear.readings.issues.filter { shown.contains($0.key) }
        try? linear.readings.write(to: linearCopy)
    }

    /// The issue's section in the sheet; where it ends.
    func drawLinear(_ item: Item, at top: CGFloat, width: CGFloat) -> CGFloat {
        guard shell?.linearKeys != nil, let workspace = item.brief.linear?.workspace else { return top }
        let page = inspector.page
        let connected = linearAccess(workspace) != nil
        page.label("Linear", NSRect(x: 20, y: top + 4, width: width - 190, height: 18), font: Theme.Font.bodyEmphasized)
        page.button(connected ? "Disconnect…" : "Connect…", NSRect(x: width - 111, y: top, width: 96, height: 22), small: true) { [weak self] in
            connected ? self?.disconnectLinear(workspace) : self?.connectLinear(workspace)
        }.isEnabled = linear.checking != workspace
        let end = linearLines(item).reduce(top + 30) { y, line in
            page.label(line, NSRect(x: 20, y: y, width: width - 42, height: 200), color: Theme.Color.textSecondary, wrap: true).frame.maxY + 6
        }
        return drawLinearStatus(item, at: end, width: width) + 8
    }

    /// The issue as last read, then what keeps Nirux from reading it now.
    private func linearLines(_ item: Item) -> [String] {
        let workspace = item.brief.linear?.workspace ?? ""
        let reading = linearReading(item)
        let trouble: String? = if linear.checking == workspace { "Checking the key…" }
            else if let keychain = linear.keychain { "The Keychain doesn’t answer: \(keychain)" }
            else if let trouble = shell?.linearFailures[workspace]?.words ?? linear.troubles[item.id] { trouble }
            else if linear.access[workspace] == nil { "Connect to read its status here." }
            else if reading == nil { item.isClosed && item.issue == nil ? "Not read: the task is closed." : "Reading…" }
            else { nil }
        let isFresh = trouble == nil && !item.isClosed
        let words = reading.map { reading in
            let day = Date.FormatStyle.DateStyle.abbreviated
            let read = reading.date.formatted(date: Calendar.current.isDateInToday(reading.date) ? .omitted : day, time: .shortened)
            return (reading.issue.facts + (isFresh ? [] : ["read \(read)"])).joined(separator: "  ·  ")
        }
        return [reading?.issue.title, words, trouble].compactMap { $0 }
    }

    nonisolated static func words(for error: any Error) -> String {
        switch error {
        case LinearClient.Failure.keyRefused: "Linear refused the key: connect with another one."
        case LinearClient.Failure.forbidden: "Linear doesn’t let this key read that: connect with one that can."
        case LinearClient.Failure.notFound: "Linear shows no such issue to this key."
        case LinearClient.Failure.rateLimited: "Linear asks to wait before reading again."
        case LinearClient.Failure.unavailable(let status): "Linear is unavailable (HTTP \(status))."
        case LinearClient.Failure.answered(let message): "Linear answered: \(message)"
        case LinearClient.Failure.unreadable: "Linear gave an answer Nirux can’t read."
        case is URLError: "Linear can’t be reached."
        default: error.localizedDescription
        }
    }

    func connectLinear(_ workspace: String) {
        let form = ProductForm()
        let field = form.secret("Personal API key")
        let message = "Nirux reads the issues linked here. It changes none, unless you have it send a team the stage of your tasks. Make a "
            + "personal API key in Linear’s security settings: the Read permission is enough to read. It stays in this Mac’s Keychain."
        @MainActor func ask(error: String? = nil) {
            present(form, title: "Connect Linear  ·  \(workspace)", message: message, action: "Connect", focus: field, error: error) { [weak self] in
                let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { throw ProductRegister.Problem("Paste a key.") }
                guard let self, let shell, let keys = shell.linearKeys else { return }
                let client = LinearClient(key: key, transport: shell.linearTransport)
                linear.checking = workspace
                render()
                Task { [weak self] in
                    do {
                        let account = try await client.account()
                        guard account.workspace.lowercased() == workspace else {
                            throw ProductRegister.Problem("This key opens “\(account.name)”, not “\(workspace)”.")
                        }
                        try keys.save(key, for: workspace)
                        self?.relinkLinear(workspace)
                    } catch {
                        guard let self else { return }
                        linear.checking = nil
                        render()
                        let words = Self.words(for: error)
                        if window?.attachedSheet == nil, self.window != nil { ask(error: words) } else { self.shell?.showToast(words, tone: .error) }
                    }
                }
            }
        }
        ask()
    }

    func disconnectLinear(_ workspace: String) {
        let form = ProductForm()
        let message = "In every space, Nirux forgets this key and what it read in “\(workspace)”, and sends it nothing more. The links stay. "
            + "If nothing else uses the key, revoke it in Linear."
        present(form, title: "Disconnect Linear  ·  \(workspace)", message: message, action: "Disconnect", focus: form) { [weak self] in
            guard let self else { return }
            try turnOffLinearSync(with: workspace)
            try shell?.linearKeys?.deleteKey(for: workspace)
            relinkLinear(workspace)
        }
    }

    /// Reads with the keys as they are now; an answer to an older one is dropped.
    private func relinkLinear(_ workspace: String) {
        linear.asking?.cancel()
        shell?.linearFailures[workspace] = nil
        linear.choosing?.cancel()
        (linear.asking, linear.choosing, linear.checking, linear.next) = (nil, nil, nil, .distantPast)
        (linear.troubles, linear.refusals) = ([:], [:])
        readLinear()
        render()
    }
}
