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
            paragraph("Proposed by \(proposal.brick.proposedBy ?? "an agent") on \(Self.day(proposal.proposedAt)). No agent gets it until you validate it.")
        case .brick(_, let brick, let status):
            paragraph(brick.sentence, font: Theme.Font.display, color: Theme.Color.textPrimary, after: 14)
            if let reason = status.reason {
                paragraph(reason, color: status.standing == .proofBroke ? Theme.Color.error : Theme.Color.textSecondary, after: 14)
            }
            if let standing = status.standing, standing != .stands { buttons([(.reconfirm, .primary)]) }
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
                // A file opens in the task in front.
                let path = shell?.activeWorkspace == nil ? nil : proof.path
                let mark = state.mark(ofProof: place)
                let row = ProductChoice(selected: false, frame: NSRect(x: 12, y: y, width: body + 16, height: 40))
                row.text.label(mark.sign, NSRect(x: 8, y: 4, width: 14, height: 16), color: mark.color)
                let text = row.text.label(proof.label, NSRect(x: 26, y: 4, width: body - 18, height: 34),
                                          color: path == nil ? Theme.Color.textPrimary : Theme.Color.accent, wrap: true)
                row.frame.size.height = text.frame.maxY + 4
                row.toolTip = proof.isRechecked ? "Checked again when the base branch moves" : "It was true then: not checked again"
                row.setAccessibilityLabel([proof.label, mark.word].joined(separator: ", "))
                row.isEnabled = path != nil
                row.choose = { [weak self] in path.map { self?.open($0, of: brick) } }
                page.addSubview(row)
                y = row.frame.maxY
            }
            if !card.isProposal, let expiry = brick.expiry(state) {
                paragraph("No check can contradict it: agents get it until \(Self.day(expiry)), then you say whether it still holds.")
            }
            links("On top of it", bricks.loaded.resting(on: card.id))
            links("Under it", brick.restsOn ?? [])
            links("Replaces", brick.replaces.map { [$0] } ?? [])
            links("Replaced by", state.replacedBy.map { [$0] } ?? [])
            heading("Agents")
            let opening = "get it when they open \(Self.list(brick.scope.paths))\(brick.macOS == nil ? "" : ", until the next macOS")."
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

    private func open(_ path: String, of brick: KnowledgeBrick) {
        guard let shell, let folder = SpaceKnowledge.anchor(key: brick.scope.anchor)?.folder else { return }
        shell.dismissKnowledge()
        shell.openInEditorColumn(path: URL(fileURLWithPath: folder).appendingPathComponent(path).path)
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
