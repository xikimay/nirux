import Foundation

/// A Markdown leaf, including its place in a list. Foundation supplies the
/// nesting and numbering, but SwiftUI Text only draws the inline attributes.
struct ThreadBlock: Equatable {
    enum Style: Equatable {
        case paragraph, heading(Int), code(String?), rule
    }

    var content: AttributedString
    var style = Style.paragraph
    var marker: String?
    var depth = 0
    var quoted = false

    static func parse(_ source: String) -> [Self] {
        guard let message = try? AttributedString(markdown: source), !message.characters.isEmpty else {
            return [Self(content: AttributedString(source))]
        }
        var blocks: [Self] = []
        var marked: Set<Int> = []
        for (intent, range) in message.runs[\.presentationIntent] {
            var block = Self(content: AttributedString(message[range]))
            let components = intent?.components ?? []
            for (index, component) in components.enumerated() {
                switch component.kind {
                case .header(let level): block.style = .heading(level)
                case .codeBlock(let language): block.style = .code(language)
                case .thematicBreak: block.style = .rule
                case .blockQuote: block.quoted = true
                case .listItem(let ordinal):
                    if block.depth == 0, marked.insert(component.identity).inserted {
                        let ordered = components.dropFirst(index + 1).first?.kind == .orderedList
                        block.marker = ordered ? "\(ordinal)." : "•"
                    }
                    block.depth += 1
                case .tableCell:
                    // Retain row and column boundaries instead of stacking disconnected cells.
                    return [Self(content: AttributedString(source))]
                default: break
                }
            }
            block.content.presentationIntent = nil
            if case .code = block.style {
                if block.content.characters.last == "\n" { block.content.characters.removeLast() }
            } else {
                block.content = inline(block.content)
            }
            blocks.append(block)
        }
        return blocks
    }

    private static func inline(_ text: AttributedString) -> AttributedString {
        var result = AttributedString()
        for run in text.runs {
            var part = AttributedString(text[run.range])
            if run.inlinePresentationIntent?.contains(.softBreak) == true {
                part = AttributedString("\n")
            } else if let link = run.link, !["https", "http", "mailto"].contains(link.scheme?.lowercased()) {
                // A Mac path is useful to copy even when the link label is only a file name.
                part.link = nil
                let path = link.absoluteString.removingPercentEncoding ?? link.absoluteString
                if String(part.characters) != path { part.append(AttributedString(" (\(path))")) }
                part.inlinePresentationIntent = .code
            }
            result.append(part)
        }
        return result
    }
}
