import AppKit

extension NiruxShellView {
    func showProductRegister() {
        if let productRegister { return productRegister.takeFocus() }
        guard let space = profiles.first(where: { $0.id == activeProfileID }),
              let store = ProductRegister.Store(spaceID: space.id) else { return }
        closeSpacePlan(going: nil, animated: false)
        do {
            let view = try ProductRegisterView(
                shell: self, space: space, store: store, selection: productSelections[space.id] ?? .init()
            )
            productRegister = view
            indexPullRequests(view.register, in: space.id)
            syncTerminalOcclusion()
            refreshSidebarNavigation()
            addSubview(view, positioned: .above, relativeTo: viewport)
            view.takeFocus()
        } catch {
            showToast(error.localizedDescription, tone: .error)
        }
    }

    func dismissProductIfStale() {
        guard let productRegister else { return }
        if productRegister.space.id != activeProfileID || productRegister.origin != activeWorkspace?.id {
            dismissProduct(restoreFocus: false)
        }
    }

    func dismissProduct(restoreFocus: Bool = true) {
        guard let view = productRegister else { return }
        view.rememberDraft()
        if profiles.contains(where: { $0.id == view.space.id }) { productSelections[view.space.id] = view.selection }
        productRegister = nil
        syncTerminalOcclusion()
        refreshSidebarNavigation()
        view.removeFromSuperview()
        if restoreFocus { focusActiveTerminal(in: window) }
    }

    func planProduct(_ item: ProductRegister.Item, in spaceID: String, at date: Date) throws {
        guard let store = planStore(ofSpace: spaceID) else { throw ProductRegister.Problem(Self.dayPlanIsOff) }
        try item.requireTaken()
        try updatePlanShown(store, inSpace: spaceID) { plan in
            guard plan.line(item.dayID) == nil else { return }
            let source = Plan.Source(name: "Product", why: item.reference)
            let line = Plan.Line(
                id: item.dayID, kind: .todo, title: item.brief.title, by: .user, at: date.timeIntervalSince1970,
                source: source, detail: item.delegationDetail
            )
            try plan.add(line, to: .top)
        }
    }

    func productDelegation(for id: UUID, inSpace spaceID: String, from line: Plan.Line?) throws -> ProductRegister.Delegation {
        guard let store = ProductRegister.Store(spaceID: spaceID) else {
            throw ProductRegister.Problem("Can't read Product in this space.")
        }
        return try store.load().delegation(for: id, from: line, includingProposal: true)
    }

    func chooseProductText(_ product: ProductRegister.Delegation, draft: String? = nil) -> String? {
        var choices = [(label: "Current Product brief", action: "Use Current Brief", text: product.current)]
        if let draft, draft != product.current {
            choices.append(("Your draft", "Keep Draft", draft))
        }
        if let planned = product.planned, planned != product.current, planned != draft {
            choices.append(("Day plan", draft == nil ? "Keep Plan Text" : "Use Plan Text", planned))
        }
        guard choices.count > 1 else { return product.current }
        let alert = NSAlert()
        alert.messageText = draft == nil ? "\(product.reference) differs from the day plan" : "\(product.reference) or the day plan changed"
        alert.informativeText = "Choose the text for the task. The day plan stays as written."
        let form = ProductForm()
        for choice in choices {
            form.text(choice.label, choice.text, height: 90).isEditable = false
            let button = alert.addButton(withTitle: choice.action)
            if let draft { button.keyEquivalent = choice.text == draft ? "\r" : "" }
        }
        alert.accessoryView = form
        alert.addButton(withTitle: "Cancel")
        let index = runModal(alert).rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return choices[safe: index]?.text
    }

    private func reloadProduct(_ id: UUID, inSpace spaceID: String, lineID: String?) throws -> ProductRegister.Delegation {
        let line = try lineID.map { lineID in
            guard let line = planLine(lineID, inSpace: spaceID), line.canBecomeTask, !line.isChecked else {
                throw ProductRegister.Problem("This Product line is no longer available in the day plan.")
            }
            return line
        }
        return try productDelegation(for: id, inSpace: spaceID, from: line)
    }

    func reviewProduct(in panel: NewTaskPanel, previous: ProductRegister.Delegation) throws -> Bool {
        let latest = try reloadProduct(previous.id, inSpace: panel.space.id, lineID: panel.planLine)
        guard latest != previous else { return true }
        if let text = chooseProductText(latest, draft: panel.descriptionView.string) {
            panel.prefill(text, planLine: panel.planLine, product: latest)
        }
        // The register can change again during the choice. Start always checks the reviewed version.
        return false
    }

