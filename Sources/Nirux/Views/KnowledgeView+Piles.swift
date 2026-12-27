import AppKit

/// A brick as a block to choose.
final class BrickBlock: ProductChoice {
    struct Look {
        /// Nil: closed, or proposed.
        var standing: BrickStanding?
        /// In the selected brick's pile.
        var isLit = false
    }

    private let look: Look
    private var isHovered = false

    init(_ label: String, look: Look, selected: Bool, frame: NSRect) {
        self.look = look
        super.init(selected: selected, frame: frame)
        toolTip = label
        setAccessibilityLabel(label)
    }

    required init?(coder: NSCoder) { nil }

    override func paint(hover: Bool) {
        isHovered = hover
        needsDisplay = true
    }

    private var isBroken: Bool { look.standing == .proofBroke }
    private var tint: NSColor { isBroken ? Theme.Color.error : Theme.Color.accent }

    /// The pointer changes the edge, never this: its text reads on it.
    var fill: NSColor {
        selected ? Theme.Color.tint(tint, 0.34) : isBroken ? Theme.Color.tint(tint, 0.12)
            : look.isLit ? Theme.Color.tint(tint, 0.2) : Theme.Color.raised
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Theme.Radius.chip, yRadius: Theme.Radius.chip)
        fill.setFill()
        path.fill()
        (selected || isBroken ? tint : isHovered ? Theme.Color.textSecondary
            : look.isLit ? tint.withAlphaComponent(0.5) : Theme.Color.lineStrong).setStroke()
        if look.standing == .onHold { path.setLineDash([4, 3], count: 2, phase: 0) }
        path.stroke()
    }
}

extension BrickStanding {
    var word: String {
        switch self {
        case .stands: "Stands"
        case .proofBroke: "Proof broke"
        case .onHold: "On hold"
        }
    }

    var color: NSColor {
        switch self {
        case .stands: Theme.Color.success
        case .proofBroke: Theme.Color.error
        case .onHold: Theme.Color.textSecondary
        }
    }
}

extension BrickState {
    /// What the last check saw of the proof at `place`; an earlier Nirux
    /// kept that one failed, not which.
    func mark(of proof: Proof, at place: Int) -> (word: String, color: NSColor) {
        if failedProofs?.contains(place) == true { return ("not found", Theme.Color.error) }
        let isDoubtful = failedAt != nil && failedProofs == nil && proof.isRechecked
        return (isDoubtful ? "one of these broke" : proof.finding ?? "unknown", Theme.Color.textSecondary)
    }
}

extension Proof {
    /// Where to look, without the text found there.
    var place: String { path.map { ($0 as NSString).lastPathComponent } ?? day ?? label }

    /// The user's words, or what holds the fact.
    var statement: String {
        switch self {
        case .said(let quote, _), .typed(let quote, _): "“\(quote)”"
        case .written: "Your sentence, in Knowledge"
        case .pullRequest, .commit, .file, .text, .test, .page, .document: label
        }
    }

    var day: String? {
        switch self {
        case .said(_, let day), .typed(_, let day), .written(let day): day
        case .pullRequest, .commit, .file, .text, .test, .page, .document: nil
        }
    }

    var path: String? {
        switch self {
        case .file(let path), .text(let path, _), .test(let path, _): path
        case .pullRequest, .commit, .page, .said, .typed, .written, .document: nil
        }
    }
}

extension KnowledgeTally {
    var sentence: String {
        guard tasks > 0 || repeats > 0 else { return "Last 30 days: no task got one of them yet." }
        let again = repeats == 0 ? "You never had to repeat one." : "You had to repeat one \(repeats == 1 ? "once" : "\(repeats) times")."
        return "Last 30 days: \(tasks) task\(tasks == 1 ? "" : "s") got one or more of them. " + again
    }
}

extension KnowledgeView {
    private static let titleHeight: CGFloat = 28
    private static let margin: CGFloat = 20
    private static let minPileWidth: CGFloat = 250

