import AppKit

extension KnowledgeView {
    /// All there is to say of a brick, what it needs from the user first.
    func drawInspector(_ card: Bricks.Card, in bricks: Bricks, x: CGFloat, width: CGFloat, bottom: CGFloat) {
        content.fill(NSRect(x: x, y: 52, width: width, height: bottom - 52), Theme.Color.base)
        content.fill(NSRect(x: x, y: 52, width: 1, height: bottom - 52), Theme.Color.line)
        let w = inspector.prepare(NSRect(x: x + 1, y: 52, width: width - 1, height: max(1, bottom - 52)))
        let page = inspector.page
        let body = w - 40
        var y: CGFloat = 20

        func paragraph(_ text: String, font: NSFont = Theme.Font.body, color: NSColor = Theme.Color.textSecondary, after: CGFloat = 10) {
            y = page.label(text, NSRect(x: 20, y: y, width: body, height: 2000), font: font, color: color, wrap: true).frame.maxY + after
        }
        func heading(_ title: String, _ detail: String = "") {
            y += 8
            page.label(title, NSRect(x: 20, y: y, width: body, height: 17), font: Theme.Font.bodyEmphasized, color: Theme.Color.textSecondary)
            page.label(detail, NSRect(x: 20 + body * 0.35, y: y + 1, width: body * 0.65, height: 16), font: Theme.Font.caption,
                       color: Theme.Color.textSecondary, alignment: .right)
            y += 24
        }
        func buttons(_ decisions: [(NiruxShellView.BrickDecision, NiruxButton.Kind)]) {
            var x: CGFloat = 20
            for (decision, kind) in decisions {
                let button = page.button(decision.title, NSRect(x: x, y: y, width: 96, height: 24), kind: kind) { [weak self] in
                    self?.decide(decision, on: card)
                }
                button.isEnabled = !isDeciding && bricks.loaded.readOnlyReason == nil
                x += 104
            }
            y += 38
        }
        func said(_ decision: String, _ press: @escaping () -> Void) {
            let button = page.button(decision, NSRect(x: 20, y: y, width: 104, height: 24), kind: .secondary, action: press)
            button.isEnabled = !isDeciding && bricks.loaded.readOnlyReason == nil
            y += 38
        }
        func links(_ title: String, _ ids: [String]) {
            guard !ids.isEmpty else { return }
            heading(title)
            for id in ids {
                let row = ProductChoice(selected: false, frame: NSRect(x: 12, y: y, width: body + 16, height: 24))
                let linked = bricks.loaded.bricks[id]
                let name = row.text.label(linked?.title ?? id, NSRect(x: 8, y: 4, width: body, height: 16), font: Theme.Font.bodyMedium)
                let start = min(ceil(name.intrinsicContentSize.width), body) + 16
                let standing = bricks.status(of: id)?.standing
                let state = standing.map { $0 == .stands ? linked?.sentence ?? "" : $0.word } ?? "Retired"
                row.text.label(state, NSRect(x: start, y: 4, width: max(0, body + 8 - start), height: 16),
                               color: standing == .proofBroke ? Theme.Color.error : Theme.Color.textSecondary)
                row.setAccessibilityLabel([linked?.title ?? id, state].joined(separator: ", "))
                row.isEnabled = linked != nil
                row.choose = { [weak self] in self?.select(id) }
                page.addSubview(row)
                y += 26
            }
        }

        let state = bricks.loaded.state(of: card.id)
        let (word, color): (String, NSColor) = switch card {
        case .proposal: ("To validate", Theme.Color.accent)
        case .brick(_, _, let status): status.standing.map { ($0.word, $0.color) } ?? ("Retired", Theme.Color.textSecondary)
        case .flag(let flag): (flag.kind.word, Theme.Color.textSecondary)
        }
        page.label(card.title, NSRect(x: 20, y: y, width: body - 90, height: 17), font: Theme.Font.bodyEmphasized, color: Theme.Color.textSecondary)
        page.label(word, NSRect(x: 20 + body - 90, y: y, width: 90, height: 17), font: Theme.Font.bodyEmphasized, color: color, alignment: .right)
        y += 26

        switch card {
        case .proposal(let proposal):
            paragraph(proposal.brick.sentence, font: Theme.Font.display, color: Theme.Color.textPrimary, after: 14)
            buttons([(.validate, .primary), (.dismiss, .secondary)])
            let agent = proposal.brick.proposedBy ?? "An agent"
            paragraph(proposal.isRequested == true
                ? "\(agent.capitalizedFirst) says you asked for it on \(Self.day(proposal.proposedAt)), but Nirux can’t tell that you typed it. "
                    + "No agent gets it until you validate it."
                : "Proposed by \(agent == "An agent" ? "an agent" : agent) on \(Self.day(proposal.proposedAt)). No agent gets it until you validate it.")
        case .brick(_, let brick, let status):
            paragraph(brick.sentence, font: Theme.Font.display, color: Theme.Color.textPrimary, after: 14)
            if let reason = status.reason {
                paragraph(reason, color: status.standing == .proofBroke ? Theme.Color.error : Theme.Color.textSecondary, after: 14)
            }
            if let standing = status.standing, standing != .stands { buttons([(.reconfirm, .primary)]) }
            if status.standing != nil, brick.scope.isSpace { said("It Changed…") { [weak self] in self?.askWhatChanged(card.id, brick) } }
        case .flag(let flag):
            paragraph(flag.text, font: Theme.Font.display, color: Theme.Color.textPrimary, after: 14)
            if let evidence = flag.evidence { paragraph("Seen in \(evidence)") }
            paragraph(flag.kind == .environment
                ? "Said by an agent on \(Self.day(flag.time)). It fixes nothing: fix it or ask the Lead to, then dismiss it."
                : "Said by an agent on \(Self.day(flag.time)). It changes no brick: ask the Lead for one if it is worth keeping.", after: 14)
            buttons([(.dismissFlag, .secondary)])
        }

        if let brick = card.brick {
            heading("Proof", state.checkedTip.map { "checked at \($0.prefix(7)), \(Self.day(state.checkedAt ?? 0))" } ?? "")
            for (place, proof) in brick.proofs.enumerated() {
                let open = opening(proof, of: brick)
                let mark = state.mark(of: proof, at: place)
                let row = ProductChoice(selected: false, frame: NSRect(x: 12, y: y, width: body + 16, height: 40))
                let text = row.text.label(proof.statement, NSRect(x: 8, y: 4, width: body, height: 200),
                                          color: open == nil ? Theme.Color.textPrimary : Theme.Color.accent, wrap: true)
                let word = [mark.word, proof.day].compactMap(\.self).joined(separator: ", ")
                row.text.label(word, NSRect(x: 8, y: text.frame.maxY + 1, width: body, height: 15), font: Theme.Font.caption, color: mark.color)
                row.frame.size.height = text.frame.maxY + 20
                row.toolTip = proof.isRechecked ? "Checked again when the base branch moves" : "It was true then: not checked again"
                row.setAccessibilityLabel([proof.statement, word].joined(separator: ", "))
                row.isEnabled = open != nil
                row.choose = { open?() }
                page.addSubview(row)
                y = row.frame.maxY
            }
            y += 6
            if !card.isProposal, let expiry = brick.expiry(state) {
                paragraph("No check can contradict it: agents get it until \(Self.day(expiry)), then you say whether it still holds.")
            }
            links("On top of it", bricks.loaded.resting(on: card.id))
            links("Under it", brick.restsOn ?? [])
            links("Replaces", brick.replaces.map { [$0] } ?? [])
            links("Replaced by", state.replacedBy.map { [$0] } ?? [])
            heading("Agents")
            let leavesOut = if case .brick(_, _, .open) = card { !bricks.givenAtStart.contains(card.id) } else { false }
            let opening = brick.scope.isSpace ? "\(leavesOut ? "find" : "get it as they start, or find") it when they search this space’s knowledge."
                    + (leavesOut ? " Newer facts fill what an agent gets as it starts." : "")
                : "get it when they open \(Self.list(brick.scope.paths))\(brick.macOS == nil ? "" : ", until the next macOS")."
            switch card {
            case _ where !bricks.serves: paragraph("They get none of this space’s bricks: its switch is off (Space Settings › Defaults).")
            case .brick(_, _, .open): paragraph("They " + opening)
            case .brick(_, _, .closed): paragraph("They no longer get it.")
            case .brick: paragraph("None gets it for now. Once it holds again, they " + opening)
            case .proposal, .flag: paragraph("Once validated, they " + opening)
            }
            if case .brick(let id, _, let status) = card {
                let reach = bricks.reach[id] ?? .init()
                paragraph(reach.tasks == 0 ? "It hasn’t reached a task yet." : "It reached \(reach.tasks) task\(reach.tasks == 1 ? "" : "s")"
                    + (reach.corrections == 0 ? "." : "; you corrected the agent after it in \(reach.corrections)."))
                for flag in bricks.flags.filter({ $0.brick == id && $0.time > (state.reconfirmedAt ?? 0) }).suffix(3) {
                    paragraph("\(flag.kind.word), said an agent on \(Self.day(flag.time)): \(flag.text)")
                }
                if status.standing != nil {
                    page.fill(NSRect(x: 20, y: y + 8, width: body, height: 1), Theme.Color.line)
                    y += 24
                    buttons([(.retire, .secondary)])
                    let rests = bricks.loaded.resting(on: id).isEmpty ? "" : ", and what rests on it waits for you"
                    paragraph("Agents stop getting it\(rests).", font: Theme.Font.caption, color: Theme.Color.textSecondary)
                }
            }
        }
        inspector.finish(height: y + 20)
    }

