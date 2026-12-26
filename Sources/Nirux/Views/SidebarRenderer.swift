import AppKit

/// Formatting + rendering helpers for the sidebar's workspace cards (and the
/// few other surfaces that describe a column or a wait): column icons and
/// names, git diff stats, PR state, CI status, review decision, attention
/// colors — this file is the single source of truth for how any of that
/// looks.
@MainActor
enum SidebarRenderer {

    // MARK: - Diff stats

    private static func digitsBefore(_ word: String, in raw: String) -> Substring? {
        let target = " " + word
        var searchStart = raw.startIndex
        while let found = raw.range(of: target, range: searchStart..<raw.endIndex) {
            var numStart = found.lowerBound
            while numStart > raw.startIndex {
                let prev = raw.index(before: numStart)
                let scalar = raw[prev]
                guard scalar.isASCII && scalar.isNumber else { break }
                numStart = prev
            }
            if numStart < found.lowerBound {
                return raw[numStart..<found.lowerBound]
            }
            searchStart = found.upperBound
        }
        return nil
    }

    /// Format "2 files changed, 42 insertions(+), 8 deletions(-)" → "2 files, +42 -8"
    static func formatDiffStats(_ raw: String) -> String {
        guard let filesNum = digitsBefore("file", in: raw) else { return raw }
        let ins = digitsBefore("insertion", in: raw)
        let del = digitsBefore("deletion", in: raw)
        switch (ins, del) {
        case (nil, nil): return "\(filesNum) files"
        case (let i?, nil): return "\(filesNum) files, +\(i)"
        case (nil, let d?): return "\(filesNum) files, -\(d)"
        case (let i?, let d?): return "\(filesNum) files, +\(i) -\(d)"
        }
    }

    /// The card's diff: "+214 −38" in green and red, "3 files" when only
    /// binary files changed, git's own text when it can't be read.
    static func diffAttributedString(_ raw: String) -> NSAttributedString {
        let font = Theme.Font.mono
        func number(_ word: String) -> String? {
            digitsBefore(word, in: raw).map(String.init)
        }
        let insertions = number("insertion")
        let deletions = number("deletion")
        guard insertions != nil || deletions != nil else {
            let files = number("file").map { "\($0) files" } ?? raw
            return NSAttributedString(string: files, attributes: [.font: font, .foregroundColor: Theme.SidebarColor.textSecondary])
        }
        let result = NSMutableAttributedString()
        if let insertions {
            result.append(NSAttributedString(string: "+\(insertions)", attributes: [
                .font: font, .foregroundColor: Theme.SidebarColor.success
            ]))
        }
        if let deletions {
            if result.length > 0 { result.append(NSAttributedString(string: " ", attributes: [.font: font])) }
            result.append(NSAttributedString(string: "\u{2212}\(deletions)", attributes: [
                .font: font, .foregroundColor: Theme.SidebarColor.error
            ]))
        }
        return result
    }

    // MARK: - PR state / CI / review decision

    static func prStateDisplay(_ pullRequest: PRInfo) -> (text: String, color: NSColor) {
        if pullRequest.isDraft {
            return ("draft", Theme.SidebarColor.textSecondary)
        }
        switch pullRequest.state {
        case .merged: return ("merged", Theme.SidebarColor.done)
        case .closed: return ("closed", Theme.SidebarColor.textSecondary)
        case .open: return ("open", Theme.SidebarColor.textSecondary)
        }
    }

    /// The card's one check sign for a CI rollup, and its words: a running
    /// check is grey, never amber.
    static func ciStatusDisplay(_ ciStatus: String) -> (symbol: String?, color: NSColor, text: String) {
        switch ciStatus {
        case "SUCCESS":
            return (Theme.Symbol.checksPassed, Theme.SidebarColor.success, "passed")
        case "FAILURE":
            return (Theme.Symbol.checksFailed, Theme.SidebarColor.error, "failed")
        case "PENDING":
            return (Theme.Symbol.checksRunning, Theme.SidebarColor.textSecondary, "running")
        default:
            return (nil, Theme.SidebarColor.textSecondary, ciStatus.lowercased())
        }
    }

    /// Review decision or conflict, for the pull request's tooltip. Nil when
    /// there's nothing meaningful to say (no decision and no conflict).
    static func reviewDecisionText(reviewDecision: String?, mergeable: String?) -> String? {
        if mergeable == "CONFLICTING" { return "conflict" }
        switch reviewDecision {
        case "APPROVED": return "approved"
        case "CHANGES_REQUESTED": return "changes requested"
        case "REVIEW_REQUIRED": return "review requested"
        default: return nil
        }
    }