    /// Draws what the search leaves, and returns where the arrows stop.
    func drawList(_ bricks: Bricks, width: CGFloat, bottom: CGFloat) -> [Stop] {
        let w = list.prepare(NSRect(x: 0, y: 52, width: width, height: max(1, bottom - 52)))
        let page = list.page
        let body = w - 2 * Self.margin
        var stops: [Stop] = []
        var y: CGFloat = 18

        func heading(_ title: String, _ detail: String = "") {
            let field = page.label(title, NSRect(x: Self.margin, y: y, width: body, height: 18), font: Theme.Font.bodyEmphasized)
            let start = field.intrinsicContentSize.width + 10
            page.label(detail, NSRect(x: Self.margin + start, y: y, width: max(0, body - start), height: 18), color: Theme.Color.textSecondary)
            y += 28
        }
        func notice(_ text: String, color: NSColor = Theme.Color.textSecondary) {
            y = page.label(text, NSRect(x: Self.margin, y: y, width: body, height: 200), color: color, wrap: true).frame.maxY + 14
        }
        func card(_ row: Row, lines: Int = 1) {
            let frame = block(row, lines: lines, at: NSPoint(x: Self.margin, y: y), width: body)
            stops.append(Stop(ids: [row.id], frame: frame))
            y = frame.maxY + 8
        }
        func fold(_ fold: Fold, _ title: String, _ rows: [Row]) {
            guard !rows.isEmpty else { return }
            let isOpen = selection.unfolded.contains(fold)
            let button = page.button((isOpen ? "⌄  " : "›  ") + title, NSRect(x: Self.margin - 12, y: y, width: body, height: 24)) { [weak self] in
                self?.toggle(fold)
            }
            button.frame.size.width = min(body, button.intrinsicContentSize.width)
            button.setAccessibilityExpanded(isOpen)
            y += 32
            if isOpen { rows.forEach { card($0) } }
        }

        if let reason = bricks.loaded.readOnlyReason { notice(reason, color: Theme.Color.error) }
        let piles = bricks.piles
        if !bricks.serves, !piles.isEmpty { notice("Agents get none of these bricks: this space’s switch is off (Space Settings › Defaults).") }
        let pending = bricks.loaded.pending.map { Row($0.id, $0.brick, state: ("from \($0.brick.proposedBy ?? "an agent")", Theme.Color.textSecondary)) }
        let retired = bricks.retired.map { Row($0.id, $0.brick, state: ("Retired", Theme.Color.textSecondary)) }

        guard selection.query.isEmpty else {
            let standing = piles.flatMap(\.flattened).compactMap { id, standing in
                bricks.loaded.bricks[id].map { Row(id, $0, state: (standing.word, standing.color), look: .init(standing: standing)) }
            }
            let search = FoldedSearch(selection.query.split(whereSeparator: \.isWhitespace).map { ProjectMemory.folded(String($0)) })
            let all = pending + standing + retired
            let found = all.filter { search.matches(ProjectMemory.folded($0.searchText)) }
            heading("Found \(found.count) of \(all.count)")
            found.forEach { card($0) }
            list.finish(height: y + 20)
            return stops
        }

        if !pending.isEmpty {
            heading("To validate", "No agent gets them before you do.")
            pending.forEach { card($0, lines: 3) }
            y += 14
        }
        if !piles.isEmpty {
            let count = piles.reduce(0) { $0 + $1.ids.count }
            heading("\(count) brick\(count == 1 ? "" : "s")", piles.contains { !$0.above.isEmpty } ? "Each rests on the one under it." : "")
            stops += drawPiles(piles, in: bricks, top: y, width: body)
            y = (stops.map(\.frame.maxY).max() ?? y) + 48
            if let tally = bricks.tally { notice(tally.sentence) }
        }
        if pending.isEmpty, piles.isEmpty { y = drawEmpty(width: w, top: y) }
        let flags = bricks.looseFlags.map { flag in
            Row(id: flag.id, title: flag.title, text: flag.text, state: (flag.kind.word, Theme.Color.textSecondary), searchText: "")
        }
        fold(.flags, "\(flags.count) thing\(flags.count == 1 ? "" : "s") agents ran into", flags)
        fold(.retired, "\(retired.count) retired", retired)
        list.finish(height: y + 20)
        return stops
    }

