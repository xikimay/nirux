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
    /// False keeps the text in the field.
    /// The user's words, and whose question a button of the thread answers.
    var onSay: (String, Squad.Party?, Squad.DraftTarget?) -> Bool = { _, _, _ in false }
    var onGoOn: () -> Void = {}
    var onPause: () -> Void = {}
    var onFocus: () -> Void = {}
    var onAddAgent: (_ existing: Bool) -> Void = { _ in }
    var onRemove: (_ agentUUID: String) -> Void = { _ in }

    var squad: Squad {
        didSet {
            updateAudience()
            show()
        }
    }
    /// The columns whose agent works.
    var missing: [String] = [] { didSet { show() } }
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
        struct Faces: Equatable {
            var members: [String]
            var asker: Squad.Party?
            var working: Set<String>
            var moves: Bool
            var width: CGFloat
        }

        var faces: Faces
        var messages: ArraySlice<Squad.Message>
        var hidesEarlier: Bool
        var asks: Int?
        var isHeld: Bool
        var isPaused: Bool
        var missing: [String]
        /// Go On under the last message: an answer to a question that asks lets them go on too.
        var offersGoOn: Bool
        var listener: Squad.Party
        var height: CGFloat
    }

    /// A message as drawn, which stays as long as it draws the same: what is selected in it too.
    private struct Row {
        struct Look: Equatable {
            var message: Squad.Message
            var asks: Bool
            var opens: Bool
            var width: CGFloat
        }

        var look: Look
        var view: NSView
    }

    let header = ColumnHeaderView()
    let field = Composer()
    private let faces = NSView()
    private let scroll = NSScrollView()
    private let document = Document()
    private let box = NSView()
    private let audience = NSTextField(wrappingLabelWithString: "")
    private var draft: (text: String, target: Squad.DraftTarget)?
    private let pause = ColumnHeaderButton(symbol: "pause", toolTip: "Pause: what they say waits")
    private var shown: Shown?
    private var rows: [Row] = []
    private var listed = 100
    private lazy var earlier = NiruxButton(title: "Show Earlier", kind: .quiet, target: self, action: #selector(showEarlier))
    private lazy var lets = NiruxButton(title: "Go On", kind: .secondary, target: self, action: #selector(goOn))
    private let recovery = NSTextField(wrappingLabelWithString: "")
    private let starting = SquadThreadView.note(), atWork = SquadThreadView.note(), held = SquadThreadView.note()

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
        header.context = "Shared thread"
        header.menuProvider = { [weak self] in
            let menu = NSMenu()
            guard let squad = self?.squad else { return menu }
            if squad.sharedBrief == nil { menu.addClosureItem(title: "Add an Agent…") { self?.onAddAgent(false) } }
            menu.addClosureItem(title: "Add Existing Agent…") { self?.onAddAgent(true) }
            let kept = squad.present.filter { $0.kept != nil }
            if !kept.isEmpty { menu.addItem(.separator()) }
            for member in kept {
                menu.addClosureItem(title: "Remove \(member.name) from Squad") { self?.onRemove(member.agentUUID) }
            }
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
        starting.stringValue = "They start. What they say to each other shows here."
        recovery.font = Theme.Font.body
        recovery.textColor = Theme.Color.textSecondary
        [earlier, starting, atWork, recovery, held, lets].forEach(document.addSubview)
        field.delegate = self
        field.target = self
        field.action = #selector(send)
        field.onFocus = { [weak self] in self?.onFocus() }
        box.addSubview(field)
        audience.font = Theme.Font.caption
        audience.textColor = Theme.Color.textSecondary
        field.setAccessibilityLabel("Shared message")
        updateAudience()
        [scroll, audience, box, faces, header].forEach(addSubview)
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

    /// Typed with a message's words selected: it goes to the field.
    override func keyDown(with event: NSEvent) {
        guard field.currentEditor() == nil, window?.makeFirstResponder(field) == true, let editor = field.currentEditor() else {
            return super.keyDown(with: event)
        }
        editor.keyDown(with: event)
    }

    /// ⌘ with an arrow moves in what is being written, as in any field; true when it did.
    func movesCaret(_ event: NSEvent) -> Bool {
        guard !field.stringValue.isEmpty, let editor = field.currentEditor(),
              WebContentKeyRouting.movesCaretToTextEdge(keyCode: event.keyCode, modifierFlags: event.modifierFlags) else { return false }
        editor.keyDown(with: event)
        return true
    }

    private func recipient(for text: String) -> Squad.DraftTarget {
        let live = squad.draftTarget(for: text)
        guard !text.isEmpty, let draft, draft.target != live else { return live }
        // Editing the message body doesn't confirm a change of recipient.
        if draft.text != text, text.hasPrefix("@") {
            if let old = squad.addressee(of: draft.text), old == squad.addressee(of: text),
               case .unavailable = draft.target { return draft.target }
            return live
        }
        switch draft.target {
        case .unavailable: return draft.target
        case .member(let name, _, _, _): return .unavailable("@\(name)")
        case .everyone: return .unavailable("")
        }
    }

    @discardableResult
    private func updateAudience() -> Squad.DraftTarget {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = recipient(for: text)
        draft = text.isEmpty ? nil : (text, target)
        let message: String
        let color: NSColor
        switch target {
        case .unavailable(let name):
            let issue = name.isEmpty ? "Recipient changed." : "Can’t send to \(name.prefix(48))."
            message = "\(issue) Choose @name or @everyone. Everyone can read this."
            color = Theme.SidebarColor.waiting
        case .everyone:
            message = "To everyone · Everyone can read this. @name wakes only that agent."
            color = Theme.Color.textSecondary
        case let .member(name, _, _, question):
            let action = question == nil ? "To \(name)" : "Answering \(name)"
            message = "\(action) · Everyone can read this. Only \(name) wakes."
            color = Theme.Color.textSecondary
        }
        if audience.stringValue != message {
            audience.stringValue = message
            audience.textColor = color
            field.setAccessibilityHelp(message)
            needsLayout = true
        }
        return target
    }

    func controlTextDidChange(_ notification: Notification) {
        updateAudience()
        needsLayout = true
        // The names, once the key that asked for them is over.
        if field.stringValue == "@" { DispatchQueue.main.async { [weak self] in self?.showNames() } }
    }

    private func showNames() {
        guard field.stringValue == "@", window?.isVisible == true else { return }
        let menu = NSMenu()
        for (name, role) in squad.present.map({ ($0.name, $0.role) }) + [("everyone", "")] {
            let item = menu.addClosureItem(title: name) { [weak self] in
                guard let self else { return }
                field.stringValue = "@\(name): "
                updateAudience()
                field.currentEditor()?.selectedRange = NSRange(location: field.stringValue.utf16.count, length: 0)
            }
            item.toolTip = role
        }
        menu.popUp(positioning: menu.items.first, at: NSPoint(x: 0, y: box.bounds.height + 6), in: box)
    }

    @objc private func send() {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let target = updateAudience()
        if case .unavailable = target {
            NSAccessibility.post(element: field, notification: .announcementRequested,
                                 userInfo: [.announcement: audience.stringValue, .priority: NSAccessibilityPriorityLevel.high.rawValue])
            return
        }
        guard onSay(text, nil, target) else { return }
        field.stringValue = ""
        updateAudience()
        needsLayout = true
    }

    @objc private func pauseOrGoOn() { squad.isHeld ? onGoOn() : onPause() }
    @objc private func goOn() { onGoOn() }
    @objc private func sayYes() { if let asker = squad.openQuestion?.from { _ = onSay("Yes.", asker, nil) } }
    @objc private func sayNo() { if let asker = squad.openQuestion?.from { _ = onSay("Not yet.", asker, nil) } }
    @objc private func reply() {
        // What is written here goes to everyone once the question is put aside.
        if squad.isQuestionDismissed, let asker = squad.openQuestion?.from, updateAudience() == .everyone,
           squad.addressee(of: field.stringValue) == nil {
            field.stringValue = "@\(squad.name(asker)): \(field.stringValue)"
            updateAudience()
        }
        window?.makeFirstResponder(field)
        field.currentEditor()?.moveToEndOfDocument(nil)
    }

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
        let width = max(1, bounds.width - inset * 2)
        let height = ceil(audience.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 100)).height ?? 28)
        audience.frame = NSRect(x: inset, y: box.frame.maxY + Theme.Space.xs, width: width, height: height)
        let bottom = audience.frame.maxY + Theme.Space.sm
        let atEnd = isAtEnd
        scroll.frame = NSRect(x: 0, y: bottom, width: bounds.width, height: max(0, faces.frame.minY - bottom))
        show()
        if atEnd { scrollToEnd() }
    }

    var isAtEnd: Bool { document.frame.height - scroll.contentView.bounds.maxY < 24 }

    private func scrollToEnd() {
        document.scroll(NSPoint(x: 0, y: document.frame.height - scroll.contentSize.height))
    }

    // MARK: Content

    private func show() {
        let messages = squad.messages.suffix(listed), asker = squad.openQuestion
        let now = Shown(
            faces: .init(members: squad.present.map(\.name), asker: asker?.from, working: working, moves: moves, width: bounds.width),
            messages: messages, hidesEarlier: squad.messages.count > listed, asks: asker?.number, isHeld: squad.isHeld,
            isPaused: squad.isPaused, missing: missing, offersGoOn: squad.isHeld && (asker == nil || squad.isQuestionDismissed), listener: squad.listener,
            height: scroll.contentSize.height
        )
        guard now != shown, bounds.width > Self.textX * 2 else { return }
        let atEnd = isAtEnd || shown == nil, place = readersPlace
        if now.faces != shown?.faces { showFaces() }
        shown = now
        pause.image = NSImage(systemSymbolName: now.isHeld ? "play" : "pause", accessibilityDescription: nil)
        pause.toolTip = now.isHeld ? "Go On" : "Pause: what they say waits"
        pause.setAccessibilityLabel(now.isHeld ? "Go On" : "Pause")
        field.placeholderAttributedString = NSAttributedString(
            string: now.listener == .everyone ? "Message the squad, or @ one agent" : "Answer \(squad.name(now.listener)), or @ another",
            attributes: [.font: Theme.Font.titleAtRest, .foregroundColor: Theme.Color.textSecondary]
        )
        showRows(messages, asks: now.asks)
        let names = squad.present.filter { working.contains($0.agentUUID) }.map(\.name)
        atWork.stringValue = "\(names.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))) \(names.count == 1 ? "is" : "are") working"
        held.stringValue = now.isPaused ? "Paused. They wait." : "\(Squad.longestTalk) messages without you. They wait."
        var y = put(earlier, now.hidesEarlier, at: 10)
        for row in rows {
            row.view.frame.origin.y = y
            y = row.view.frame.maxY
        }
        y = put(starting, messages.isEmpty, at: y + 10)
        y = put(atWork, !names.isEmpty, at: y)
        recovery.isHidden = missing.isEmpty
        if !missing.isEmpty {
            recovery.stringValue = "Messages held for \(missing.joined(separator: ", ")). Resume the original conversation, or use ⋯ to remove and add the agent again."
            recovery.preferredMaxLayoutWidth = bounds.width - Self.textX - 18
            recovery.frame = NSRect(x: Self.textX, y: y, width: recovery.preferredMaxLayoutWidth, height: recovery.fittingSize.height)
            y = recovery.frame.maxY + 14
        }
        y = put(held, now.offersGoOn, at: y)
        y = put(lets, now.offersGoOn, at: y - 6)
        // Few messages sit right above the composer, as in any conversation.
        let height = max(scroll.contentSize.height, y), down = height - y
        document.subviews.forEach { $0.frame.origin.y += down }
        document.frame = NSRect(x: 0, y: 0, width: bounds.width, height: height)
        if atEnd { scrollToEnd() } else if let place { scroll(to: place) }
    }

    /// The rows of `messages`, those that draw the same as they were.
    private func showRows(_ messages: ArraySlice<Squad.Message>, asks: Int?) {
        let drawn = Dictionary(uniqueKeysWithValues: rows.map { ($0.look.message.number, $0) })
        let now = messages.map { message in
            let look = Row.Look(message: message, asks: message.number == asks, opens: member(message.from)?.hasLeft == false, width: bounds.width)
            return drawn[message.number].flatMap { $0.look == look ? $0 : nil } ?? Row(look: look, view: view(of: look))
        }
        let kept = Set(now.map { ObjectIdentifier($0.view) })
        for row in rows where !kept.contains(ObjectIdentifier(row.view)) { row.view.removeFromSuperview() }
        for (row, above) in zip(now, [earlier] + now.map(\.view)) where row.view.superview == nil {
            document.addSubview(row.view, positioned: .above, relativeTo: above)
        }
        rows = now
    }

    /// The first message in sight, and how far it is scrolled.
    private var readersPlace: (number: Int, offset: CGFloat)? {
        let top = scroll.contentView.bounds.minY
        return rows.first { $0.view.frame.maxY > top }.map { ($0.look.message.number, top - $0.view.frame.minY) }
    }

    private func scroll(to place: (number: Int, offset: CGFloat)) {
        guard let row = rows.first(where: { $0.look.message.number >= place.number }) else { return }
        document.scroll(NSPoint(x: 0, y: row.view.frame.minY + (row.look.message.number == place.number ? place.offset : 0)))
    }

    private static func note() -> NSTextField {
        let note = NSTextField(labelWithString: "")
        (note.font, note.textColor, note.lineBreakMode) = (Theme.Font.body, Theme.Color.textSecondary, .byTruncatingTail)
        return note
    }

    /// Where the next one goes, under `view` if it `shows`.
    private func put(_ view: NSView, _ shows: Bool, at y: CGFloat) -> CGFloat {
        view.isHidden = !shows
        guard shows else { return y }
        let isNote = view is NSTextField
        view.frame = NSRect(
            x: isNote ? Self.textX : Self.textX - 8, y: y,
            width: isNote ? bounds.width - Self.textX - 18 : view.frame.width, height: isNote ? 16 : view.frame.height
        )
        return view.frame.maxY + 14
    }

    private func member(_ party: Squad.Party) -> Squad.Member? {
        if case .member(let name) = party { squad.member(named: name) } else { nil }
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
        let step = min(40, (bounds.width - 52) / CGFloat(max(1, members.count - 1)))
        var x: CGFloat = 14
        for (member, name) in zip(members, names) {
            let face = AgentCharacterView(.agent(member.character), state: state(of: member), side: 24, moves: moves)
            face.frame.origin = NSPoint(x: x, y: 11)
            name.frame.origin = NSPoint(x: x + 31, y: 15)
            let end = namesFit ? name.frame.maxX : face.frame.maxX
            [face, press(member, NSRect(x: x - 4, y: 6, width: end - x + 8, height: 34))].forEach(faces.addSubview)
            if namesFit { faces.addSubview(name, positioned: .below, relativeTo: nil) }
            x = namesFit ? end + 16 : x + step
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
        press.setAccessibilityLabel("Open \(member.name)’s private terminal")
        return press
    }

    private func view(of look: Row.Look) -> NSView {
        let (message, asks) = (look.message, look.asks), row = Document()
        let textWidth = look.width - Self.textX - 18
        var y: CGFloat = asks ? 14 : 8
        let glass = NSView()
        if asks {
            glass.wantsLayer = true
            glass.layer?.backgroundColor = Theme.Color.waitingGlass.cgColor
            glass.layer?.cornerRadius = Theme.Radius.card
            row.addSubview(glass)
        }
        if let member = member(message.from) {
            let face = AgentCharacterView(.agent(member.character), state: asks ? .asking : .idle, side: 26, moves: false)
            face.frame.origin = NSPoint(x: 14, y: y)
            row.addSubview(face)
            if look.opens { row.addSubview(press(member, NSRect(x: 10, y: y - 4, width: 34, height: 34))) }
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
        let words = Words(wrappingLabelWithString: AgentText.withoutMarks(message.text))
        words.onFocus = { [weak self] in self?.onFocus() }
        (words.font, words.textColor) = (Theme.Font.prose, Theme.Color.textPrimary)
        words.setAccessibilityLabel("\(from) to \(to): \(message.text)")
        let height = ceil(words.sizeThatFits(NSSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        words.frame = NSRect(x: Self.textX, y: y, width: textWidth, height: height)
        [title, time, words].forEach(row.addSubview)
        y += height
        row.frame.size = NSSize(width: look.width, height: y + 8)
        guard asks else { return row }
        y += 9
        let answers = message.isYesNo ? [
            NiruxButton(title: "Yes", kind: .primary, target: self, action: #selector(sayYes)),
            NiruxButton(title: "Not Yet", kind: .secondary, target: self, action: #selector(sayNo)),
        ] : [NiruxButton(title: "Reply", kind: .primary, target: self, action: #selector(reply))]
        var left = Self.textX + 2
        for button in answers {
            button.frame.origin = NSPoint(x: left, y: y)
            row.addSubview(button)
            left = button.frame.maxX + 6
        }
        y += answers[0].frame.height + 12
        glass.frame = NSRect(x: 6, y: 4, width: look.width - 12, height: y - 4)
        row.frame.size.height = y + 4
        return row
    }

    // MARK: Parts

    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    /// A message's words, which can be selected: the thread then has the keyboard.
    private final class Words: NSTextField {
        var onFocus: () -> Void = {}

        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
            onFocus()
        }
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
