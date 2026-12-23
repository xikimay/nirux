import AppKit

/// Target of Edit > Undo and Redo. It acts only on a native text field or
/// text view in a panel (palette, rename, workspace context, settings, and
/// the text prompts of modal alerts), and on the decisions taken in Knowledge
/// while it has the keyboard.
///
/// The main window's text is left out on purpose: WebKit records the edits of every
/// browser and editor column on the main window's single undo manager, so a
/// window-level undo there could revert text in a column other than the
/// focused one. Monaco and web apps that implement undo in JavaScript receive
/// Cmd+Z directly (see WebContentKeyRouting); native undo in page form fields
/// and the address bar would need a separate undo manager per column.
@MainActor
final class PanelTextUndo: NSObject, NSMenuItemValidation {
    static let shared = PanelTextUndo()

    private let keyWindow: @MainActor () -> NSWindow?

    init(keyWindow: @escaping @MainActor () -> NSWindow? = { NSApp.keyWindow }) {
        self.keyWindow = keyWindow
        super.init()
    }

    /// Explicit menu targets are disabled during a modal session unless they
    /// opt in, which would leave NSAlert text prompts without undo.
    @objc var worksWhenModal: Bool { true }

    private var undoManager: UndoManager? {
        let window = keyWindow()
        if let knowledge = window?.firstResponder as? KnowledgeView { return knowledge.decisions }
        guard window is NSPanel, let textView = window?.firstResponder as? NSTextView else { return nil }
        return textView.undoManager
    }

    @objc func undo(_ sender: Any?) {
        undoManager?.undo()
    }

    @objc func redo(_ sender: Any?) {
        undoManager?.redo()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undo(_:)): undoManager?.canUndo == true
        case #selector(redo(_:)): undoManager?.canRedo == true
        default: false
        }
    }
}