    private func drawEmpty(width: CGFloat, top: CGFloat) -> CGFloat {
        let page = list.page
        page.label("Nothing kept yet", NSRect(x: 20, y: top + 60, width: width - 40, height: 22), font: Theme.Font.display, alignment: .center)
        let textWidth = min(420, width - 40)
        page.label(
            "Tell an agent of this space to keep a fact: it stands here at once, with your words as its proof. What an agent proposes waits here for you.",
            NSRect(x: floor((width - textWidth) / 2), y: top + 90, width: textWidth, height: 60), color: Theme.Color.textSecondary, alignment: .center, wrap: true
        )
        return top + 180
    }

    /// Side by side as many as fit, each row on one ground.
    private func drawPiles(_ piles: [KnowledgePile], in bricks: Bricks, top: CGFloat, width: CGFloat) -> [Stop] {
        let gap: CGFloat = 16
        let columns = max(1, Int((width + gap) / (Self.minPileWidth + gap)))
        let pileWidth = floor((width - gap * CGFloat(columns - 1)) / CGFloat(columns))
        let lit = bricks.restingAll(on: selection.id)
        let titles = [NSAttributedString.Key.font: Theme.Font.body]
        var stops: [Stop] = []
        var y = top
        for start in stride(from: 0, to: piles.count, by: columns) {
            let row = piles[start..<min(start + columns, piles.count)].compactMap { pile in
                bricks.loaded.bricks[pile.id].map { brick in
                    (pile: pile, brick: brick, layout: PileLayout(above: pile, width: pileWidth) { id in
                        ceil(((bricks.loaded.bricks[id]?.title ?? id) as NSString).size(withAttributes: titles).width) + 26
                    }, height: Self.height(of: brick.sentence, width: pileWidth, lines: 3))
                }
            }
            let step = Self.titleHeight + PileLayout.gap
            let ground = y + (row.map { CGFloat($0.layout.layers) * step + $0.height }.max() ?? 0)
            for (column, item) in row.enumerated() {
                let x = Self.margin + CGFloat(column) * (pileWidth + gap)
                let standing = item.pile.standing
                let resting = item.pile.ids.count - 1
                let count = resting == 0 ? "" : resting == 1 ? "1 rests on it" : "\(resting) rest on it"
                let row = Row(
                    item.pile.id, item.brick, state: standing == .stands ? (count, Theme.Color.textSecondary) : (standing.word, standing.color),
                    look: .init(standing: standing, isLit: lit.contains(item.pile.id))
                )
                let bottom = block(row, lines: 3, at: NSPoint(x: x, y: ground - item.height), width: pileWidth)
                stops.append(Stop(ids: [item.pile.id], frame: bottom))
                for above in item.layout.blocks {
                    let frame = NSRect(x: x + above.x, y: bottom.minY - CGFloat(above.layer) * step, width: above.width, height: Self.titleHeight)
                    drawTitle(above, at: frame, in: bricks, lit: lit)
                    stops.append(Stop(ids: above.ids, frame: frame))
                }
                drawGround(item.brick, state: bricks.loaded.state(of: item.pile.id), at: NSPoint(x: x, y: ground), width: pileWidth)
            }
            y = ground + 48
        }
        return stops
    }

    private func drawTitle(_ above: PileLayout.Block, at frame: NSRect, in bricks: Bricks, lit: Set<String>) {
        guard let id = above.ids.first else { return }
        let title = above.foldTitle ?? bricks.loaded.bricks[id]?.title ?? id
        let standing = above.hasBrokenProof ? .proofBroke : above.foldTitle == nil ? bricks.status(of: id)?.standing : .stands
        let label = above.foldTitle == nil ? [title, standing?.word, bricks.loaded.bricks[id]?.sentence].compactMap(\.self).joined(separator: ", ")
            : above.ids.compactMap { bricks.loaded.bricks[$0]?.title }.joined(separator: ", ")
        let view = BrickBlock(
            label, look: .init(standing: standing, isLit: !lit.isDisjoint(with: above.ids)),
            selected: selection.id.map(above.ids.contains) ?? false, frame: frame
        )
        view.text.label(title, NSRect(x: 12, y: 6, width: frame.width - 14, height: 16))
        view.choose = { [weak self] in self?.select(id) }
        list.page.addSubview(view)
    }

