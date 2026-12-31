import AppKit

@MainActor
final class FinishedClosePreview: NSObject {
    enum Group: String, CaseIterable {
        case resultSent = "Result sent"
        case merged = "Pull request merged"
        case closed = "Pull request closed without merging"
        case unverified = "Finish not verified"

        init(_ finish: DailyPass.Finish) {
            switch finish {
            case .resultSent: self = .resultSent
            case .merged: self = .merged
            case .closedUnmerged: self = .closed
            }
        }
    }

    struct Entry: Equatable {
        let id: String
        let title: String
        let group: Group
        let detail: String
        /// Text that goes with it, no reason to leave it unchecked.
        let unsent: [String]
        let startsChecked: Bool
        /// Nothing closes it from here.
        let isLocked: Bool

        /// `warnings`: what goes with it, or couldn't be checked. It closes only
        /// if the user checks it.
        init?(
            _ info: WorkspaceInfo, agents: [WorkspaceClosePolicy.LiveAgent] = [], mayHoldCommand: Bool = false, warnings: [String] = [],
            isLocked: Bool = false, verified: Bool = true
        ) {
            guard let finish = info.finish else { return nil }
            id = info.id
            title = info.title
            group = verified ? Group(finish) : .unverified
            startsChecked = info.workLeft == nil && warnings.isEmpty && !isLocked
            self.isLocked = isLocked
            unsent = WorkspaceClosePolicy.unsentDetails(agents) + (mayHoldCommand ? ["Any command typed in its terminal and not run goes with it."] : [])
            let ends = agents.map { "\($0.agent.name) (\($0.statusDescription))" }
            detail = ([verified ? finish.reason : nil, info.workLeft, ends.isEmpty ? nil : "ends " + ends.joined(separator: ", ")]
                .compactMap { $0 } + warnings).joined(separator: " · ")
        }
    }

    let view: NSView
    private let boxes: [(id: String, box: NSButton)]
    private let onChange: (Int) -> Void

    var checkedIDs: [String] { boxes.filter { $0.box.isEnabled && $0.box.state == .on }.map(\.id) }

    init(entries: [Entry], onChange: @escaping (Int) -> Void = { _ in }) {
        let width: CGFloat = 420
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        var rows: [(String, NSButton)] = []
        for group in Group.allCases {
            let members = entries.filter { $0.group == group }
            guard !members.isEmpty else { continue }
            let heading = NSTextField(labelWithString: group.rawValue)
            heading.font = .boldSystemFont(ofSize: NSFont.smallSystemFontSize)
            stack.addArrangedSubview(heading)
            for entry in members {
                let box = NSButton(checkboxWithTitle: entry.title, target: nil, action: nil)
                box.identifier = NSUserInterfaceItemIdentifier("nirux.finishedClose.\(entry.id)")
                box.isEnabled = !entry.isLocked
                box.state = entry.startsChecked ? .on : .off
                box.lineBreakMode = .byTruncatingTail
                box.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                let words = ([entry.detail] + entry.unsent).joined(separator: " · ")
                let detail = NSTextField(wrappingLabelWithString: words)
                detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                detail.textColor = entry.startsChecked ? Theme.Color.textSecondary : .niruxWarning
                detail.preferredMaxLayoutWidth = width - 48
                box.setAccessibilityHelp(words)
                detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                let item = NSStackView(views: [box, detail])
                item.orientation = .vertical
                item.alignment = .leading
                item.spacing = 1
                stack.addArrangedSubview(item)
                item.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -8).isActive = true
                detail.leadingAnchor.constraint(equalTo: item.leadingAnchor, constant: 20).isActive = true
                detail.trailingAnchor.constraint(lessThanOrEqualTo: item.trailingAnchor).isActive = true
                rows.append((entry.id, box))
            }
        }
        boxes = rows
        self.onChange = onChange
        stack.frame.size.width = width
        let height = stack.fittingSize.height
        if height > 260 {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 260))
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false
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