    /// "#142 open · checks failed · conflict": what the card's PR sign
    /// stands for.
    static func pullRequestToolTip(_ pullRequest: PRInfo) -> String {
        var parts = ["Pull request #\(pullRequest.number) \(prStateDisplay(pullRequest).text)"]
        if let ciStatus = pullRequest.ciStatus { parts.append("checks \(ciStatusDisplay(ciStatus).text)") }
        if let review = reviewDecisionText(reviewDecision: pullRequest.reviewDecision, mergeable: pullRequest.mergeable) {
            parts.append(review)
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Attention

    /// The color of an attention signal: amber only for a wait on the user.
    static func color(for signal: AttentionSignal) -> NSColor {
        switch signal {
        case .waiting: return Theme.Color.waiting
        case .error: return Theme.Color.error
        case .finished: return Theme.Color.textSecondary
        }
    }

    // MARK: - Column icons

    private struct SymbolKey: Hashable {
        let name: String
        let color: NSColor
        let pointSizeTenths: Int
    }

    private static var symbolCache: [SymbolKey: NSImage] = [:]

    /// An SF Symbol in one color.
    static func symbol(_ name: String, color: NSColor, pointSize: CGFloat = 10) -> NSImage? {
        let key = SymbolKey(name: name, color: color, pointSizeTenths: Int((pointSize * 10).rounded()))
        if let cached = symbolCache[key] { return cached }
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let configured = symbol.withSymbolConfiguration(config) else { return nil }
        if symbolCache.count >= 256 { symbolCache.removeAll(keepingCapacity: true) }
        symbolCache[key] = configured
        return configured
    }

    /// Icon of a column chip (web globe, agent app icon, or process-
    /// specific SF symbol).
    static func columnIcon(for column: ColumnInfo, color: NSColor) -> NSImage? {
        if column.isEditor {
            return symbol(Theme.Symbol.editor, color: color)
        }
        if column.isProjectBoard {
            return symbol(Theme.Symbol.projectBoard, color: color)
        }
        if column.isBranchReview {
            return symbol(Theme.Symbol.branchReview, color: color)
        }
        if column.isWebView {
            return symbol(Theme.Symbol.browser, color: color)
        }
        guard let processName = (column.deferredAgent?.agent.rawValue ?? column.processName)?.lowercased() else {
            return symbol(Theme.Symbol.terminal, color: color)
        }
        if let agent = CodingAgent(rawValue: processName) {
            return agent.appIcon ?? symbol(agent.symbolName, color: color)
        }
        switch processName {
        case "vim", "nvim", "vi", "helix", "hx", "nano", "emacs":
            return symbol("pencil.line", color: color)
        case "ssh", "mosh":
            return symbol("network", color: color)
        case "htop", "top", "btop":
            return symbol("chart.bar", color: color)
        default:
            return symbol(Theme.Symbol.terminal, color: color)
        }
    }

    /// What a column holds, in a word or two: the file, the page, the
    /// process.
    static func columnName(_ column: ColumnInfo) -> String {
        if column.isEditor { return column.editorFileName ?? "editor" }
        if column.isProjectBoard { return "Board" }
        if column.isBranchReview { return "Branch Review" }
        if column.isWebView { return column.webTitle?.isEmpty == false ? column.webTitle! : "web" }
        return column.deferredAgent?.agent.rawValue ?? column.stuck?.agentName ?? column.processName ?? "shell"
    }

    /// Chip tooltip: what exactly the agent waits on ("Bash: git push").
    static func attentionTooltip(for column: ColumnInfo) -> String? {
        column.deferredAgent?.tooltip ?? column.attentionToolTip
    }

    /// A filled circle, for the dots inside chips. Drawn now, at 2×: no
    /// drawing closure for AppKit to call later, on whatever thread.
    /// `isHollow`: a ring, as the space picker draws an empty space.
    static func dot(_ color: NSColor, diameter: CGFloat, isHollow: Bool = false) -> NSImage {
        let size = NSSize(width: diameter, height: diameter)
        let pixels = Int(ceil(diameter * 2))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return NSImage(size: size) }
        if isHollow {
            let lineWidth: CGFloat = 3 // 1.5 pt at 2x
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(lineWidth)
            context.strokeEllipse(in: CGRect(x: 0, y: 0, width: pixels, height: pixels).insetBy(dx: lineWidth / 2, dy: lineWidth / 2))
        } else {
            context.setFillColor(color.cgColor)
            context.fillEllipse(in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        }
        guard let image = context.makeImage() else { return NSImage(size: size) }
        return NSImage(cgImage: image, size: size)
    }
}

extension NSTextField {
    /// A one-line sidebar label: styled text never wraps its last word onto
    /// a line below the frame; it truncates at the tail (or clips).
    @MainActor
    static func sidebarLine(_ text: NSAttributedString, lineBreakMode: NSLineBreakMode = .byTruncatingTail) -> NSTextField {
        // The string's paragraph style decides, not the field's.
        let line = NSMutableAttributedString(attributedString: text)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = lineBreakMode
        line.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: line.length))
        let label = NSTextField(labelWithAttributedString: line)
        label.maximumNumberOfLines = 1
        label.cell?.wraps = false
        label.cell?.isScrollable = false
        label.lineBreakMode = lineBreakMode
        return label
    }
}