    /// The line a pile stands on, and what proves its bottom brick.
    private func drawGround(_ brick: KnowledgeBrick, state: BrickState, at point: NSPoint, width: CGFloat) {
        list.page.fill(NSRect(x: point.x, y: point.y + 3, width: width, height: 2), Theme.Color.lineStrong)
        let text = NSMutableAttributedString()
        let cut = NSMutableParagraphStyle()
        cut.lineBreakMode = .byTruncatingTail
        for (place, proof) in brick.proofs.enumerated() {
            let mark = state.mark(of: proof, at: place)
            text.append(NSAttributedString(string: (place == 0 ? "" : "    ") + "\(proof.place) · \(mark.word)", attributes: [
                .font: Theme.Font.caption, .foregroundColor: mark.color, .paragraphStyle: cut
            ]))
        }
        let field = list.page.label("", NSRect(x: point.x + 2, y: point.y + 9, width: width - 4, height: 15))
        field.attributedStringValue = text
    }

    // MARK: A block with its sentence

    private static func height(of sentence: String, width: CGFloat, lines: Int) -> CGFloat {
        let line = ceil(Theme.Font.body.ascender - Theme.Font.body.descender + Theme.Font.body.leading)
        let field = NSTextField(wrappingLabelWithString: sentence)
        field.font = Theme.Font.body
        let whole = field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width - 24, height: .greatestFiniteMagnitude)).height ?? line
        return 30 + min(ceil(whole), line * CGFloat(lines) + 1) + 10
    }

    fileprivate struct Row {
        let id: String
        let title: String
        let text: String
        let state: (word: String, color: NSColor)
        var look = BrickBlock.Look()
        let searchText: String
    }

    private func block(_ row: Row, lines: Int, at point: NSPoint, width: CGFloat) -> NSRect {
        let frame = NSRect(x: point.x, y: point.y, width: width, height: Self.height(of: row.text, width: width, lines: lines))
        let isSelected = selection.id == row.id
        let view = BrickBlock([row.title, row.state.word, row.text].filter { !$0.isEmpty }.joined(separator: ", "),
                              look: row.look, selected: isSelected, frame: frame)
        let word = view.text.label(row.state.word, .zero, font: Theme.Font.caption,
                                   color: isSelected ? Theme.Color.textPrimary : row.state.color, alignment: .right)
        let wordWidth = min(ceil(word.fittingSize.width) + 2, width / 2)
        word.frame = NSRect(x: width - 12 - wordWidth, y: 10, width: wordWidth, height: 15)
        view.text.label(row.title, NSRect(x: 12, y: 9, width: width - 32 - wordWidth, height: 16), font: Theme.Font.bodyEmphasized,
                        color: isSelected ? Theme.Color.textPrimary : Theme.Color.textSecondary)
        let sentence = view.text.label(row.text, NSRect(x: 12, y: 28, width: width - 24, height: frame.height - 36), wrap: true)
        sentence.maximumNumberOfLines = lines
        sentence.cell?.truncatesLastVisibleLine = true
        sentence.toolTip = nil
        view.choose = { [weak self] in self?.select(row.id) }
        list.page.addSubview(view)
        return frame
    }
}

private extension KnowledgeView.Row {
    init(_ id: String, _ brick: KnowledgeBrick, state: (word: String, color: NSColor), look: BrickBlock.Look = .init()) {
        self.init(
            id: id, title: brick.title, text: brick.sentence, state: state, look: look,
            searchText: ([id, brick.subject, brick.sentence] + brick.scope.paths + brick.proofs.map(\.label)).joined(separator: "\n")
        )
    }
}

extension KnowledgeFlag.Kind {
    var word: String {
        switch self {
        case .gap: "Unknown"
        case .error: "Wrong"
        case .contradiction: "Contradiction"
        case .environment: "In the way"
        }
    }
}

extension KnowledgePile {
    /// It, then all that rests on it, each with where it stands.
    var flattened: [(id: String, standing: BrickStanding)] { [(id, standing)] + above.flatMap(\.flattened) }
}

extension SpaceKnowledge.Bricks {
    /// Every brick that rests on `id`, through others too.
    func restingAll(on id: String?) -> Set<String> {
        var (found, next) = (Set<String>(), id.map { [$0] } ?? [])
        while let base = next.popLast() {
            for brick in loaded.resting(on: base) where found.insert(brick).inserted { next.append(brick) }
        }
        return found
    }
}
