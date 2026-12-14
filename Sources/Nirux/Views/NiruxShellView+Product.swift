import AppKit

extension ProductRegister.Store {
    init?(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) {
        guard let folder = SpaceBrief.directory(spaceID: spaceID, stateDirectory: stateDirectory) else { return nil }
        self.init(fileURL: folder.appendingPathComponent("product.json"))
    }
}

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

    func attachProductSession(_ workspaceID: String, to id: UUID, in spaceID: String) {
        guard let workspace = workspaces.first(where: { $0.id == workspaceID && !$0.isClosing }),
              workspace.profileID == spaceID, !workspace.isLead, let store = ProductRegister.Store(spaceID: spaceID) else {
            showToast("Link a session from the same space.", tone: .error)
            return
        }
        do {
            let saved = try store.update { try $0.attach(.init(id: workspaceID, title: workspace.title), to: id) }
            if let productRegister, productRegister.space.id == spaceID {
                productRegister.show(saved, selecting: id)
            }
        } catch {
            showToast(error.localizedDescription, tone: .error)
        }
    }
}
