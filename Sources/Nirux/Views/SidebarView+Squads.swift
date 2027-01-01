import AppKit

final class SidebarSquadButton: NSButton {
    enum Purpose: Equatable {
        case fold, open, member(String), budget, form
    }

    let purpose: Purpose
    var onPress: (() -> Void)?

    init(_ purpose: Purpose, label: String, frame: NSRect) {
        self.purpose = purpose
        super.init(frame: frame)
        title = ""
        isBordered = false
        isTransparent = purpose != .fold && purpose != .form
        setAccessibilityLabel(label)
        toolTip = label
        target = self
        action = #selector(press)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // The title shares the card's click, drag and context menu.
    override func hitTest(_ point: NSPoint) -> NSView? { purpose == .open ? nil : super.hitTest(point) }
    override var canBecomeKeyView: Bool { window != nil && !isHiddenOrHasHiddenAncestor }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, onPress != nil else { return false }
        press()
        return true
    }

    @objc private func press() { onPress?() }
    override func keyDown(with event: NSEvent) {
        if event.isReturn || event.keyCode == 49 {
            if !event.isARepeat { press() }
        } else { super.keyDown(with: event) }
    }
}

extension SidebarView {
    func wireSquadControls(in views: [NSView], row: WorkspaceInfo) {
        guard row.squad != nil || row.isResident else { return }
        let id = row.id
        for case let button as SidebarSquadButton in views {
            button.identifier = .init("squad.\(id).\(button.purpose)")
            if button.purpose == .open, row.isResident && row.squadMember == nil {
                button.setAccessibilityCustomActions(squadActions(for: id))
            }
            button.onPress = { [weak self, weak button] in
                guard let self, let button else { return }
                switch button.purpose {
                case .fold: onFoldSquad?(id)
                case .open:
                    if let index = currentIndex(ofWorkspace: id) { clickRow(index) }
                case .member(let uuid): onOpenSquad?(id, uuid)
                case .budget:
                    press(SidebarOfferClick(workspaceID: id, action: nil), under: button)
                case .form: break
                }
            }
        }
    }

    func openSquadRow(_ id: String) -> Bool {
        if squads.owners.contains(id) {
            onOpenSquad?(id, nil)
        } else if let member = squads.keptMember(id) {
            onOpenSquad?(member.owner, member.seat.agentUUID)
        } else { return false }
        return true
    }

    func squadActions(for id: String) -> [NSAccessibilityCustomAction] {
        let label = squadSelection.contains(id) ? "Deselect for Squad" : "Select for Squad"
        let choose = NSAccessibilityCustomAction(name: label) { [weak self] in
            guard let self, squads.residents.contains(where: { $0.id == id }) else { return false }
            toggleSquadSelection(id)
            return true
        }
        let add = squads.groups.compactMap { group -> NSAccessibilityCustomAction? in
            guard let squad = group.squad, squad.members.count < Squad.sizes.upperBound else { return nil }
            let owner = group.id
            return NSAccessibilityCustomAction(name: "Add to \(group.title)…") { [weak self] in
                guard let self, squads.owners.contains(owner) else { return false }
                onProposeMember?(id, owner)
                return true
            }
        }
        return [choose] + add
    }

    func clearSquadSelection() {
        guard !squadSelection.isEmpty else { return }
        squadSelection.removeAll()
        renderIfChanged()
    }

    func toggleSquadSelection(_ id: String) {
        guard squads.residents.contains(where: { $0.id == id }) else { return }
        if squadSelection.remove(id) == nil {
            guard squadSelection.count < Squad.sizes.upperBound else { return showToast("A squad has at most 8 agents") }
            squadSelection.insert(id)
        }
        renderIfChanged()
    }

    func addSquadActions(to menu: NSMenu, row: WorkspaceInfo) {
        let id = row.id
        if let squad = row.squad {
            menu.addClosureItem(title: "Open Shared Thread") { [weak self] in self?.onOpenSquad?(id, nil) }
            menu.addClosureItem(title: squad.folded ? "Expand Squad" : "Collapse Squad") { [weak self] in self?.onFoldSquad?(id) }
        } else if let owner = squads.parent[id] {
            menu.addClosureItem(title: "Back to Shared Thread") { [weak self] in self?.onOpenSquad?(owner, nil) }
        } else if squads.residents.contains(where: { $0.id == id }) {
            let selected = squadSelection.contains(id)
            menu.addClosureItem(title: selected ? "Deselect for Squad" : "Select for Squad") { [weak self] in self?.toggleSquadSelection(id) }
            let ids = squadSelection.union([id])
            menu.addClosureItem(title: ids.count > 1 ? "New Squad with \(ids.count) Agents…" : "New Squad with This Agent…") { [weak self] in
                self?.onFormSquad?(Array(ids))
            }.isEnabled = ids.count <= Squad.sizes.upperBound
            let groups = squads.groups.filter { $0.squad != nil }
            if !groups.isEmpty {
                let add = menu.addClosureItem(title: "Add to Squad") {}
                let submenu = NSMenu()
                for group in groups {
                    let owner = group.id
                    submenu.addClosureItem(title: group.title + "…") { [weak self] in
                        self?.onProposeMember?(id, owner)
                    }.isEnabled = (group.squad?.members.count ?? 0) < Squad.sizes.upperBound
                }
                add.submenu = submenu
            }
        } else { return }
        menu.addItem(.separator())
    }

    func showSquadSelection(beside plus: NSRect) {
        guard !squadSelection.isEmpty else { return }
        let count = squadSelection.count
        let frame = NSRect(x: plus.minX - 120, y: plus.minY, width: 112, height: plus.height)
        let button = SidebarSquadButton(.form, label: "New Squad with \(count) selected", frame: frame)
        button.identifier = .init("squad.form")
        button.attributedTitle = NSAttributedString(string: "New Squad (\(count))…", attributes: [
            .font: Theme.Font.bodyMedium, .foregroundColor: Theme.SidebarColor.accent
        ])
        button.onPress = { [weak self] in
            guard let self else { return }
            onFormSquad?(Array(squadSelection))
        }
        addExpandedView(button)
    }
}
