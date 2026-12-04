import AppKit

// MARK: - Writing in the day plan (docs/design/plan.md)

extension SidebarView {
    /// A line being written into the plan: a to-do at the end of the plan or of a feature, a step of the line above, or
    /// a feature.
    struct PlanComposer: Hashable {
        enum Kind: Hashable { case toDo, feature }

        var kind: Kind
        /// Nil: at the end of the plan.
        var featureID: String?
        /// The line it is a step of.
        var under: String?
        /// The space on screen when the field opened: the line goes there (nil: a sidebar that lists no space).
        var spaceID: String?
    }

    /// What the field held: nothing, a line now in the plan, or a line Nirux refused, still in the field.
    enum Typed { case nothing, added(String), refused }

    /// The "+" of the Tasks header without the day plan.
    func newTaskPressed() {
        onNewWorkspace?()
    }

    /// The "+" of the Tasks header with the day plan: a menu of New Task…, New To-Do and New Feature.
    func addToPlanPressed() {
        guard let button = planAddButton else { return }
        addToPlanMenu().popUp(positioning: nil, at: NSPoint(x: button.frame.minX, y: button.frame.minY), in: contentDocumentView)
    }

    func addToPlanMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "New Task…", action: #selector(newTaskFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "New To-Do", action: #selector(newToDoFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "New Feature", action: #selector(newFeatureFromMenu), keyEquivalent: "")
        menu.items.forEach { $0.target = self }
        return menu
    }

    @objc private func newTaskFromMenu() { newTaskPressed() }
    @objc private func newToDoFromMenu() { compose(PlanComposer(kind: .toDo)) }
    @objc private func newFeatureFromMenu() { compose(PlanComposer(kind: .feature)) }

    /// Shows the field, in view and with the keyboard; in a folded feature, opens it. What the field shows goes into
    /// the plan first: refused, it stays there. A refused line waiting in another space comes along as its text.
    func compose(_ composer: PlanComposer) {
        if shownComposer != nil, case .refused = addTyped() { return revealField() }
        var composer = composer
        composer.spaceID = shownSpaceID
        if let id = composer.featureID { featureFold = FeatureFold(open: id, onScreen: onScreenTaskID) }
        planComposer = composer
        renderNow()
        revealField()
    }

    private func revealField() {
        window?.makeFirstResponder(planField)
        contentDocumentView.scrollToVisible(planField.frame)
    }

    /// The space the sidebar shows.
    var shownSpaceID: String? { lastProfiles.first(where: \.isActive)?.id }

    /// The composer the field shows: in the space on screen, the list open on its plan, at its place as the plan has
    /// it now (a feature or a line that went leaves it at the end of the plan, or a to-do).
    var shownComposer: PlanComposer? {
        guard isExpanded, let plan, var composer = planComposer, composer.spaceID == shownSpaceID else { return nil }
        if let id = composer.featureID, plan.line(id) == nil { composer.featureID = nil }
        if let id = composer.under, plan.line(id) == nil { composer.under = nil }
        return composer
    }

    /// The field goes, and what it held: `finishComposing` adds it first.
    func endComposing() {
        guard planComposer != nil else { return }
        planComposer = nil
        planField.stringValue = ""
        renderNow()
    }

    /// The field can't stay (the list folds, another space or no plan shows): what was typed goes into the plan and
    /// the field goes at the next render, the keyboard back where the user types. Refused, the line waits in the field
    /// until it shows again.
    func finishComposing() {
        guard planComposer != nil else { return }
        let hadKeyboard = planField.currentEditor() != nil
        switch addTyped() {
        case .refused: break
        case .nothing, .added:
            planComposer = nil
            planField.stringValue = ""
        }
        if hadKeyboard { onPlanFieldEnded?() }
    }

    /// What the field holds goes into the plan, where the field shows it (else where it opened), and leaves the field.
    @discardableResult
    func addTyped() -> Typed {
        guard let composer = shownComposer ?? planComposer else { return .nothing }
        let title = planField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            planField.stringValue = ""
            return .nothing
        }
        guard let id = onAddPlanLine?(composer, title) else { return .refused }
        planField.stringValue = ""
        return .added(id)
    }

    /// The line a step written in the field goes under: the nearest row above the field, in its place, that has one.
    func lineAbove() -> String? {
        guard let plan else { return nil }
        let rows = planRows(activeTaskInfos, leadRow: !leadInfos.isEmpty).plan
        guard let field = rows.firstIndex(where: { if case .composer = $0 { true } else { false } }),
              case .composer(_, let inFeature) = rows[field]
        else { return nil }
        for row in rows[..<field].reversed() {
            switch row {
            case .plan(.feature):
                return nil
            case .plan(.line(let line, let isNested)), .plan(.planned(let line, let isNested, _)):
                return isNested == inFeature ? line.id : nil
            case .workspace(let info):
                guard info.inFeature == inFeature else { return nil }
                // A sub-task with no line of its own: its task's, above it.
                if let line = plan.line(ofWorkspace: info.id) { return line.id }
            case .plan(.completed), .plan(.leadLine), .composer:
                continue
            }
        }
        return nil
    }

    /// The field's row, where `buildPlanRows` meets it.
    func placePlanField(_ composer: PlanComposer, inFeature: Bool, top: CGFloat) -> CGFloat {
        let height = SidebarPlanRowRenderer.lineHeight
        let rowY = top - height
        let indent = inFeature ? SidebarExpandedMetrics.nestIndent : 0
        let isStep = composer.under != nil
        // Where the rows it goes among have their mark and their title: a step's under its line's title.
        let markSize: CGFloat = isStep ? 10 : 12
        let markX = isStep ? SidebarExpandedMetrics.textX + indent : SidebarExpandedMetrics.markCenterX - markSize / 2 + indent
        let mark = SidebarPlanMark(kind: isStep ? .step : .todo, isChecked: false)
        mark.frame = NSRect(x: markX, y: rowY + (height - markSize) / 2, width: markSize, height: markSize)
        if composer.kind == .toDo { addExpandedView(mark) }
        let x = isStep ? mark.frame.maxX + Theme.Space.sm : SidebarExpandedMetrics.textX + indent
        let maxX = listWidth - SidebarExpandedMetrics.workspaceInsetX - SidebarExpandedMetrics.cardPaddingX
        planField.frame = NSRect(x: x, y: rowY + 1, width: max(0, maxX - x), height: height - 2)
        let placeholder = switch (composer.kind, isStep) {
        case (.feature, _): "New feature"
        case (.toDo, false): "New to-do · Tab: a step"
        case (.toDo, true): "New step · Shift-Tab: a to-do"
        }
        // A new one ends the field's editing and starts it again.
        if planField.placeholderString != placeholder { planField.placeholderString = placeholder }
        if planField.superview !== contentDocumentView { contentDocumentView.addSubview(planField) }
        return rowY
    }

    /// A line's right-click menu: Make It a Task… for a to-do, a Lead line or a step, and Delete.
    func planLineMenu(_ id: String) -> NSMenu? {
        guard let line = plan?.line(id) else { return nil }
        let menu = NSMenu()
        if line.canBecomeTask, !line.isPlanned, !line.isChecked {
            menu.addClosureItem(title: "Make It a Task…") { [weak self] in self?.onStartTaskFromLine?(id) }
        }
        menu.addClosureItem(title: "Delete") { [weak self] in self?.onDeletePlanLine?(id) }
        return menu
    }

    func makePlanField() -> NSTextField {
        let field = NSTextField()
        field.font = Theme.Font.body
        field.textColor = Theme.Color.textPrimary
        field.isBordered = false
        field.drawsBackground = false
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        field.setAccessibilityLabel("New line of the day plan")
        return field
    }
}

