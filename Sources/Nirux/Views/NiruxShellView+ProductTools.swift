import AppKit

// MARK: - The product tasks' tools (ProductTools)

extension NiruxShellView {
    func leadProductTool(_ tool: String, _ arguments: [String: Any], in space: WorkspaceProfile, answer: @escaping LeadAnswer) {
        Self.answering(answer) {
            switch tool {
            case ProductTools.readProduct: try productStore(ofSpace: space.id).load().read(arguments)
            case ProductTools.proposeProduct: try writeProduct(inSpace: space.id) { try $0.propose(arguments, id: UUID(), at: Date()) }
            case ProductTools.linkProduct: try linkProduct(arguments, in: space.id)
            default: try writeProduct(inSpace: space.id) { try $0.note(arguments, at: Date()) }
            }
        }
    }

    /// Numbers repeat between spaces: a note asked in one is never written in the next.
    func taskProductNote(_ arguments: [String: Any], from caller: WorkspaceState, askedIn spaceID: String?, answer: @escaping LeadAnswer) {
        Self.answering(answer) {
            guard spaceID == caller.profileID else {
                throw ProductRegister.Problem("Nothing was noted: your session changed space since it asked, and the same number can be "
                    + "another task here. Check with the user which task you work for.")
            }
            return try writeProduct(inSpace: caller.profileID) { try $0.learn(arguments, session: caller.id, at: Date()) }
        }
    }

    /// Product shows the change at once, the selection where it was.
    private func writeProduct(inSpace spaceID: String, _ change: (inout ProductRegister) throws -> String) throws -> String {
        var text = ""
        let saved = try productStore(ofSpace: spaceID).update { text = try change(&$0) }
        if let productRegister, productRegister.space.id == spaceID {
            productRegister.accept(saved)
            productRegister.refreshSessions(force: true)
        }
        return text
    }

    func productStore(ofSpace spaceID: String) throws -> ProductRegister.Store {
        guard let store = ProductRegister.Store(spaceID: spaceID) else { throw ProductRegister.Problem("Can't read Product in this space.") }
        return store
    }

    private static func answering(_ answer: LeadAnswer, _ text: () throws -> String) {
        do { answer(try text(), false) } catch { answer(String(describing: error), true) }
    }
}

extension NiruxShellView {
    func startProductIfRequested(
        _ arguments: [String: Any], in space: String, answer: @escaping LeadAnswer,
        start: (ProductRegister.Start?, @escaping LeadAnswer) -> Void
    ) {
        guard let product = arguments["product"] as? [String: Any] else { return start(nil, answer) }
        do {
            let input = try JSONSerialization.data(withJSONObject: arguments.filter { $0.key != "product" }, options: [.sortedKeys])
            let signature = LocalCheckpoints.digest(input)
            var reservation: ProductRegister.Start?
            let saved = try productStore(ofSpace: space).update { register in
                let launch = try register.reserve(product, signature: signature, taskID: UUID(), workspace: UUID().uuidString, at: Date())
                if let line = LeadTools.string(arguments, "plan_line"), let id = ProductTask.productID(forDayID: line), id != launch.task {
                    throw ProductRegister.Problem("The plan line belongs to another Product request.")
                }
                reservation = launch
            }
            guard let launch = reservation, let task = saved.item(launch.task) else { throw ProductRegister.Problem("Missing launch.") }
            if let view = productRegister, view.space.id == space {
                view.accept(saved)
                view.rebuild(reveal: false)
            }
            let id = launch.workspace
            if let previous = task.sessions.first(where: { $0.id == id }) {
                return answer("\(task.reference) already started “\(previous.title)” [\(id)]. Use a new launch key for another session.", false)
            }
            if let workspace = workspaces.first(where: { $0.id == id }) {
                if workspace.isWaitingTask {
                    return answer("\(task.reference) is already queued [\(id)]. Check list_tasks.", false)
                }
                try recordProductStart(id, title: workspace.title, task: task.id, in: space)
                return answer("\(task.reference) already started “\(workspace.title)” [\(id)].", false)
            }
            _ = try saved.checked(launch)
            if let archived = productSessions(in: space).first(where: { $0.id == id }) {
                _ = try writeProduct(inSpace: space) {
                    try $0.started(archived, on: task.id, at: Date())
                    return ""
                }
                return answer("\(task.reference) already started “\(archived.title)” [\(id)].", false)
            }
            if newTaskPanel?.productStart == launch || startingTaskPanels.contains(where: { $0.productStart == launch })
                || pendingLeadProposals.contains(where: { $0.options.productStart == launch })
                || !startingProductSessions.insert(id).inserted {
                return answer("\(task.reference) already requested this session. Check list_tasks or the New sheet.", false)
            }
            start(launch) { [weak self] text, failed in
                self?.startingProductSessions.remove(id)
                answer("\(task.reference) · \(text)", failed)
            }
        } catch { answer(error.localizedDescription, true) }
    }

