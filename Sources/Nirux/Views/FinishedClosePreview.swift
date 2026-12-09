import AppKit

/// Close…'s list: the tasks under Finished, the ones that hold no work first and checked, the others with what they
/// hold, for the user to check.
@MainActor
final class FinishedClosePreview {
    struct Entry: Equatable {
        let id: String
        let title: String
        /// How its work ended, then what it still holds.
        let detail: String
        let holdsWork: Bool
    }

    static func entries(_ infos: [WorkspaceInfo]) -> [Entry] {
        let entries = infos.compactMap { info in
            info.finish.map { finish in
                Entry(
                    id: info.id, title: info.title, detail: ([finish.reason] + [info.workLeft].compactMap { $0 }).joined(separator: " · "),
                    holdsWork: info.workLeft != nil
                )
            }
        }
        return entries.filter { !$0.holdsWork } + entries.filter(\.holdsWork)
    }

    let view: NSView
    private let boxes: [(id: String, box: NSButton)]

    var checkedIDs: [String] { boxes.filter { $0.box.state == .on }.map(\.id) }

    init(entries: [Entry]) {
        let width: CGFloat = 420
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        boxes = entries.map { entry in
            let box = NSButton(checkboxWithTitle: entry.title, target: nil, action: nil)
            box.identifier = NSUserInterfaceItemIdentifier("nirux.finishedClose.\(entry.id)")
            box.state = entry.holdsWork ? .off : .on
            box.lineBreakMode = .byTruncatingTail
            let detail = NSTextField(labelWithString: entry.detail)
            detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            detail.textColor = entry.holdsWork ? .systemOrange : .secondaryLabelColor
            detail.lineBreakMode = .byTruncatingTail
            let item = NSStackView(views: [box, detail])
            item.orientation = .vertical
            item.alignment = .leading
            item.spacing = 1
            item.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            box.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stack.addArrangedSubview(item)
            item.widthAnchor.constraint(equalToConstant: width - 20).isActive = true
            detail.leadingAnchor.constraint(equalTo: item.leadingAnchor, constant: 20).isActive = true
            return (entry.id, box)
        }
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        let height = stack.fittingSize.height
        guard height > 260 else {
            stack.frame = NSRect(x: 0, y: 0, width: width, height: height)
            view = stack
            return
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 260))
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        // A stack view is flipped: the list starts at the top.
        stack.frame = NSRect(x: 0, y: 0, width: width - 16, height: height)
        scroll.documentView = stack
        view = scroll
    }
}

extension DailyPass.Finish {
    /// How its work ended, in the words of its row.
    var reason: String {
        switch self {
        case .merged(let number): "Merged #\(number)"
        case .closedUnmerged(let number): "Closed unmerged #\(number)"
        case .resultSent: "Result sent"
        }
    }
}
