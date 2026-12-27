import AppKit

final class ProductScroll: NSScrollView {
    let page = ProductPane()
    init() {
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        documentView = page
    }

    required init?(coder: NSCoder) { nil }

    func prepare(_ rect: NSRect) -> CGFloat {
        frame = rect
        page.subviews = []
        return contentSize.width
    }

    func finish(height: CGFloat) {
        page.setFrameSize(NSSize(width: contentSize.width, height: max(height, contentSize.height)))
    }
}

final class ProductPane: NSView {
    override var isFlipped: Bool { true }

    @discardableResult
    func label(
        _ title: String, _ rect: NSRect, font: NSFont = Theme.Font.body, color: NSColor = Theme.Color.textPrimary,
        alignment: NSTextAlignment = .left, wrap: Bool = false
    ) -> NSTextField {
        let field = NSTextField(labelWithString: title)
        field.font = font
        field.textColor = color
        field.alignment = alignment
        field.lineBreakMode = wrap ? .byWordWrapping : .byTruncatingTail
        field.maximumNumberOfLines = wrap ? 0 : 1
        field.frame = rect
        if wrap {
            let height = field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: rect.width, height: .greatestFiniteMagnitude)).height ?? 0
            field.frame.size.height = min(rect.height, ceil(height))
        }
        if field.intrinsicContentSize.width > rect.width || wrap { field.toolTip = title }
        addSubview(field)
        return field
    }

    @discardableResult
    func fill(_ rect: NSRect, _ color: NSColor) -> NSView {
        let view = NSView(frame: rect)
        view.wantsLayer = true
        view.layer?.backgroundColor = color.cgColor
        addSubview(view)
        return view
    }

    @discardableResult
    func button(
        _ title: String, _ rect: NSRect, kind: NiruxButton.Kind = .quiet, small: Bool = false,
        action: @escaping () -> Void
    ) -> NiruxButton {
        let button = ProductButton(title: title, kind: kind, size: small ? .small : .regular, focusable: true)
        button.frame = rect
        button.target = button
        button.action = #selector(ProductButton.press)
        button.pressed = action
        addSubview(button)
        return button
    }

    /// The bar on top of a place: the way back, its title, and its search
    /// field, up to `right`.
    func header(_ title: String, back: String, search: NSSearchField, right: CGFloat, close: @escaping () -> Void) {
        let width = bounds.width
        let narrow = width < 565
        fill(NSRect(x: 0, y: 0, width: width, height: 52), Theme.Color.base)
        fill(NSRect(x: 0, y: 51, width: width, height: 1), Theme.Color.line)
        button("‹  " + back, NSRect(x: 10, y: 14, width: 68, height: 24), action: close)
        if !narrow { label(title, NSRect(x: 94, y: 16, width: 91, height: 22), font: Theme.Font.display) }
        let start = narrow ? 80 : max(196, floor(width * 0.5 - 140))
        search.frame = NSRect(x: start, y: 14, width: max(60, min(280, right - start - 10)), height: 24)
    }

    func footer(keys: [String]) {
        let (width, y) = (bounds.width, bounds.height - 32)
        fill(NSRect(x: 0, y: y, width: width, height: 32), Theme.Color.base)
        fill(NSRect(x: 0, y: y, width: width, height: 1), Theme.Color.line)
        label(keys.joined(separator: width < 600 ? "   " : "       "), NSRect(x: 20, y: y + 9, width: width - 40, height: 17),
              font: Theme.Font.caption, color: Theme.Color.textSecondary)
    }
}

private final class ProductButton: NiruxButton {
    var pressed: (() -> Void)?
    @objc func press() { pressed?() }
}

/// A thing to choose in a place's list: pressed anywhere, it runs `choose`.
class ProductChoice: NSButton {
    let selected: Bool
    let text: ProductPane
    var choose: (() -> Void)?
    private var tracking: NSTrackingArea?

    init(selected: Bool, frame: NSRect) {
        self.selected = selected
        text = ProductPane(frame: NSRect(origin: .zero, size: frame.size))
        super.init(frame: frame)
        wantsLayer = true
        isBordered = false
        title = ""
        target = self
        action = #selector(press)
        refusesFirstResponder = true
        setAccessibilitySelected(selected)
        layer?.cornerRadius = Theme.Radius.control
        addSubview(text)
        paint(hover: false)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    @objc private func press() { choose?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { paint(hover: isEnabled) }
    override func mouseExited(with event: NSEvent) { paint(hover: false) }

    func paint(hover: Bool) {
        layer?.backgroundColor = (selected ? Theme.Color.fillSelected : (hover ? Theme.Color.fillHover : .clear)).cgColor
    }
}

private final class ProductRow: ProductChoice {
    init(item: ProductRegister.Item, selected: Bool, status: (word: String, color: NSColor), frame: NSRect) {
        super.init(selected: selected, frame: frame)
        toolTip = item.brief.title
        setAccessibilityLabel([item.reference, item.brief.title, status.word, item.brief.priority.rawValue].joined(separator: ", "))
        let tint = item.stage == .delivered ? Theme.Color.success : Theme.Color.accent
        let color = item.stage == .brief || item.isDropped ? Theme.Color.textSecondary : tint
        let symbol = switch item.stage {
        case _ where item.isDropped: "slash.circle"
        case .brief: "circle"
        case .build: "circle.lefthalf.filled"
        case .proof: "checkmark.circle"
        case .delivered: "checkmark.circle.fill"
        }
        let icon = NSImageView(frame: NSRect(x: 11, y: 11, width: 15, height: 15))
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: item.stage.title)
        icon.contentTintColor = color
        text.addSubview(icon)
        let w = bounds.width
        let labelWidth: CGFloat = w < 290 ? 0 : 100
        text.label(item.reference, NSRect(x: 34, y: 12, width: 45, height: 16), font: Theme.Font.mono, color: selected ? tint : Theme.Color.textSecondary)
        text.label(item.brief.title, NSRect(x: 80, y: 10, width: max(10, w - 118 - labelWidth), height: 19),
                   font: selected ? Theme.Font.title : Theme.Font.listTitle)
        if labelWidth > 0 {
            text.label(status.word, NSRect(x: w - 36 - labelWidth, y: 11, width: labelWidth, height: 16), font: Theme.Font.captionEmphasized,
                       color: status.color, alignment: .right)
        }
        let bars = (ProductRegister.Priority.allCases.firstIndex(of: item.brief.priority) ?? 1)
        for i in 0..<3 {
            let height = CGFloat(4 + 4 * i)
            text.fill(NSRect(x: w - 25 + CGFloat(i * 5), y: 24 - height, width: 3, height: height),
                      i < 3 - bars ? Theme.Color.textSecondary : Theme.Color.lineStrong)
        }
    }

    required init?(coder: NSCoder) { nil }
}

extension ProductRegisterView {
    func drawChrome(short: Bool, back: Bool) {
        let width = bounds.width
        let right = width - 122
        content.header("Product", back: back ? "Tasks" : "Close", search: search, right: right) { [weak self] in self?.cancelOperation(nil) }
        content.button("+  New task", NSRect(x: right, y: 14, width: 105, height: 24), kind: .primary) { [weak self] in self?.edit(nil) }
        if !short {
            let keys = ["↑ ↓   Browse", "P   Priority", day == nil ? nil : "A   Today", "D   Delegate", "V   Verify", "T   Terminal", "S   Sort"]
            content.footer(keys: keys.compactMap { $0 })
        }
    }

