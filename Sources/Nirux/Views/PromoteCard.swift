import AppKit
import NiruxCore

/// Promote to Agent…'s card: the face the task gets, another on demand,
/// what it keeps in its own words, and what keeping it does.
@MainActor
final class PromoteCard: NSObject {
    static let width: CGFloat = 300
    static let faceSide: CGFloat = 76
    static let promoteTitle = "Promote to Agent"
    static let anotherTitle = "Another Face"

    static func landingWords(_ landing: Landing) -> String {
        switch landing {
        case .pullRequest: "Its branch’s pull request is reviewed, queued and merged as a task’s"
        case .keepInProject: "Keep in Project… merges its branch as a task’s"
        }
    }

    let titleLabel = NSTextField(wrappingLabelWithString: "")
    /// Its purpose, in quotes: what it says it keeps. Empty without one.
    let sayLabel = NSTextField(wrappingLabelWithString: "")
    let noteLabel = NSTextField(wrappingLabelWithString: "")
    private(set) var face: AgentCharacterView
    private(set) var anotherButton: NSButton?
    private(set) var promoteButton: NSButton?
    private(set) var window: NSWindow?

    private(set) var character: AgentCharacter
    private let name: String
    private let purpose: String?
    private let space: String
    /// Its agent is Claude Code, which Nirux wakes.
    private let wakes: Bool
    /// How a code task's branch lands; nil for a folder task.
    enum Landing {
        case pullRequest, keepInProject
    }
    private let landing: Landing?
    /// Whether its face may move now: asked at each one it shows.
    private let mayMove: () -> Bool
    /// Another face than the one shown, none of the space's.
    var another: (AgentCharacter) -> AgentCharacter = { $0 }
    /// Promote pressed, the card closed: the face picked, and where it showed on screen.
    var onPromote: (AgentCharacter, NSRect?) -> Void = { _, _ in }

    init(
        name: String, purpose: String?, space: String, wakes: Bool, landing: Landing?, character: AgentCharacter,
        mayMove: @escaping () -> Bool
    ) {
        self.name = name
        let said = purpose?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.purpose = said.isEmpty ? nil : said
        self.space = space
        self.wakes = wakes
        self.landing = landing
        self.character = character
        self.mayMove = mayMove
        face = AgentCharacterView(.agent(character), state: .idle, side: Self.faceSide, moves: mayMove())
        super.init()
    }

    var isOpen: Bool { window != nil }

    func begin(on parent: NSWindow) {
        let window = makeWindow()
        self.window = window
        parent.beginSheet(window)
        face.arrive(since: CACurrentMediaTime())
    }

    @objc func showAnother() {
        character = another(character)
        let next = AgentCharacterView(.agent(character), state: .idle, side: Self.faceSide, moves: mayMove())
        next.frame = face.frame
        face.superview?.replaceSubview(face, with: next)
        face = next
        next.arrive(since: CACurrentMediaTime())
    }

    @objc func promote() {
        let shown = face.window.map { $0.convertToScreen(face.convert(face.bounds, to: nil)) }
        close()
        onPromote(character, shown)
    }

    @objc func cancel() {
        close()
    }

    func close() {
        guard let window else { return }
        window.sheetParent?.endSheet(window)
        window.orderOut(nil)
        self.window = nil
    }

    private func makeWindow() -> NSWindow {
        let width = Self.width
        let inset = Theme.Space.lg
        let textWidth = width - inset * 2
        let content = NSView()

        let promote = button(Self.promoteTitle, action: #selector(promote))
        promote.keyEquivalent = "\r"
        let cancel = button("Cancel", action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        let another = NSButton(title: Self.anotherTitle, target: self, action: #selector(showAnother))
        another.isBordered = false
        another.attributedTitle = NSAttributedString(
            string: Self.anotherTitle, attributes: [.font: Theme.Font.caption, .foregroundColor: Theme.Color.accent]
        )
        another.sizeToFit()

        titleLabel.stringValue = "Keep “\(name)” as an agent?"
        titleLabel.toolTip = titleLabel.stringValue
        sayLabel.stringValue = purpose.map { "“\($0)”" } ?? ""
        sayLabel.toolTip = purpose
        noteLabel.stringValue = "It stays at the top of “\(space)” and remembers."
            + (wakes ? " It wakes when something is due." : "")
            + (landing.map { " " + Self.landingWords($0) + "; once merged, nothing closes it or cleans up its folder." } ?? "")
            + " Demote to Task undoes it."
        let labels: [(NSTextField, NSFont, NSColor, Int)] = [
            (titleLabel, Theme.Font.title, Theme.Color.textPrimary, 2),
            (sayLabel, Theme.Font.body, Theme.Color.textPrimary, 3),
            (noteLabel, Theme.Font.caption, Theme.Color.textSecondary, 0),
        ]
        for (label, font, colour, lines) in labels {
            label.font = font
            label.textColor = colour
            label.alignment = .center
            label.maximumNumberOfLines = lines
            label.cell?.truncatesLastVisibleLine = true
            label.preferredMaxLayoutWidth = textWidth
        }
        // Under the face, top down, each after its gap.
        let column: [(view: NSView, gap: CGFloat)] = [(another, 0), (titleLabel, Theme.Space.sm)]
            + (sayLabel.stringValue.isEmpty ? [] : [(sayLabel, 6)]) + [(noteLabel, Theme.Space.sm)]
        let faceHeight: CGFloat = 84
        let top: CGFloat = 18
        let bottom: CGFloat = 14
        func size(_ view: NSView) -> NSSize {
            view === another ? another.frame.size : NSSize(width: textWidth, height: ceil(view.fittingSize.height))
        }
        let height = top + faceHeight + column.reduce(0) { $0 + $1.gap + size($1.view).height } + Theme.Space.lg + promote.frame.height + bottom

        var y = height - top - faceHeight
        face.frame.origin = NSPoint(x: (width - Self.faceSide) / 2, y: y + (faceHeight - Self.faceSide) / 2)
        content.addSubview(face)
        for (view, gap) in column {
            let size = size(view)
            y -= gap + size.height
            view.frame = NSRect(origin: NSPoint(x: (width - size.width) / 2, y: y), size: size)
            content.addSubview(view)
        }
        anotherButton = another
        promote.frame.origin = NSPoint(x: width - inset - promote.frame.width, y: bottom)
        cancel.frame.origin = NSPoint(x: promote.frame.minX - Theme.Space.sm - cancel.frame.width, y: bottom)
        content.addSubview(cancel)
        content.addSubview(promote)
        promoteButton = promote
        another.nextKeyView = cancel
        cancel.nextKeyView = promote
        promote.nextKeyView = another

        let size = NSSize(width: width, height: height)
        content.frame = NSRect(origin: .zero, size: size)
        let window = NSPanel(contentRect: content.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = Theme.appearance
        window.backgroundColor = Theme.Color.base
        window.contentView = content
        return window
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.sizeToFit()
        button.frame.size.width = max(button.frame.width, 88)
        return button
    }
}
