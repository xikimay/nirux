import AppKit

/// Close…'s list: the tasks under Finished, the ones that hold no work first and checked, the others with what they
/// hold, for the user to check. Each says the agents closing it ends.
@MainActor
final class FinishedClosePreview: NSObject {
    struct Entry: Equatable {
        let id: String
        let title: String
        /// How its work ended, what it still holds, the agents closing it ends.
        let detail: String
        let holdsWork: Bool
    }

    static func entries(_ infos: [WorkspaceInfo], agents: [String: [WorkspaceClosePolicy.LiveAgent]] = [:]) -> [Entry] {
        let entries = infos.compactMap { info in
            info.finish.map { finish in
                let ends = agents[info.id].flatMap { $0.isEmpty ? nil : $0 }
                    .map { "ends " + $0.map { "\($0.agent.name) (\($0.statusDescription))" }.joined(separator: ", ") }
                return Entry(
                    id: info.id, title: info.title, detail: ([finish.reason] + [info.workLeft, ends].compactMap { $0 }).joined(separator: " · "),
                    holdsWork: info.workLeft != nil
                )
            }
        }
        return entries.filter { !$0.holdsWork } + entries.filter(\.holdsWork)
    }

    let view: NSView
    private let boxes: [(id: String, box: NSButton)]
    /// The count checked, as a box changes.
    private let onChange: (Int) -> Void

    var checkedIDs: [String] { boxes.filter { $0.box.state == .on }.map(\.id) }

    init(entries: [Entry], onChange: @escaping (Int) -> Void = { _ in }) {
        let width: CGFloat = 420
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        boxes = entries.map { entry in
            let box = NSButton(checkboxWithTitle: entry.title, target: nil, action: nil)
            box.identifier = NSUserInterfaceItemIdentifier("nirux.finishedClose.\(entry.id)")
            box.state = entry.holdsWork ? .off : .on
            box.lineBreakMode = .byTruncatingTail
            box.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let detail = NSTextField(labelWithString: entry.detail)
            detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            detail.textColor = entry.holdsWork ? .systemOrange : .secondaryLabelColor
            detail.lineBreakMode = .byTruncatingTail
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let item = NSStackView(views: [box, detail])
            item.orientation = .vertical
            item.alignment = .leading
            item.spacing = 1
            stack.addArrangedSubview(item)
            item.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -8).isActive = true
            detail.leadingAnchor.constraint(equalTo: item.leadingAnchor, constant: 20).isActive = true
            detail.trailingAnchor.constraint(lessThanOrEqualTo: item.trailingAnchor).isActive = true
            return (entry.id, box)
        }
        self.onChange = onChange
        stack.frame.size.width = width
        let height = stack.fittingSize.height
        if height > 260 {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 260))
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false
            // A stack view is flipped: the list starts at the top.
            stack.frame = NSRect(x: 0, y: 0, width: width - 16, height: height)
            scroll.documentView = stack
            view = scroll
        } else {
            stack.frame = NSRect(x: 0, y: 0, width: width, height: height)
            view = stack
        }
        super.init()
        for (_, box) in boxes {
            box.target = self
            box.action = #selector(boxChanged)
        }
    }

    @objc private func boxChanged() {
        onChange(checkedIDs.count)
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
