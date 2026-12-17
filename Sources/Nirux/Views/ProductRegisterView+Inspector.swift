import AppKit

extension ProductRegisterView {
    func drawInspector(_ item: Item, x: CGFloat, width: CGFloat, bottom: CGFloat) {
        content.fill(NSRect(x: x, y: 52, width: width, height: bottom - 52), Theme.Color.base)
        content.fill(NSRect(x: x, y: 52, width: 1, height: bottom - 52), Theme.Color.line)
        let foot = drawCriterion(item, x: x, width: width, bottom: bottom)
        let w = inspector.prepare(NSRect(x: x + 1, y: 52, width: width - 1, height: max(1, foot - 52)))
        let page = inspector.page
        let body = w - 42
        let editable = !item.isClosed
        page.label(item.reference, NSRect(x: 20, y: 24, width: 50, height: 17), font: Theme.Font.mono, color: Theme.Color.textSecondary)
        page.button(item.brief.priority.rawValue.capitalized + (editable ? " ↕" : ""), NSRect(x: 68, y: 18, width: 84, height: 24)) {
            [weak self] in self?.cyclePriority(item)
        }.isEnabled = editable
        if let key = item.issue?.key ?? item.brief.linearKey, let link = URL(string: item.issue?.url ?? item.brief.linearURL) {
            page.button("↗  \(key)", NSRect(x: w - 134, y: 18, width: 116, height: 24)) { [weak self] in
                self?.shell?.sideEffects.openURL(link)
            }.toolTip = link.absoluteString
        } else if editable {
            page.button("Link Linear…", NSRect(x: w - 126, y: 18, width: 110, height: 24)) { [weak self] in self?.edit(item, link: true) }
        }
        var y: CGFloat = 58
        func paragraph(_ text: String, font: NSFont = Theme.Font.body, color: NSColor = Theme.Color.textSecondary) {
            let field = page.label(text, NSRect(x: 20, y: y, width: body, height: 2000), font: font, color: color, wrap: true)
            y = field.frame.maxY + 10
        }
        paragraph(item.brief.title, font: Theme.Font.display, color: Theme.Color.textPrimary)
        if !item.brief.detail.isEmpty { paragraph(item.brief.detail) }
        let tint = item.isDropped ? Theme.Color.textSecondary : editable ? Theme.Color.accent : Theme.Color.success
        page.label(item.isDropped ? "Dropped" : item.stage.title, NSRect(x: 20, y: y + 5, width: body - 140, height: 18),
                   font: Theme.Font.bodyEmphasized, color: tint)
        if editable {
            page.button("Edit…", NSRect(x: w - 84, y: y, width: 68, height: 24)) { [weak self] in self?.edit(item) }
            page.button("Drop…", NSRect(x: w - 152, y: y, width: 68, height: 24)) { [weak self] in self?.drop(item) }
        } else {
            page.button("Reopen…", NSRect(x: w - 100, y: y, width: 84, height: 24)) { [weak self] in self?.reopen(item) }
        }
        y += 40
        let reading = reading(item)
        let clock = item.delivery?.date.formatted() ?? reading.since.map(Self.clock)
        if !item.isDropped, !waiting(item) {
            paragraph([reading.phrase, clock].compactMap { $0 }.joined(separator: "  ·  "), font: Theme.Font.bodyEmphasized,
                      color: Self.tone(of: reading.state))
        }
        if let check = item.check {
            paragraph((check.passed ? "Passed" : "Failed") + "  ·  " + check.date.formatted(), font: Theme.Font.captionEmphasized,
                      color: check.passed ? Theme.Color.success : Theme.Color.error)
            paragraph([check.seen.note, check.seen.build, check.seen.device].filter { !$0.isEmpty }.joined(separator: "  ·  "),
                      color: Theme.Color.textPrimary)
        }
        if item.brief.criteria.count > 1 {
            for criterion in item.brief.criteria {
                let holds = item.holds(criterion)
                let failed = item.verdict(on: criterion)?.passed == false
                paragraph((holds ? "✓  " : failed ? "✗  " : "○  ") + criterion.text,
                          color: holds ? Theme.Color.success : failed ? Theme.Color.error : Theme.Color.textSecondary)
            }
        }
        page.button("History  ·  \(item.events.count)", NSRect(x: 14, y: y, width: 110, height: 24)) { [weak self] in self?.history(item) }
        if item.canUndoLinks {
            page.button("Undo links", NSRect(x: w - 112, y: y, width: 96, height: 24)) { [weak self] in
                guard let self else { return }
                do { try change(item) { try $0.undoLinks(on: item.id, at: Date()) } }
                catch { shell?.showToast(error.localizedDescription, tone: .error) }
            }
        }
        y += 37
        let waitingOn = register.outstanding(for: item)
        let following = register.items.filter { $0.prerequisites.contains(item.id) }
        if editable {
            page.button("Prerequisites  ·  \(item.prerequisites.count)", NSRect(x: 14, y: y, width: 140, height: 22), small: true) {
                [weak self] in self?.prerequisites(item)
            }
            if item.isEngaged && item.sessions.isEmpty && item.check == nil && item.unchecked != nil {
                page.button("Verify myself…", NSRect(x: w - 134, y: y, width: 120, height: 22), small: true) {
                    [weak self] in self?.verify(item)
                }
            }
            y += 30
        }
        for other in waitingOn + following {
            let prefix = item.prerequisites.contains(other.id) ? "After" : "Unlocks"
            let button = page.button("\(prefix)  \(other.reference)  ·  \(other.brief.title)",
                                     NSRect(x: 20, y: y, width: body, height: 24), kind: .secondary) { [weak self] in
                guard let self else { return }
                show(register, selecting: other.id)
                inspector.page.scroll(.zero)
            }
            button.lineBreakMode = .byTruncatingTail
            button.toolTip = other.brief.title
            y += 30
        }
        for linked in item.sessions {
            guard let session = sessions[linked.id] else { continue }
            if let question = session.question {
                paragraph("\(session.title) needs your answer", font: Theme.Font.bodyEmphasized, color: Theme.Color.accent)
                paragraph(question.text, color: Theme.Color.textPrimary)
                page.button("Reply…", NSRect(x: 20, y: y, width: 92, height: 24), kind: .primary) {
                    [weak self] in self?.reply(question, in: linked.id)
                }
                y += 40
            } else if let blocker = session.blocker, !blocker.isEmpty {
                paragraph("\(session.title)  ·  \(blocker)", color: Theme.Color.textPrimary)
            }
        }
        page.fill(NSRect(x: 20, y: y, width: body, height: 1), Theme.Color.line)
        y += 16
        page.label("Sessions   \(item.sessions.count)", NSRect(x: 20, y: y + 4, width: body - 150, height: 18), font: Theme.Font.bodyEmphasized)
        if editable {
            page.button("Link…", NSRect(x: w - 162, y: y, width: 58, height: 22), small: true) { [weak self] in self?.linkSession(item) }
            page.button("+ Delegate", NSRect(x: w - 101, y: y, width: 86, height: 22), small: true) { [weak self] in self?.delegate(item) }
        }
        y += 34
        if item.sessions.isEmpty {
            paragraph("Link an existing session or start one with this brief.")
        }
        if editable {
            for suggestion in item.suggestions {
                let others = register.tasks(ofSession: suggestion.id).map(\.reference)
                paragraph((["Suggested", suggestion.title, String(suggestion.id.prefix(8))] + others).joined(separator: "  ·  "))
                page.button("Link", NSRect(x: 20, y: y, width: 76, height: 22), kind: .secondary, small: true) { [weak self] in
                    guard let self, let shell else { return }
                    do {
                        let saved = try shell.associateProduct([suggestion.id], with: item.id, in: space.id, by: .user)
                        show(saved, selecting: item.id)
                    } catch { shell.showToast(error.localizedDescription, tone: .error) }
                }
                page.button("Dismiss", NSRect(x: 100, y: y, width: 80, height: 22), small: true) { [weak self] in
                    guard let self else { return }
                    do { try change(item) { try $0.record(.declined(session: suggestion.id), on: item.id, at: Date()) } }
                    catch { shell?.showToast(error.localizedDescription, tone: .error) }
                }
                y += 30
            }
        }
        for link in item.sessions.reversed() {
            let task = sessions[link.id]
            let title = task?.title ?? link.title
            let pin = item.sessions.count > 1 ? task?.terminal : nil
            page.label(title, NSRect(x: 20, y: y + 5, width: body - (pin == nil ? 94 : 144), height: 19), font: Theme.Font.bodyMedium)
            if let pin {
                let pinned = selection.pinned == pin
                page.button(pinned ? "Unpin" : "Pin", NSRect(x: w - 152, y: y + 2, width: 52, height: 20), small: true) { [weak self] in
                    self?.selection.pinned = pinned ? nil : pin
                    self?.render()
                }
            }
            if let task {
                page.button(task.question == nil ? "Open" : "Waiting", NSRect(x: w - 98, y: y, width: 80, height: 24), kind: .secondary) {
                    [weak self] in
                    guard let self, sessions[link.id] != nil else { return }
                    if let target = task.terminal { openTerminal(target) } else { shell?.focusWorkspace(id: link.id) }
                }
            } else {
                page.button("Closed  ›", NSRect(x: w - 98, y: y, width: 80, height: 24)) { [weak self] in self?.thread(link) }
                    .toolTip = "Read the archived session"
            }
            y += 31
        }
        y += 7
        y = drawEvidence(item, at: y, width: body)
        y = drawLinear(item, at: y, width: w)
        if shell?.showsBoard(inSpace: space.id) == true {
            page.button("GitHub Board  ›", NSRect(x: w - 144, y: y, width: 128, height: 24)) { [weak self] in self?.shell?.openProjectBoard() }
            y += 30
        }
        inspector.finish(height: y + 18)
    }

