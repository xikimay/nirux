import AppKit

// What Linear says of the issues linked here, read with a key the user gives. Nothing it says moves a task.
extension ProductRegisterView {
    struct LinearSight {
        static let interval: TimeInterval = 60

        var readings = LinearReadings()
        /// The workspaces a key opens.
        var connected: Set<String> = []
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
        var isRefusedKey: Bool { retry == .distantFuture }

        init(_ error: any Error, at date: Date) {
            words = ProductRegisterView.words(for: error)
            retry = switch error {
            case LinearClient.Failure.keyRefused: .distantFuture
            // Linear counts by the hour.
            case LinearClient.Failure.rateLimited(let wait): date.addingTimeInterval(min(wait ?? LinearSight.interval, 3600))
            default: date
            }
        }
    }

    /// The open tasks linked to one workspace.
    private struct LinearAsk: Sendable {
        let workspace: String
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
                        case .notFound, .answered, .unreadable: found[item.id] = .failure(failure)
                        case .keyRefused, .rateLimited, .unavailable: throw failure
                        }
                    }
                }
            }
            return found
        }
    }

    private typealias LinearAnswer = [UUID: Result<LinearIssue, LinearClient.Failure>]

    private var linearCopy: URL { store.fileURL.deletingLastPathComponent().appendingPathComponent("linear.json") }

    func readLinear(at date: Date = Date()) {
        guard let shell, let keys = shell.linearKeys, linear.asking == nil, date >= linear.next,
              linear.next == .distantPast || shell.sideEffects.appIsActive() else { return }
        if linear.next == .distantPast {
            (linear.readings, linear.sync) = (LinearReadings(contentsOf: linearCopy), LinearSync(contentsOf: linearSyncFile))
        }
        linear.next = date.addingTimeInterval(LinearSight.interval)
        let linked = Dictionary(grouping: register.items.filter { $0.brief.linear != nil }) { $0.brief.linear?.workspace ?? "" }
        let connected = Set(linked.keys.filter(keys.hasKey))
        if connected != linear.connected {
            linear.connected = connected
            render()
        }
        let asks = linear.connected.filter { shell.linearFailures[$0].map { $0.retry <= date } ?? true }.sorted().compactMap { workspace -> LinearAsk? in
            // A link that led nowhere is asked about again only once Product reopens or a link changes.
            let items = linked[workspace, default: []].filter {
                $0.isClosed ? linearStep($0) != .none : $0.issue != nil || linear.troubles[$0.id] == nil
            }
            return items.isEmpty ? nil : LinearAsk(workspace: workspace, items: items)
        }
        guard !asks.isEmpty else { return }
        linear.asking = Task { [weak self, transport = shell.linearTransport] in
            var answers: [(LinearAsk, Result<LinearAnswer, any Error>)] = []
            for ask in asks {
                do { answers.append((ask, .success(try await ask.answer(keys, transport)))) } catch { answers.append((ask, .failure(error))) }
            }
            guard !Task.isCancelled, let self else { return }
            linear.asking = nil
            take(answers, at: Date())
        }
    }

    private func take(_ answers: [(LinearAsk, Result<LinearAnswer, any Error>)], at date: Date) {
        guard let shell else { return }
        let shown = (register, selected.map(linearLines), linearConflicts)
        for case (let ask, .failure(let error)) in answers { shell.linearFailures[ask.workspace] = LinearFailure(error, at: date) }
        guard shell.productRegister === self else { return }
        var read: [UUID] = []
        for case (let ask, .success(let found)) in answers {
            shell.linearFailures[ask.workspace] = nil
            for asked in ask.items {
                guard let item = register.item(asked.id), let link = item.brief.linear, link == asked.brief.linear,
                      let answer = found[item.id] else { continue }
                do {
                    try follow(answer.get(), through: link, for: item, at: date)
                    linear.troubles[item.id] = nil
                    read.append(item.id)
                } catch { linear.troubles[item.id] = Self.words(for: error) }
            }
        }
        let issues = Set(register.items.compactMap(\.issue?.id))
        linear.readings.issues = linear.readings.issues.filter { issues.contains($0.key) }
        try? linear.readings.write(to: linearCopy)
        linear.sync.keep(issues)
        tellLinear(of: read)
        if shown != (register, selected.map(linearLines), linearConflicts) { rebuild(reveal: false) }
    }

    private func follow(_ issue: LinearIssue, through link: LinearLink, for item: Item, at date: Date) throws {
        var read = register
        try read.identify(item.id, as: issue, through: link, at: date)
        if read != register { accept(try store.update { try $0.identify(item.id, as: issue, through: link, at: date) }) }
        linear.readings.issues[issue.id] = .init(issue: issue, date: date)
    }

    /// The issue's section in the sheet; where it ends.
    func drawLinear(_ item: Item, at top: CGFloat, width: CGFloat) -> CGFloat {
        guard let shell, shell.linearKeys != nil, let workspace = item.brief.linear?.workspace else { return top }
        let page = inspector.page
        let connected = linear.connected.contains(workspace) && shell.linearFailures[workspace]?.isRefusedKey != true
        page.label("Linear", NSRect(x: 20, y: top + 4, width: width - 190, height: 18), font: Theme.Font.bodyEmphasized)
        page.button(connected ? "Disconnect…" : "Connect…", NSRect(x: width - 111, y: top, width: 96, height: 22), small: true) { [weak self] in
            connected ? self?.disconnectLinear(workspace) : self?.connectLinear(workspace)
        }.isEnabled = linear.checking != workspace
        let end = linearLines(item).reduce(top + 30) { y, line in
            page.label(line, NSRect(x: 20, y: y, width: width - 42, height: 200), color: Theme.Color.textSecondary, wrap: true).frame.maxY + 6
        }
        return (connected ? drawLinearStatus(item, at: end, width: width) : end) + 8
    }

    /// The issue as last read, then what keeps Nirux from reading it now.
    private func linearLines(_ item: Item) -> [String] {
        let workspace = item.brief.linear?.workspace ?? ""
        let reading = item.issue.flatMap { linear.readings.issues[$0.id] }
        let trouble: String? = if linear.checking == workspace { "Checking the key…" }
            else if let trouble = shell?.linearFailures[workspace]?.words ?? linear.troubles[item.id] { trouble }
            else if !linear.connected.contains(workspace) { "Connect to read its status here." }
            else if reading == nil { item.isClosed ? "Not read: the task is closed." : "Reading…" }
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
        let message = "Nirux forgets this key and what it read in “\(workspace)”, and sends it nothing more. The links stay. If nothing else "
            + "uses the key, revoke it in Linear."
        present(form, title: "Disconnect Linear  ·  \(workspace)", message: message, action: "Disconnect", focus: form) { [weak self] in
            guard let self else { return }
            try shell?.linearKeys?.deleteKey(for: workspace)
            linear.readings.issues = linear.readings.issues.filter { LinearLink($0.value.issue.url)?.workspace != workspace }
            try linear.readings.write(to: linearCopy)
            linear.sync.turnOff(workspace: workspace)
            try linear.sync.write(to: linearSyncFile)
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
