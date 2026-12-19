import AppKit

/// The floating window of the search panels: a field above a table. A click
/// outside closes it.
@MainActor
final class SearchPanelWindow {
    struct Colors {
        var background = Theme.Color.base.withAlphaComponent(0.98)
        var border = NSColor.white.withAlphaComponent(0.08)
        var fieldRow = NSColor.white.withAlphaComponent(0.03)
        var line = NSColor.white.withAlphaComponent(0.06)
        var text = NSColor.white
    }

    /// The keys a panel answers itself while its field is typed in.
    enum Key {
        case cancel
        case commit
        case move(by: Int)

        init?(_ event: NSEvent) {
            switch event.keyCode {
            case 0x35: self = .cancel
            case 0x24, 0x4C: self = .commit // Return, numpad Enter
            case 0x7E: self = .move(by: -1)
            case 0x7D: self = .move(by: 1)
            default: return nil
            }
        }
    }

    static let fieldRowHeight: CGFloat = 44

    let panel: NSPanel
    let content: NSView
    let field = NSTextField()
    let table = NSTableView()

    private let size: NSSize
    private let colors: Colors
    private var monitors: [Any] = []

    var isVisible: Bool { panel.isVisible }

    /// Whether an input method is composing in the field: it keeps its keys.
    var isComposing: Bool { (field.currentEditor() as? NSTextView)?.hasMarkedText() == true }

    /// `tableInsets`: the room above and below the table.
    init(size: NSSize, icon: String, placeholder: String, tableInsets: (top: CGFloat, bottom: CGFloat), colors: Colors = Colors()) {
        self.size = size
        self.colors = colors
        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isMovable = false
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.appearance = Theme.appearance
        panel.becomesKeyOnlyIfNeeded = false

        content = NSView(frame: NSRect(origin: .zero, size: size))
        content.wantsLayer = true
        content.layer?.cornerRadius = Theme.Radius.panel
        content.layer?.backgroundColor = colors.background.cgColor
        content.layer?.borderWidth = 1
        content.layer?.borderColor = colors.border.cgColor
        content.layer?.masksToBounds = true

        let fieldRow = NSView(frame: NSRect(
            x: 0, y: size.height - Self.fieldRowHeight, width: size.width, height: Self.fieldRowHeight
        ))
        fieldRow.wantsLayer = true
        fieldRow.layer?.backgroundColor = colors.fieldRow.cgColor
        fieldRow.addSubview(PaletteIconView(.symbol(icon), frame: NSRect(x: 14, y: 10, width: 24, height: 24)))
        field.font = Theme.Font.input
        field.textColor = colors.text
        field.backgroundColor = .clear
        field.isBezeled = false
        field.focusRingType = .none
        field.drawsBackground = false
        field.placeholderString = placeholder
        field.frame = NSRect(x: 42, y: 10, width: size.width - 56, height: 24)
        fieldRow.addSubview(field)
        content.addSubview(fieldRow)

        let scroll = NSScrollView(frame: NSRect(
            x: 0, y: tableInsets.bottom, width: size.width, height: size.height - tableInsets.top - tableInsets.bottom
        ))
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        table.headerView = nil
        table.backgroundColor = .clear
        table.gridStyleMask = []
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.rowSizeStyle = .custom
        table.selectionHighlightStyle = .regular
        table.allowsMultipleSelection = false
        table.style = .plain
        let column = NSTableColumn()
        column.resizingMask = .autoresizingMask
        column.width = size.width
        table.addTableColumn(column)
        scroll.documentView = table
        content.addSubview(scroll)

        panel.contentView = content
    }

    /// A one-point line across the panel.
    func addLine(at y: CGFloat) {
        let line = NSView(frame: NSRect(x: 0, y: y, width: size.width, height: 1))
        line.wantsLayer = true
        line.layer?.backgroundColor = colors.line.cgColor
        content.addSubview(line)
    }

    /// Shows the panel over `window`, its field focused. Until `close`,
    /// `onKey` gets every key first (nil: it took it), and `onClickOutside`
    /// hears a click in another window.
    func show(
        over window: NSWindow,
        onKey: @escaping @MainActor (NSEvent) -> NSEvent?,
        onClickOutside: @escaping @MainActor () -> Void
    ) {
        let frame = window.frame
        panel.setFrame(
            NSRect(
                x: frame.origin.x + (frame.width - size.width) / 2,
                y: frame.origin.y + frame.height * 0.55,
                width: size.width, height: size.height
            ),
            display: true
        )
        removeMonitors()
        monitors = [
            NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: onKey),
            NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak panel] event in
                if event.window !== panel { onClickOutside() }
                return event
            }
        ].compactMap(\.self)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    func close() {
        removeMonitors()
        panel.orderOut(nil)
    }

    func select(row: Int) {
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    func moveSelection(by step: Int) {
        guard table.numberOfRows > 0 else { return }
        select(row: min(max(table.selectedRow + step, 0), table.numberOfRows - 1))
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }
}