    private func drawCriterion(_ item: Item, x: CGFloat, width: CGFloat, bottom: CGFloat) -> CGFloat {
        let asked = item.unchecked ?? item.awaited ?? item.brief.criteria.last
        let foot = bottom - (bounds.height < 500 ? 104 : 135)
        let inner = width - 40
        content.fill(NSRect(x: x, y: foot, width: width, height: bottom - foot), Theme.Color.surface)
        content.fill(NSRect(x: x, y: foot, width: width, height: 1), Theme.Color.lineStrong)
        let proven = item.brief.criteria.count(where: item.holds)
        let title = item.brief.criteria.count > 1 ? "Delivery criteria  ·  \(proven) of \(item.brief.criteria.count)" : "Delivery criterion"
        content.label(title, NSRect(x: x + 20, y: foot + 13, width: inner - 100, height: 17), font: Theme.Font.bodyEmphasized)
        let verdict: (word: String, color: NSColor) = if item.check?.passed == false {
            ("Failed", Theme.Color.error)
        } else if item.isProven {
            ("Verified", Theme.Color.success)
        } else {
            (item.awaited == nil ? "Unverified" : "Waiting", Theme.Color.textSecondary)
        }
        content.label(verdict.word, NSRect(x: x + width - 110, y: foot + 13, width: 90, height: 17), font: Theme.Font.caption,
                      color: verdict.color, alignment: .right)
        content.label(asked?.text ?? "Add a criterion before delivery.",
                      NSRect(x: x + 20, y: foot + 36, width: inner, height: bottom - foot - 82),
                      color: asked == nil ? Theme.Color.textSecondary : Theme.Color.textPrimary, wrap: true)
        let planned = day?.line(item.dayID) != nil
        let showToday = day != nil && !item.isClosed && item.isEngaged
        let half = floor((inner - 8) / 2)
        if showToday {
            let button = content.button(planned ? "✓  Today" : "Today", NSRect(x: x + 20, y: bottom - 39, width: half, height: 25),
                                        kind: .secondary) { [weak self] in self?.today(item) }
            button.isEnabled = !planned
        }
        let blocked = waiting(item) || !register.outstanding(for: item).isEmpty
        let action: (title: String, run: (() -> Void)?)
        if item.isClosed {
            action = (item.isDropped ? "View history" : "View proof", { [weak self] in self?.history(item) })
        } else if !item.isEngaged {
            action = ("Take", { [weak self] in self?.take(item) })
        } else if blocked {
            action = (waiting(item) ? "Decision needed" : "Prerequisites", { [weak self] in self?.verify(item) })
        } else if item.isProven {
            action = ("Deliver…", { [weak self] in self?.deliver(item) })
        } else if item.check?.passed != false, item.sessions.isEmpty {
            action = ("Delegate…", { [weak self] in self?.delegate(item) })
        } else if item.awaited != nil {
            action = ("Waiting…", nil)
        } else {
            let title = item.check?.passed == false ? "Retry…" : asked == nil ? "Add criterion…" : "Verify…"
            action = (title, { [weak self] in self?.verify(item) })
        }
        let rect = NSRect(x: x + 20 + (showToday ? half + 8 : 0), y: bottom - 39, width: showToday ? inner - half - 8 : inner, height: 25)
        let button = content.button(action.title, rect, kind: blocked || action.run == nil ? .secondary : .primary) { action.run?() }
        button.isEnabled = action.run != nil
        return foot
    }
}
