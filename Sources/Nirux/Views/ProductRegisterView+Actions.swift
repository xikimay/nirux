import AppKit

extension ProductRegisterView {
    /// `whole`: what Nirux noted of the work since counts too.
    func change(_ item: Item, whole: Bool = false, _ apply: (inout ProductRegister) throws -> Void) throws {
        let saved = try store.update { register in
            guard let latest = register.item(item.id), whole ? latest.course == item.course : !latest.isRewritten(since: item) else {
                throw ProductRegister.Problem("This task changed. Reopen Product and review the current brief.")
            }
            try apply(&register)
        }
        show(saved, selecting: item.id)
    }

    func cyclePriority(_ item: Item) {
        guard !item.isClosed else { return }
        do {
            try change(item) { try $0.record(.priority(to: item.brief.priority.next), on: item.id, at: Date()) }
        } catch { shell?.showToast(error.localizedDescription, tone: .error) }
    }

    /// The brief the Lead proposed becomes the user's.
    func take(_ item: Item) {
        do {
            try change(item) { try $0.record(.taken, on: item.id, at: Date()) }
        } catch { shell?.showToast(error.localizedDescription, tone: .error) }
    }

    func today(_ item: Item) {
        guard day != nil, !item.isClosed, day?.line(item.dayID) == nil else { return }
        do {
            try shell?.planProduct(item, in: space.id, at: Date())
            refreshSessions(force: true)
        } catch { shell?.showToast(error.localizedDescription, tone: .error) }
    }

    func delegate(_ item: Item) {
        guard let shell, shell.activeProfileID == space.id else { return }
        if let line = shell.planLine(item.dayID, inSpace: space.id), line.canBecomeTask, !line.isChecked {
            if let reason = shell.startTask(fromPlanLine: line.id, inSpace: space.id) {
                shell.showToast(reason, tone: .error)
            }
            return
        }
        do {
            let product = try shell.productDelegation(for: item.id, inSpace: space.id, from: nil)
            shell.showNewPanel(spaceID: space.id)?.prefill(product.current, planLine: nil, product: product)
        } catch { shell.showToast(error.localizedDescription, tone: .error) }
    }

    func edit(_ item: Item?, link: Bool = false) {
        guard item?.isClosed != true else { return }
        let brief = item?.brief ?? .init(title: "")
        let form = ProductForm()
        let title = form.field("Title", brief.title)
        let detail = form.text("Brief", brief.detail)
        let criteria = form.text("Delivery criteria  ·  one per line", brief.criteriaText)
        let priorities = ProductRegister.Priority.allCases
        let priority = form.popup("Priority", priorities.map { $0.rawValue.capitalized })
        priority.selectItem(at: priorities.firstIndex(of: brief.priority) ?? 1)
        let facts: [ProductTask.Criterion.Means?] = [nil, .merged]
            + (brief.fact == .nightly || item.map(canWaitForANightly) == true ? [.nightly] : [])
        let fact = form.popup("Before delivery, also wait for", facts.map { $0 == nil ? "Nothing else" : $0 == .merged ? "The merge" : "A nightly" })
        fact.selectItem(at: facts.firstIndex(of: brief.fact) ?? 0)
        let linear = form.field("Linear issue link  ·  optional, stored locally", brief.linearURL)
        present(form, title: item == nil ? "New product task" : "Edit \(item?.reference ?? "")",
                action: item == nil ? "Create" : "Save", focus: link ? linear : title) { [weak self] in
            guard let self else { return }
            var updated = ProductRegister.Brief(
                title: title.stringValue, detail: detail.string, criteria: brief.criteria,
                priority: priorities[priority.indexOfSelectedItem], linearURL: linear.stringValue
            )
            updated.setCriteria(from: criteria.string)
            updated.fact = facts[fact.indexOfSelectedItem]
            if let item {
                try change(item) { try $0.edit(item.id, brief: updated, at: Date()) }
            } else {
                let id = UUID()
                let saved = try store.update { try $0.add(updated, id: id, at: Date()) }
                show(saved, selecting: id)
            }
        }
    }

    func linkSession(_ item: Item) {
        guard let shell, !item.isClosed else { return }
        let linked = Set(item.sessions.map(\.id))
        let candidates = shell.productSessions(in: space.id).filter { !linked.contains($0.id) }
        guard !candidates.isEmpty else { return shell.showToast("No other session to link in this space.") }
        let form = ProductForm()
        let choices = candidates.map { session in
            let owners = register.tasks(ofSession: session.id).map(\.reference)
            return ([session.title, String(session.id.prefix(8))] + owners).joined(separator: "  ·  ")
        }
        let popup = form.popup("Session", ["Choose a session"] + choices)
        present(form, title: "Link a session to \(item.reference)", action: "Link", focus: popup) { [weak self] in
            guard let self, let shell = self.shell, let selected = candidates[safe: popup.indexOfSelectedItem - 1] else {
                throw ProductRegister.Problem("Choose a session.")
            }
            show(try shell.associateProduct([selected.id], with: item.id, in: space.id, by: .user), selecting: item.id)
        }
    }