    func drawList(width: CGFloat, top: CGFloat, bottom: CGFloat, reveal: Bool) {
        let kept = register.items.filter { !$0.isDropped }
        let shipped = kept.count { $0.delivery != nil }
        content.label(space.name, NSRect(x: 20, y: 68, width: max(60, width - 171), height: 23), font: Theme.Font.display)
        content.label("\(shipped) / \(kept.count) delivered", NSRect(x: width - 145, y: 70, width: 125, height: 18),
                      font: Theme.Font.captionDigits, color: Theme.Color.textSecondary, alignment: .right)
        let heading = selection.query.isEmpty ? "All tasks" : "\(visible.count) results"
        let conflicts = linearConflicts.count
        content.label(heading, NSRect(x: 20, y: top + 9, width: width - (conflicts == 0 ? 150 : 270), height: 19), font: Theme.Font.bodyEmphasized)
        if conflicts > 0 {
            content.button("Linear differs  ·  \(conflicts)", NSRect(x: width - 245, y: top + 4, width: 124, height: 24)) { [weak self] in
                self?.selectNextLinearConflict()
            }
        }
        content.button(selection.byPriority ? "↕  By priority" : "↕  By stage", NSRect(x: width - 117, y: top + 4, width: 104, height: 24)) {
            [weak self] in self?.toggleSort()
        }
        content.fill(NSRect(x: 0, y: top + 36, width: width, height: 1), Theme.Color.line)
        let w = list.prepare(NSRect(x: 0, y: top + 37, width: width, height: max(1, bottom - top - 37)))
        let page = list.page
        rowFrames = [:]
        var y: CGFloat = 0
        if visible.isEmpty {
            let empty = register.items.isEmpty
            page.label(empty ? "Start with a brief" : "No matching tasks", NSRect(x: 20, y: 58, width: w - 40, height: 24),
                       font: Theme.Font.display, alignment: .center)
            let message = empty ? "Describe the outcome and how to verify it." : "Search by title, reference or Linear issue."
            page.label(message, NSRect(x: 22, y: 86, width: w - 44, height: 50), color: Theme.Color.textSecondary, alignment: .center, wrap: true)
            page.button(empty ? "New task" : "Clear search", NSRect(x: floor((w - 122) / 2), y: 134, width: 122, height: 24), kind: .secondary) {
                [weak self] in
                guard let self else { return }
                if empty { edit(nil) } else { search.stringValue = ""; selection.query = ""; rebuild() }
            }
            y = 185
        }
        let counts = Dictionary(grouping: visible, by: group)
        var previous: String?
        for item in visible {
            let name = group(item)
            if name != previous {
                page.label("\(name)    \(counts[name]?.count ?? 0)", NSRect(x: 21, y: y + 15, width: w - 40, height: 17),
                           font: Theme.Font.captionEmphasized, color: Theme.Color.textSecondary)
                previous = name
                y += 37
            }
            let frame = NSRect(x: 10, y: y, width: w - 20, height: 37)
            let row = ProductRow(item: item, selected: selection.id == item.id, status: status(item), frame: frame)
            row.choose = { [weak self] in self?.select(item.id) }
            page.addSubview(row)
            rowFrames[item.id] = frame
            y += 39
        }
        list.finish(height: y + 12)
        if reveal, let id = selection.id, let rect = rowFrames[id] { page.scrollToVisible(rect) }
    }

    func status(_ item: Item) -> (word: String, color: NSColor) {
        if !item.suggestions.isEmpty && !item.isClosed { return ("Review links", Theme.Color.accent) }
        let reading = reading(item)
        let word: String = switch reading.word {
        case "": selection.byPriority ? item.stage.title : "Delegate"
        case "Decision": "Reply"
        case "Idle": "Resume"
        case "Verified" where item.isProven: "Deliver"
        case "Checks failed": "Fix CI"
        case "To take": "Delegate"
        default: reading.word
        }
        return (word, Self.tone(of: reading.state))
    }
}
