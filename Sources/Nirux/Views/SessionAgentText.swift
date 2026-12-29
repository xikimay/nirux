import AppKit

/// An agent's transcript as text to read, select and copy.
@MainActor
enum SessionAgentText {
    /// `isFirst`: a call that follows no other. `elapsed`: how long it has run, while it runs.
    static func paragraphs(of entry: SessionAgentTranscript.Entry, isFirst: Bool, elapsed: String?) -> NSAttributedString {
        switch entry {
        case .asked(let text): asked(text)
        case .wrote(let text): prose(text)
        case .called(let call): line(call, isFirst: isFirst, elapsed: elapsed)
        case .skipped: paragraph("Earlier steps aren’t shown", font: Theme.Font.caption, color: Theme.Color.textTertiary)
        }
    }

    private static func paragraph(_ text: String, font: NSFont, color: NSColor, style: NSParagraphStyle = spaced()) -> NSAttributedString {
        NSAttributedString(string: text + "\n", attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    private static func spaced(before: CGFloat = Theme.Space.md, in block: NSTextBlock? = nil) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        style.paragraphSpacingBefore = before
        style.textBlocks = [block].compactMap(\.self)
        return style
    }

    // MARK: - What it was asked

    private static func asked(_ text: String) -> NSAttributedString {
        let block = RoundedTextBlock()
        let result = NSMutableAttributedString(attributedString: paragraph(
            "What it was asked", font: Theme.Font.caption, color: Theme.Color.textSecondary, style: spaced(before: 0, in: block)
        ))
        result.append(formatted(text, first: Theme.Space.xs, in: block))
        return result
    }

    // MARK: - What it wrote

    private static func prose(_ text: String) -> NSAttributedString { formatted(text, first: Theme.Space.md) }

    /// Markdown's emphasis, code and headings; the rest reads as written.
    private static func formatted(_ text: String, first: CGFloat, in block: NSTextBlock? = nil) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var isCode = false
        var before = first
        for line in text.components(separatedBy: .newlines) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                isCode.toggle()
                continue
            }
            guard !line.allSatisfy(\.isWhitespace) || isCode else {
                before = Theme.Space.sm
                continue
            }
            let style = spaced(before: before, in: block)
            before = 0
            let isVerbatim = isCode || line.hasPrefix("|")
            let heading = isVerbatim ? nil : line.wholeMatch(of: /#{1,6}\s+(.*)/)?.1
            result.append(
                isVerbatim ? paragraph(line, font: Theme.Font.code, color: Theme.Color.textPrimary, style: style)
                    : inline(heading.map(String.init) ?? line, font: heading == nil ? Theme.Font.prose : Theme.Font.proseEmphasized, style: style)
            )
        }
        return result
    }

    private static func inline(_ line: String, font: NSFont, style: NSParagraphStyle) -> NSAttributedString {
        let plain = paragraph(line, font: font, color: Theme.Color.textPrimary, style: style)
        guard line.contains(where: "*_`[~\\".contains),
              let parsed = try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return plain }
        let result = NSMutableAttributedString()
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Theme.Color.textPrimary, .paragraphStyle: style]
        for (link, range) in parsed.runs[\.link] {
            for run in parsed[range].runs {
                let intent = run.inlinePresentationIntent ?? []
                var attributes = base
                if intent.contains(.code) {
                    attributes[.font] = Theme.Font.code
                    attributes[.backgroundColor] = Theme.Color.fillPressed
                } else if intent.contains(.stronglyEmphasized) {
                    attributes[.font] = Theme.Font.proseEmphasized
                } else if intent.contains(.emphasized) {
                    attributes[.font] = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                }
                result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
            }
            if let link, link.absoluteString != String(parsed[range].characters) {
                result.append(NSAttributedString(string: " (\(link.absoluteString))", attributes: base))
            }
        }
        result.append(NSAttributedString(string: "\n", attributes: [.font: font, .paragraphStyle: style]))
        return result
    }

    // MARK: - What it ran

    /// One line for a call, whole while it runs.
    private static func line(_ call: SessionAgentTranscript.Call, isFirst: Bool, elapsed: String?) -> NSAttributedString {
        let isRunning = elapsed != nil
        let bar = NSTextBlock()
        bar.setContentWidth(100, type: .percentageValueType)
        bar.setWidth(2, type: .absoluteValueType, for: .border, edge: .minX)
        bar.setBorderColor(isRunning ? Theme.Color.working : Theme.Color.lineStrong, for: .minX)
        bar.setWidth(Theme.Space.md, type: .absoluteValueType, for: .padding, edge: .minX)
        bar.setWidth(isFirst ? Theme.Space.md : 0, type: .absoluteValueType, for: .margin, edge: .minY)
        let style = spaced(before: 0, in: bar)
        if !isRunning { style.lineBreakMode = .byTruncatingTail }
        let result = NSMutableAttributedString(string: call.tool, attributes: [.font: Theme.Font.monoEmphasized, .foregroundColor: Theme.Color.textPrimary])
        func add(_ text: String, _ color: NSColor) {
            result.append(NSAttributedString(string: " " + text, attributes: [.font: Theme.Font.mono, .foregroundColor: color]))
        }
        if let target = call.target { add(target, isRunning ? Theme.Color.textPrimary : Theme.Color.textSecondary) }
        if let elapsed { add(elapsed.isEmpty ? "running" : "running\u{A0}·\u{A0}\(elapsed)", Theme.Color.working) }
        result.append(NSAttributedString(string: "\n"))
        result.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: result.length))
        return result
    }
}

extension SessionAgentTranscript.Entry {
    var isCall: Bool { if case .called = self { true } else { false } }
}

/// The card behind what an agent was asked.
private final class RoundedTextBlock: NSTextBlock {
    override init() {
        super.init()
        setContentWidth(100, type: .percentageValueType)
        for edge in [NSRectEdge.minX, .maxX, .minY, .maxY] { setWidth(Theme.Space.md, type: .absoluteValueType, for: .padding, edge: edge) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func drawBackground(withFrame frame: NSRect, in view: NSView?, characterRange: NSRange, layoutManager: NSLayoutManager) {
        Theme.Color.surface.setFill()
        NSBezierPath(roundedRect: frame, xRadius: Theme.Radius.card, yRadius: Theme.Radius.card).fill()
    }
}