    func reply(_ question: SidebarMissionQuestion, in id: String) {
        let form = ProductForm()
        let reply = form.text("Your answer", "")
        present(form, title: "Reply to \(sessions[id]?.title ?? "session")", message: question.text, action: "Send", focus: reply) {
            [weak self] in
            guard let self, let shell, shell.workspaces.contains(where: { $0.id == id && $0.profileID == space.id && !$0.isClosing })
            else { return }
            switch shell.replyToThreadQuestion(question.questionID, in: id, text: reply.string) {
            case .noLongerOpen: shell.showToast("This question is no longer open.")
            case .retry: throw ProductRegister.Problem("The answer couldn’t be sent. Check the message and try again.")
            case .sent: shell.updateSidebar()
            }
        }
    }

    func prerequisites(_ item: Item) {
        let form = ProductForm()
        let candidates = register.items.filter { $0.id != item.id }
        guard !candidates.isEmpty else {
            shell?.showToast("Create another task in this space first.")
            return
        }
        let choices = candidates.map {
            (item.prerequisites.contains($0.id) ? "Remove " : "Add ") + "\($0.reference)  ·  \($0.brief.title)"
        }
        let menu = form.popup("Task to deliver first", choices)
        present(form, title: "Prerequisites for \(item.reference)", action: "Apply", focus: menu) { [weak self] in
            let id = candidates[menu.indexOfSelectedItem].id
            let ids = item.prerequisites.contains(id) ? item.prerequisites.filter { $0 != id } : item.prerequisites + [id]
            try self?.change(item) { try $0.record(.after(tasks: ids), on: item.id, at: Date()) }
        }
    }

    private func ready(_ item: Item) throws {
        if shell?.startingPlanLines.contains(.init(spaceID: space.id, id: item.dayID)) == true
            || item.launches.contains(where: { shell?.startingProductSessions.contains($0.workspace) == true }) {
            throw ProductRegister.Problem("A session is starting for this task. Wait for it to open.")
        }
        if waiting(item) { throw ProductRegister.Problem("Reply to the open question before verification.") }
        if let first = register.outstanding(for: item).first { throw ProductRegister.Problem("Deliver \(first.reference) first.") }
    }

    /// Refuses once when the task changed under the open form, and says how: the next try speaks for what it says.
    private func confirm(_ read: inout Item) throws {
        try ready(read)
        guard let latest = register.item(read.id), latest.course != read.course else { return }
        let news = latest.course.dropFirst(read.course.count).map(\.story)
        read = latest
        throw ProductRegister.Problem("Since you opened this:\n\(news.joined(separator: "\n"))\n\nConfirm again if it still holds.")
    }

    func verify(_ item: Item) {
        guard !item.isClosed else { return history(item) }
        guard item.isEngaged else { return take(item) }
        if let link = item.sessions.first(where: { sessions[$0.id]?.question != nil }), let question = sessions[link.id]?.question {
            return reply(question, in: link.id)
        }
        if let first = register.outstanding(for: item).first {
            return show(register, selecting: first.id)
        }
        if item.isProven { return deliver(item) }
        guard let criterion = item.unchecked else {
            if item.awaited == nil { edit(item) } else { shell?.showToast(reading(item).phrase) }
            return
        }
        var read = item
        let form = ProductForm()
        let outcome = form.popup("Result", ["Choose a result", "Passed", "Failed"])
        let note = form.text("What did you observe?", "")
        let build = form.field("Build  ·  optional", "")
        let device = form.field("Device  ·  optional", "")
        present(form, title: "Verify \(item.reference)", message: criterion.text, action: "Record", focus: outcome) { [weak self] in
            try self?.confirm(&read)
            guard outcome.indexOfSelectedItem > 0 else { throw ProductRegister.Problem("Choose Passed or Failed.") }
            let seen = ProductTask.Witness(note: note.string, build: build.stringValue, device: device.stringValue)
            try self?.change(read, whole: true) {
                try $0.record(.checked(criterion: criterion.text, passed: outcome.indexOfSelectedItem == 1, seen: seen), on: item.id, at: Date())
            }
        }
    }

    func drop(_ item: Item) {
        let form = ProductForm()
        let why = form.field("Why", "")
        let message = "\(item.brief.title)\n\nIt moves to the end of the list and keeps its history. You can reopen it."
        present(form, title: "Drop \(item.reference)", message: message, action: "Drop", focus: why) { [weak self] in
            try self?.change(item) { try $0.record(.dropped(why: why.stringValue), on: item.id, at: Date()) }
        }
    }

