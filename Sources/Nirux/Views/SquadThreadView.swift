import AppKit

/// A squad's thread, at the left of its agents' terminals: what they say to
/// each other and to the user, who answers there (docs/design/squads.md).
@MainActor
final class SquadThreadView: NSView, NSTextFieldDelegate {
    static func width(in viewport: CGFloat) -> CGFloat {
        floor(min(460, max(min(300, viewport / 2), viewport * 0.34)))
    }

    private static let facesHeight: CGFloat = 46
    private static let composerInset: CGFloat = 12
    private static let maxComposerHeight: CGFloat = 104
    private static let textX: CGFloat = 50
    private static let clock: DateFormatter = {
        let clock = DateFormatter()
        clock.setLocalizedDateFormatFromTemplate("jmm")
        return clock
    }()

    var onOpen: (_ agentUUID: String) -> Void = { _ in }
    var onSay: (String) -> Void = { _ in }
    var onGoOn: () -> Void = {}
    var onPause: () -> Void = {}
    var onFocus: () -> Void = {}
    var onAddAgent: () -> Void = {}

    var squad: Squad { didSet { show() } }
    /// The columns whose agent works.
    var working: Set<String> = [] { didSet { show() } }
    /// Its faces may move.
    var moves = false { didSet { show() } }
    var isFocused = false {
        didSet {
            guard isFocused != oldValue else { return }
            header.isFocused = isFocused
            showEdge()
        }
    }

    /// What it draws: all else of its squad changes nothing here.
    private struct Shown: Equatable {
        var members: [String]
        var messages: ArraySlice<Squad.Message>
        var hidesEarlier: Bool
        var asks: Int?
        var isHeld: Bool
        var isPaused: Bool
        var working: Set<String>
        var moves: Bool
        var width: CGFloat
    }

    let header = ColumnHeaderView()
    let field = Composer()
    private let faces = NSView()
    private let scroll = NSScrollView()
    private let document = Document()
    private let box = NSView()
    private let pause = ColumnHeaderButton(symbol: "pause", toolTip: "Pause: what they say waits")
    private var shown: Shown?
    private var listed = 100