extension SidebarView: NSTextFieldDelegate {
    /// Return adds the line, Tab makes it a step of the line above, Shift-Tab a to-do again, Escape ends.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === planField, var composer = shownComposer else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            switch addTyped() {
            case .nothing:
                endComposing()
                onPlanFieldEnded?()
            case .refused: NSSound.beep()
            case .added(let id) where composer.kind == .feature: compose(PlanComposer(kind: .toDo, featureID: id))
            case .added: renderNow()
            }
        case #selector(NSResponder.insertTab(_:)) where composer.kind == .toDo && composer.under == nil:
            guard let above = lineAbove() else {
                NSSound.beep()
                return true
            }
            composer.under = above
            planComposer = composer
            renderNow()
        case #selector(NSResponder.insertBacktab(_:)) where composer.under != nil:
            composer.under = nil
            planComposer = composer
            renderNow()
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
            break
        case #selector(NSResponder.cancelOperation(_:)):
            endComposing()
            onPlanFieldEnded?()
        default:
            return false
        }
        return true
    }

    /// Clicked away, once the field has lost the keyboard (a new placeholder ends its editing and starts it again):
    /// what was typed goes into the plan, then the field goes; refused, it stays with its text.
    func controlTextDidEndEditing(_ notification: Notification) {
        guard (notification.object as? NSTextField) === planField else { return }
        DispatchQueue.main.async { @MainActor [weak self] in
            guard let self, shownComposer != nil, planField.currentEditor() == nil else { return }
            if case .refused = addTyped() { return }
            endComposing()
        }
    }
}