    func reopen(_ item: Item) {
        let form = ProductForm()
        let why = form.field("Why", "")
        let message = item.isDropped ? "It comes back with its checks." : "Its criteria are checked again before another delivery."
        present(form, title: "Reopen \(item.reference)", message: message, action: "Reopen", focus: why) { [weak self] in
            try self?.change(item) { try $0.record(.reopened(why: why.stringValue), on: item.id, at: Date()) }
        }
    }

    func deliver(_ item: Item) {
        guard item.isProven, !item.isClosed else { return }
        let form = ProductForm()
        let release = form.field("Release or destination", "")
        let proofs = item.brief.criteria.map { [$0.text, item.verdict(on: $0)?.seen.note].compactMap { $0 }.joined(separator: "\n") }
        let left = item.pullRequests.filter { $0.standing == .open }.map { "#\($0.number) is still open." }
            + item.sessions.compactMap { sessions[$0.id]?.standing }.filter { $0.state == .working }.map { "\($0.title) is still working." }
        let message = (proofs + [left.joined(separator: "\n"), "Confirm this has shipped. This closes the brief and keeps its proof."])
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        var read = item
        present(form, title: "Deliver \(item.reference)", message: message, action: "Mark delivered", focus: release) { [weak self] in
            try self?.confirm(&read)
            try self?.change(read, whole: true) { try $0.record(.delivered(version: release.stringValue), on: item.id, at: Date()) }
        }
    }

    func thread(_ session: ProductRegister.Session) {
        shell?.readTaskThread(workspaceID: session.id, spaceID: space.id, render: { events, context in
            TaskThread.summary(events, title: session.title, context: context)
        }) { [weak self] summary in
            guard let self, shell?.productRegister === self, let window, window.attachedSheet == nil else { return }
            guard let summary else {
                shell?.showToast("No saved thread for this session.")
                return
            }
            let alert = NSAlert()
            alert.messageText = session.title
            let form = ProductForm()
            form.text("Session history", summary, height: 270).isEditable = false
            alert.accessoryView = form
            alert.addButton(withTitle: "Done")
            alert.beginSheetModal(for: window)
        }
    }

    func history(_ item: Item) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "\(item.reference)  ·  History"
        alert.informativeText = item.delivery.map { "\($0.version)  ·  \($0.date.formatted())" } ?? item.brief.title
        let events = item.events.reversed().map { [$0.when?.formatted(), $0.story].compactMap { $0 }.joined(separator: "\n") }
        let form = ProductForm()
        form.text("Newest first", events.joined(separator: "\n\n"), height: 224).isEditable = false
        alert.accessoryView = form
        alert.addButton(withTitle: "Done")
        alert.beginSheetModal(for: window)
    }

    func present(
        _ form: ProductForm, title: String, message: String = "", action: String, focus: NSView,
        error: String? = nil, submit: @escaping () throws -> Void
    ) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = [message, error].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        alert.accessoryView = form
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = focus
        alert.beginSheetModal(for: window) { [weak self] result in
            guard let self, shell?.productRegister === self else { return }
            guard result == .alertFirstButtonReturn else { return takeFocus() }
            do {
                try submit()
                takeFocus()
            } catch {
                // Still attached here, it would keep the form from opening again.
                alert.window.orderOut(nil)
                present(form, title: title, message: message, action: action, focus: focus, error: error.localizedDescription, submit: submit)
            }
        }
    }
}

final class ProductForm: NSView {
    override var isFlipped: Bool { true }
    private let width: CGFloat = 365

    private func add(_ input: NSView, title: String, height: CGFloat) {
        let y = bounds.height
        let label = NSTextField(labelWithString: title)
        label.font = Theme.Font.bodyMedium
        label.textColor = Theme.Color.textSecondary
        label.frame = NSRect(x: 0, y: y, width: width, height: 17)
        input.frame = NSRect(x: 0, y: y + 20, width: width, height: height)
        input.setAccessibilityLabel(title)
        setFrameSize(NSSize(width: width, height: input.frame.maxY + 10))
        addSubview(label)
        addSubview(input)
    }

    func field(_ title: String, _ value: String) -> NSTextField {
        let field = NSTextField(string: value)
        add(field, title: title, height: 24)
        return field
    }

    func secret(_ title: String) -> NSSecureTextField {
        let field = NSSecureTextField(string: "")
        add(field, title: title, height: 24)
        return field
    }

    func text(_ title: String, _ value: String, height: CGFloat = 65) -> NSTextView {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        add(scroll, title: title, height: height)
        let text = scroll.documentView as! NSTextView
        text.setAccessibilityLabel(title)
        text.isRichText = false
        text.font = Theme.Font.body
        text.textContainerInset = NSSize(width: 4, height: 5)
        text.string = value
        return text
    }

    func popup(_ title: String, _ choices: [String]) -> NSPopUpButton {
        let popup = NSPopUpButton()
        popup.addItems(withTitles: choices)
        add(popup, title: title, height: 24)
        return popup
    }
}