    init(squad: Squad) {
        self.squad = squad
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = Theme.Color.canvas.cgColor
        layer?.cornerRadius = Theme.Radius.column
        showEdge()
        header.icon = .symbol("bubble.left.and.bubble.right")
        header.title = squad.shares
        header.menuProvider = { [weak self] in
            let menu = NSMenu()
            menu.addClosureItem(title: "Add an Agent…") { self?.onAddAgent() }
            return menu
        }
        pause.target = self
        pause.action = #selector(pauseOrGoOn)
        header.trailingButtons = [pause]
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = document
        box.wantsLayer = true
        box.layer?.backgroundColor = Theme.Color.surface.cgColor
        box.layer?.borderColor = Theme.Color.line.cgColor
        box.layer?.borderWidth = 1
        box.layer?.cornerRadius = Theme.Radius.card
        field.placeholderAttributedString = NSAttributedString(
            string: "Message the squad, or @ one agent", attributes: [.font: Theme.Font.titleAtRest, .foregroundColor: Theme.Color.textSecondary]
        )
        field.delegate = self
        field.target = self
        field.action = #selector(send)
        field.onFocus = { [weak self] in self?.onFocus() }
        box.addSubview(field)
        [scroll, box, faces, header].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Thread of \(squad.shares)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: Keyboard

    func takeKeyboard() {
        guard (window?.firstResponder as? NSView)?.isDescendant(of: self) != true else { return }
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectedRange = NSRange(location: field.stringValue.utf16.count, length: 0)
    }

    override func mouseDown(with event: NSEvent) {
        onFocus()
        window?.makeFirstResponder(field)
    }

    /// ⌘ with an arrow moves in what is being written, as in any field; true when it did.
    func movesCaret(_ event: NSEvent) -> Bool {
        guard !field.stringValue.isEmpty, let editor = field.currentEditor(),
              WebContentKeyRouting.movesCaretToTextEdge(keyCode: event.keyCode, modifierFlags: event.modifierFlags) else { return false }
        editor.keyDown(with: event)
        return true
    }

    func controlTextDidChange(_ notification: Notification) {
        needsLayout = true
        // The names, once the key that asked for them is over.
        if field.stringValue == "@" { DispatchQueue.main.async { [weak self] in self?.showNames() } }
    }

    private func showNames() {
        guard field.stringValue == "@", window?.isVisible == true else { return }
        let menu = NSMenu()
        for member in squad.present {
            let item = menu.addClosureItem(title: member.name) { [weak self] in
                guard let field = self?.field else { return }
                field.stringValue = "@\(member.name) "
                field.currentEditor()?.selectedRange = NSRange(location: field.stringValue.utf16.count, length: 0)
            }
            item.toolTip = member.role
        }
        menu.popUp(positioning: menu.items.first, at: NSPoint(x: 0, y: box.bounds.height + 6), in: box)
    }

    @objc private func send() {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        field.stringValue = ""
        needsLayout = true
        onSay(text)
    }

    @objc private func pauseOrGoOn() { squad.isHeld ? onGoOn() : onPause() }
    @objc private func goOn() { onGoOn() }
    @objc private func sayYes() { onSay("Yes.") }
    @objc private func sayNo() { onSay("Not yet.") }
    @objc private func reply() { window?.makeFirstResponder(field) }
    @objc private func showEarlier() {
        listed = .max
        show()
    }

    // MARK: Layout

    private func showEdge() {
        layer?.borderWidth = isFocused ? EdgeGlowView.focusRingWidth : 1
        layer?.borderColor = (isFocused ? Theme.Color.accent.withAlphaComponent(0.7) : Theme.Color.line).cgColor
    }

    override func layout() {
        super.layout()
        let inset = Self.composerInset, textWidth = max(0, bounds.width - inset * 2 - 20)
        let textHeight = min(Self.maxComposerHeight, max(18, field.height(for: textWidth)))
        let boxHeight = textHeight + 16
        header.frame = NSRect(x: 0, y: bounds.height - ColumnHeaderView.height, width: bounds.width, height: ColumnHeaderView.height)
        faces.frame = NSRect(x: 0, y: header.frame.minY - Self.facesHeight, width: bounds.width, height: Self.facesHeight)
        box.frame = NSRect(x: inset, y: inset, width: max(0, bounds.width - inset * 2), height: boxHeight)
        field.frame = NSRect(x: 10, y: 8, width: textWidth, height: textHeight)
        let bottom = box.frame.maxY + Theme.Space.sm
        let atEnd = isAtEnd
        scroll.frame = NSRect(x: 0, y: bottom, width: bounds.width, height: max(0, faces.frame.minY - bottom))
        show()
        if atEnd { scrollToEnd() }
    }

    private var isAtEnd: Bool { document.frame.height - scroll.contentView.bounds.maxY < 24 }

    private func scrollToEnd() {
        document.scroll(NSPoint(x: 0, y: document.frame.height - scroll.contentSize.height))
    }

    // MARK: Content

    private func show() {
        let now = Shown(
            members: squad.present.map(\.name), messages: squad.messages.suffix(listed), hidesEarlier: squad.messages.count > listed,
            asks: squad.openQuestion?.number, isHeld: squad.isHeld, isPaused: squad.isPaused, working: working, moves: moves, width: bounds.width
        )
        guard now != shown, bounds.width > Self.textX * 2 else { return }
        let atEnd = isAtEnd || shown == nil
        shown = now
        pause.image = NSImage(systemSymbolName: now.isHeld ? "play" : "pause", accessibilityDescription: nil)
        pause.toolTip = now.isHeld ? "Go On" : "Pause: what they say waits"
        pause.setAccessibilityLabel(now.isHeld ? "Go On" : "Pause")
        showFaces()
        document.subviews.forEach { $0.removeFromSuperview() }
        var y: CGFloat = 6
        if now.hidesEarlier { y = add(NiruxButton(title: "Show Earlier", kind: .quiet, target: self, action: #selector(showEarlier)), top: y) }
        for message in now.messages { y = add(message, asks: message.number == now.asks, top: y) }
        if now.messages.isEmpty { y = add(note: "They start. What they say to each other shows here.", top: y) }
        y = addWorking(top: y)
        // An answer lets them go on.
        if now.isHeld, now.asks == nil { y = addHeld(top: y) }
        let height = max(scroll.contentSize.height, y + 8)
        // Few messages sit right above the composer, as in any conversation.
        let down = height - (y + 8)
        document.subviews.forEach { $0.frame.origin.y += down }
        document.frame = NSRect(x: 0, y: 0, width: bounds.width, height: height)
        if atEnd { scrollToEnd() }
    }

    private func state(of member: Squad.Member) -> CharacterState {
        if squad.openQuestion?.from == .member(member.name) { return .asking }
        return working.contains(member.agentUUID) ? .working : .idle
    }

    private func label(_ text: String, _ font: NSFont, _ color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        (label.font, label.textColor) = (font, color)
        return label
    }

    /// Its agents, a way to each one's terminal.
    private func showFaces() {
        faces.subviews.forEach { $0.removeFromSuperview() }
        let members = squad.present
        let names = members.map { label($0.name, Theme.Font.body, Theme.Color.textPrimary) }
        names.forEach { $0.sizeToFit() }
        let namesFit = names.reduce(14) { $0 + $1.frame.width + 47 } <= bounds.width
        var x: CGFloat = 14
        for (member, name) in zip(members, names) {
            let face = AgentCharacterView(.agent(member.character), state: state(of: member), side: 24, moves: moves)
            face.frame.origin = NSPoint(x: x, y: 11)
            name.frame.origin = NSPoint(x: x + 31, y: 15)
            let end = namesFit ? name.frame.maxX : face.frame.maxX
            [face, press(member, NSRect(x: x - 4, y: 6, width: end - x + 10, height: 34))].forEach(faces.addSubview)
            if namesFit { faces.addSubview(name, positioned: .below, relativeTo: nil) }
            x = end + 16
        }
        let line = NSView(frame: NSRect(x: 0, y: 0, width: bounds.width, height: 1))
        line.wantsLayer = true
        line.layer?.backgroundColor = Theme.Color.line.cgColor
        faces.addSubview(line)
    }

    private func press(_ member: Squad.Member, _ frame: NSRect) -> NSView {
        let press = PressArea(frame: frame)
        press.onPress = { [weak self] in self?.onOpen(member.agentUUID) }
        press.toolTip = "\(member.name): \(member.role)"
        press.setAccessibilityLabel("Open \(member.name)’s terminal")
        return press
    }

    private func add(_ message: Squad.Message, asks: Bool, top: CGFloat) -> CGFloat {
        let textWidth = bounds.width - Self.textX - 18
        var y = top + (asks ? 14 : 8)
        let glass = NSView()
        if asks {
            glass.wantsLayer = true
            glass.layer?.backgroundColor = Theme.Color.waitingGlass.cgColor
            glass.layer?.cornerRadius = Theme.Radius.card
            document.addSubview(glass)
        }
        if case .member(let name) = message.from, let member = squad.member(named: name) {
            let face = AgentCharacterView(.agent(member.character), state: asks ? .asking : .idle, side: 26, moves: false)
            face.frame.origin = NSPoint(x: 14, y: y)
            document.addSubview(face)
            if !member.hasLeft { document.addSubview(press(member, NSRect(x: 10, y: y - 4, width: 34, height: 34))) }
        }
        let (from, to) = (message.from == .user ? "You" : squad.name(message.from), message.to == .user ? "you" : squad.name(message.to))
        let names = NSMutableAttributedString(string: from, attributes: [.font: Theme.Font.bodyEmphasized, .foregroundColor: Theme.Color.textPrimary])
        names.append(NSAttributedString(
            string: " → " + to, attributes: [.font: Theme.Font.body, .foregroundColor: asks ? Theme.SidebarColor.waiting : Theme.Color.textSecondary]
        ))
        let title = NSTextField(labelWithAttributedString: names)
        title.frame = NSRect(x: Self.textX, y: y - 1, width: textWidth - 60, height: 16)
        title.lineBreakMode = .byTruncatingTail
        let time = label(Self.clock.string(from: Date(timeIntervalSince1970: message.at)), Theme.Font.captionDigits, Theme.Color.textSecondary)
        time.alignment = .right
        time.frame = NSRect(x: Self.textX + textWidth - 60, y: y, width: 60, height: 15)
        y += 17
        let words = NSTextField(wrappingLabelWithString: AgentText.withoutMarks(message.text))
        (words.font, words.textColor) = (Theme.Font.prose, Theme.Color.textPrimary)
        words.setAccessibilityLabel("\(from) to \(to): \(message.text)")
        let height = ceil(words.sizeThatFits(NSSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        words.frame = NSRect(x: Self.textX, y: y, width: textWidth, height: height)
        [title, time, words].forEach(document.addSubview)
        y += height
        guard asks else { return y + 8 }
        y += 9
        let answers = message.isYesNo ? [
            NiruxButton(title: "Yes", kind: .primary, target: self, action: #selector(sayYes)),
            NiruxButton(title: "Not Yet", kind: .secondary, target: self, action: #selector(sayNo)),
        ] : [NiruxButton(title: "Reply", kind: .primary, target: self, action: #selector(reply))]
        var left = Self.textX + 2
        for button in answers {
            button.frame.origin = NSPoint(x: left, y: y)
            document.addSubview(button)
            left = button.frame.maxX + 6
        }
        y += answers[0].frame.height + 12
        glass.frame = NSRect(x: 6, y: top + 4, width: bounds.width - 12, height: y - top - 4)
        return y + 4
    }

    private func addWorking(top: CGFloat) -> CGFloat {
        let names = squad.present.filter { working.contains($0.agentUUID) }.map(\.name)
        guard !names.isEmpty else { return top }
        return add(note: "\(names.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))) \(names.count == 1 ? "is" : "are") working", top: top)
    }

    private func add(note: String, top: CGFloat) -> CGFloat {
        let words = label(note, Theme.Font.body, Theme.Color.textSecondary)
        words.lineBreakMode = .byTruncatingTail
        words.frame = NSRect(x: Self.textX, y: top + 10, width: bounds.width - Self.textX - 18, height: 16)
        document.addSubview(words)
        return top + 32
    }

    private func add(_ button: NSButton, top: CGFloat) -> CGFloat {
        button.frame.origin = NSPoint(x: Self.textX - 8, y: top + 4)
        document.addSubview(button)
        return button.frame.maxY + 4
    }

    private func addHeld(top: CGFloat) -> CGFloat {
        let end = add(note: squad.isPaused ? "Paused. They wait." : "\(Squad.longestTalk) messages without you. They wait.", top: top)
        return add(NiruxButton(title: "Go On", kind: .secondary, target: self, action: #selector(goOn)), top: end - 4) + 4
    }

    // MARK: Parts

    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    /// A press over what is drawn under it.
    private final class PressArea: NSButton {
        var onPress: () -> Void = {}

        override init(frame: NSRect) {
            super.init(frame: frame)
            title = ""
            isTransparent = true
            refusesFirstResponder = true
            target = self
            action = #selector(press)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        @objc private func press() { onPress() }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    }

    /// Return sends, ⌥Return breaks the line.
    final class Composer: NSTextField {
        var onFocus: () -> Void = {}

        init() {
            super.init(frame: .zero)
            isBordered = false
            drawsBackground = false
            focusRingType = .none
            font = Theme.Font.titleAtRest
            textColor = Theme.Color.textPrimary
            maximumNumberOfLines = 0
            lineBreakMode = .byWordWrapping
            cell?.wraps = true
            cell?.isScrollable = false
            cell?.sendsActionOnEndEditing = false
            setAccessibilityLabel("Message the squad")
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        func height(for width: CGFloat) -> CGFloat {
            ceil(cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height ?? 0)
        }

        override func becomeFirstResponder() -> Bool {
            let takes = super.becomeFirstResponder()
            if takes { onFocus() }
            return takes
        }
    }
}