    /// `request` with what the sessions before noted on its product task, if it has one. Refused when Product or the day
    /// plan changed since the sheet showed them.
    func briefed(_ request: NewTask.Request) throws -> NewTask.Request {
        if let launch = request.productStart {
            if request.startedByLead {
                guard leadStartsTasksWithoutAsking(spaceID: request.projectID),
                      leadWorkspace(inSpace: request.projectID)?.id == request.reportsTo?.workspaceID else {
                    throw ProductRegister.Problem("The Lead or start permission changed. Retry this launch.")
                }
            }
            let register = try productStore(ofSpace: request.projectID).load()
            let task = try register.checked(launch)
            if task.sessions.contains(where: { $0.id == launch.workspace }) {
                throw ProductRegister.Problem("This launch already has a session.")
            }
            var briefed = request
            briefed.briefing = task.startBriefing
            return briefed
        }
        if let parent = request.parentWorkspaceID, request.product == nil, request.planLine == nil {
            guard workspaces.contains(where: { $0.id == parent && $0.profileID == request.projectID && !$0.isClosing }) else {
                throw ProductRegister.Problem("The parent task left this space.")
            }
            let register = try productStore(ofSpace: request.projectID).load()
            let tasks = register.tasks(ofSession: parent).filter { !$0.isClosed }
            guard tasks.count <= 1 else { throw ProductRegister.Problem("Several Product requests share the parent. Choose one in Product.") }
            var child = request
            child.inheritedProduct = tasks.first?.id
            child.briefing = tasks.first?.startBriefing
            return child
        }
        guard let id = request.product?.id ?? request.planLine.flatMap(ProductRegister.Item.productID(forDayID:)) else { return request }
        let latest = try reloadProduct(id, inSpace: request.projectID, lineID: request.planLine)
        guard latest == request.product else {
            throw ProductRegister.Problem("Product or the day plan changed. Review the brief before starting.")
        }
        var briefed = request
        briefed.briefing = try ProductRegister.Store(spaceID: request.projectID)?.load().item(id)?.briefing
        return briefed
    }

    func recordProductStart(_ workspaceID: String, title: String, task: UUID, in spaceID: String) throws {
        guard workspaces.contains(where: { $0.id == workspaceID && $0.profileID == spaceID && !$0.isLead && !$0.isClosing }) else {
            throw ProductRegister.Problem("The session left this space.")
        }
        let saved = try productStore(ofSpace: spaceID).update {
            try $0.started(.init(id: workspaceID, title: title), on: task, at: Date())
        }
        indexPullRequests(saved, in: spaceID)
        if let view = productRegister, view.space.id == spaceID {
            view.accept(saved)
            view.refreshSessions(force: true)
        }
    }

    func resumeProduct(_ record: AgentSessionRecord, in workspace: WorkspaceState) {
        guard let old = record.workspaceID, old != workspace.id, !workspace.isLead, !workspace.startedOutsideNirux,
              let source = sessionLedger.locatedSession(agent: record.agent, sessionID: record.sessionID),
              source.spaceID == workspace.profileID, source.record.workspaceID == old else { return }
        do {
            let register = try productStore(ofSpace: source.spaceID).load()
            let from = register.tasks(ofSession: old).filter { !$0.isClosed }
            guard let task = from.first else { return }
            let current = register.tasks(ofSession: workspace.id)
            guard !current.contains(where: { $0.id == task.id }) else { return }
            guard from.count == 1, current.isEmpty else {
                return showToast("Choose which task to link in Product.")
            }
            try recordProductStart(workspace.id, title: workspace.title, task: task.id, in: source.spaceID)
        } catch { showToast(error.localizedDescription, tone: .error) }
    }

    func restoreProductStarts() {
        for space in profiles {
            guard let store = ProductRegister.Store(spaceID: space.id), let saved = try? store.load() else { continue }
            indexPullRequests(saved, in: space.id)
            for task in saved.items where !task.isClosed {
                for launch in task.launches where !task.sessions.contains(where: { $0.id == launch.workspace }) {
                    if let workspace = workspaces.first(where: { $0.id == launch.workspace && $0.profileID == space.id && !$0.isWaitingTask }) {
                        do { try recordProductStart(launch.workspace, title: workspace.title, task: task.id, in: space.id) }
                        catch { showToast(error.localizedDescription, tone: .error) }
                    }
                }
            }
        }
    }
}

private extension ProductTask {
    var startBriefing: String? {
        (["Product \(reference) · \(delegation)"] + [briefing].compactMap { $0 }).joined(separator: "\n\n")
    }
}