    /// What a press on a proof opens: a file in the task in front, or the copy kept.
    private func opening(_ proof: Proof, of brick: KnowledgeBrick) -> (() -> Void)? {
        guard let shell else { return nil }
        if case .document(_, let sha256) = proof {
            guard let copy = SpaceKnowledge.store(spaceID: space.id)?.document(sha256) else { return nil }
            return { [weak shell] in shell?.sideEffects.openURL(copy) }
        }
        guard shell.activeWorkspace != nil, let path = proof.path,
              let folder = SpaceKnowledge.anchor(key: brick.scope.anchor)?.folder else { return nil }
        return { [weak shell] in
            shell?.dismissKnowledge()
            shell?.openInEditorColumn(path: URL(fileURLWithPath: folder).appendingPathComponent(path).path)
        }
    }

    private static func day(_ time: TimeInterval) -> String {
        Date(timeIntervalSince1970: time).formatted(.dateTime.month(.abbreviated).day())
    }

    /// The first three, then how many more.
    private static func list(_ paths: [String]) -> String {
        let names = paths.prefix(3).map { ($0 as NSString).lastPathComponent.contains("*") ? $0 : ($0 as NSString).lastPathComponent }
        return names.joined(separator: ", ") + (paths.count > 3 ? " and \(paths.count - 3) more" : "")
    }
}