/// Sidebar text that wraps: lines of one height, at most `maxLines` of
/// them, the last one cut with "…". `lineCount` says how many a width
/// takes before any view exists (`SidebarCardLayout` sizes rows with it),
/// `label` draws them.
@MainActor
enum SidebarWrappedText {
    /// `text` wrapping by words, every line `lineHeight` tall. `indent`
    /// hangs the lines after the first (a list item under its marker,
    /// which a tab follows).
    static func wrapping(_ text: NSAttributedString, lineHeight: CGFloat, indent: CGFloat = 0) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: text)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        if indent > 0 {
            paragraph.headIndent = indent
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
            paragraph.defaultTabInterval = indent
        }
        result.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: result.length))
        return result
    }

    /// One cell measures every text: what a label of that width lays out.
    private static let measuringCell: NSTextFieldCell = {
        let cell = NSTextFieldCell(textCell: "")
        cell.wraps = true
        cell.isScrollable = false
        cell.lineBreakMode = .byWordWrapping
        return cell
    }()

    /// How many lines `text` takes in a label `width` wide, `maxLines` at
    /// most.
    static func lineCount(
        _ text: NSAttributedString, width: CGFloat, lineHeight: CGFloat, maxLines: Int, indent: CGFloat = 0
    ) -> Int {
        guard maxLines > 1, width > 0, text.length > 0 else { return 1 }
        measuringCell.attributedStringValue = wrapping(text, lineHeight: lineHeight, indent: indent)
        let height = measuringCell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 100_000)).height
        return min(maxLines, max(1, Int((height / lineHeight).rounded())))
    }

    /// The height of those lines.
    static func height(
        _ text: NSAttributedString, width: CGFloat, lineHeight: CGFloat, maxLines: Int, indent: CGFloat = 0
    ) -> CGFloat {
        CGFloat(lineCount(text, width: width, lineHeight: lineHeight, maxLines: maxLines, indent: indent)) * lineHeight
    }

    /// `text` cut to the longest run of its whole words that fits `maxLines` lines of a label `width` wide, "…"
    /// after it. Nil where the label's own cut says more: the text fits whole, one word alone would be kept
    /// ("Next…"), or the word left out is wider than half a line (a file's name).
    static func cutAtWord(_ text: NSAttributedString, width: CGFloat, lineHeight: CGFloat, maxLines: Int) -> NSAttributedString? {
        guard width > 0 else { return nil }
        // A line holds fewer characters than it has points: what is past them can't show.
        let string = String(text.string.prefix(maxLines * Int(width) + 1))
        let text = text.attributedSubstring(from: NSRange(string.startIndex..., in: string))
        func fits(_ text: NSAttributedString) -> Bool {
            lineCount(text, width: width, lineHeight: lineHeight, maxLines: maxLines + 1) <= maxLines
        }
        guard !fits(text) else { return nil }
        let words = string.split(separator: " ").filter { !$0.allSatisfy(\.separatesWords) }
        guard words.count > 1 else { return nil }
        let second = words[1].startIndex
        func cut(at end: String.Index) -> NSAttributedString {
            // A comma or a dash goes with the words left out; "95%" and "C++" stay whole.
            let last = string[second..<end].lastIndex { !$0.separatesWords } ?? second
            let kept = NSRange(string.startIndex...last, in: string)
            let result = NSMutableAttributedString(attributedString: text.attributedSubstring(from: kept))
            result.append(NSAttributedString(string: "…", attributes: text.attributes(at: kept.length - 1, effectiveRange: nil)))
            return result
        }
        let ends = string.indices.filter { $0 > second && string[$0] == " " }
        // The longer the run, the wider: the runs that fit come first.
        var fitting: (run: NSAttributedString, end: String.Index)?
        var (low, high) = (0, ends.count)
        while low < high {
            let middle = (low + high) / 2
            let run = cut(at: ends[middle])
            if fits(run) { (fitting, low) = ((run, ends[middle]), middle + 1) } else { high = middle }
        }
        guard let fitting else { return nil }
        let leftOut = string[fitting.end...].drop { $0 == " " }.prefix { $0 != " " }
        let leftOutWidth = text.attributedSubstring(from: NSRange(leftOut.startIndex..<leftOut.endIndex, in: string)).size().width
        return leftOutWidth > width / 2 ? nil : fitting.run
    }

    /// Where a label `width` wide prints `range` of its text: a frame per line, down from its top left corner.
    static func frames(of range: NSRange, in text: NSAttributedString, width: CGFloat, maxLines: Int) -> [NSRect] {
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = SidebarExpandedMetrics.labelInset
        container.maximumNumberOfLines = maxLines
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        var frames: [NSRect] = []
        manager.enumerateEnclosingRects(
            forGlyphRange: manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil),
            withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container
        ) { frame, _ in frames.append(frame) }
        return frames
    }

    static func label(_ text: NSAttributedString, lineHeight: CGFloat, maxLines: Int, indent: CGFloat = 0) -> NSTextField {
        let label = NSTextField(labelWithAttributedString: wrapping(text, lineHeight: lineHeight, indent: indent))
        label.maximumNumberOfLines = maxLines
        label.cell?.wraps = true
        label.cell?.isScrollable = false
        label.cell?.truncatesLastVisibleLine = true
        label.lineBreakMode = .byWordWrapping
        return label
    }
}