    /// The current owner wins over a ledger entry left behind when a workspace moved.
    func productSessions(in space: String) -> [ProductRegister.Session] {
        let open = workspaces.filter { $0.profileID == space && !$0.isLead && !$0.isClosing && !$0.isWaitingTask }
        var result = open.map { ProductRegister.Session(id: $0.id, title: $0.title) }
        var seen = Set(workspaces.map(\.id))
        for record in sessionLedger.sessions(inSpace: space, matching: .init(includesUnprompted: true)) {
            guard let id = record.workspaceID, !id.isEmpty, seen.insert(id).inserted else { continue }
            result.append(.init(id: id, title: record.workspaceTitle ?? record.name ?? id))
        }
        return result
    }

    func associateProduct(_ ids: [String], with task: UUID, in space: String, by author: ProductTask.Author, suggest: Bool = false) throws -> ProductRegister {
        try productStore(ofSpace: space).update { register in
            let candidates = productSessions(in: space)
            let links = try ids.map { id in
                guard let session = candidates.first(where: { $0.id == id }) else {
                    throw ProductRegister.Problem("Choose a session ID from this space. Call link_product without arguments to list them.")
                }
                return session
            }
            try register.associate(links, on: task, by: author, suggest: suggest, at: Date())
        }
    }

    private func linkProduct(_ arguments: [String: Any], in space: String) throws -> String {
        if arguments.isEmpty {
            let history = productHistory(in: space)
            let rows = productSessions(in: space).map { session in
                let urls = Set(history[session.id]?.map(\.url) ?? []).sorted()
                return (["[\(session.id)] \(MissionPromptText.quoted(session.title))"] + urls).joined(separator: " ")
            }
            return rows.isEmpty ? "No sessions in this space." : rows.joined(separator: "\n")
        }
        guard let ids = arguments["sessions"] as? [String], let reference = LeadTools.string(arguments, "task"),
              let item = try productStore(ofSpace: space).load().items.first(where: { $0.reference == reference }) else {
            throw ProductRegister.Problem("Provide task (P-3) and sessions (IDs from link_product).")
        }
        guard arguments["suggest"] == nil || arguments["suggest"] is Bool else { throw ProductRegister.Problem("suggest must be a boolean.") }
        let saved = try associateProduct(ids, with: item.id, in: space, by: .lead, suggest: arguments["suggest"] as? Bool ?? false)
        if let view = productRegister, view.space.id == space {
            view.accept(saved)
            if view.lookUps.next != .distantFuture { view.lookUps.next = .distantPast }
            view.refreshSessions(force: true)
        }
        if saved.item(item.id)?.suggestions.contains(where: { ids.contains($0.id) }) == true {
            return "Suggested on \(item.reference). The user chooses in Product. No sessions were linked."
        }
        return "Linked to \(item.reference). Undo links in Product."
    }
}
