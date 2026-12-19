import Foundation

/// A Markdown leaf, including its place in a list. Foundation supplies the
/// nesting and numbering, but SwiftUI Text only draws the inline attributes.
struct ThreadBlock: Equatable {
    enum Style: Equatable {
        case paragraph, heading(Int), code(String?), rule, tableRow(header: Bool)
    }

    var content: AttributedString
    var style = Style.paragraph
    var marker: String?
    var depth = 0
    var quoted = false
    var cells: [AttributedString] = []

    static func parse(_ source: String) -> [Self] {
        guard let message = try? AttributedString(markdown: source), !message.characters.isEmpty else {
            return [Self(content: AttributedString(source))]
        }
        var blocks: [Self] = []
        var marked: Set<Int> = []
        var row: (id: Int, block: ThreadBlock, cells: [AttributedString])?
        for (intent, range) in message.runs[\.presentationIntent] {
            var block = Self(content: AttributedString(message[range]))
            let components = intent?.components ?? []
            var column: Int?
            var rowID: Int?
            var width = 0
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
                case .tableCell(let index): column = index
                case .tableHeaderRow, .tableRow:
                    rowID = component.identity
                    block.style = .tableRow(header: component.kind == .tableHeaderRow)
                case .table(let columns): width = columns.count
                default: break
                }
            }
            block.content.presentationIntent = nil
            if case .code = block.style {
                if block.content.characters.last == "\n" { block.content.characters.removeLast() }
            } else {
                block.content = inline(block.content)
            }
            if let previous = row, previous.id != rowID {
                blocks.append(previous.block.joining(previous.cells))
                row = nil
            }
            if let rowID, let column, (0..<width).contains(column) {
                if row == nil { row = (rowID, block, Array(repeating: AttributedString(), count: width)) }
                row?.cells[column] = block.content
            } else {
                blocks.append(block)
            }
        }
        if let row { blocks.append(row.block.joining(row.cells)) }
        return blocks
    }

    // Foundation omits empty cells. Keep their place even when a row wraps.
    private func joining(_ cells: [AttributedString]) -> Self {
        var row = self
        row.cells = cells.map { $0.characters.isEmpty ? AttributedString("—") : $0 }
        row.content = AttributedString()
        for (index, cell) in row.cells.enumerated() {
            if index > 0 { row.content.append(AttributedString("  │  ")) }
            row.content.append(cell)
        }
        return row
    }

    enum Change { case added, removed }

    /// A changed line of a diff. Its file names aren't changes.
    static func change(_ line: Substring) -> Change? {
        if line.hasPrefix("+++ ") || line.hasPrefix("--- ") { return nil }
        return line.hasPrefix("+") ? .added : line.hasPrefix("-") ? .removed : nil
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

/// Keep the citation with the draft so it survives a change of space.
struct ThreadQuote {
    let line: String

    init?(_ passage: String) {
        guard let first = passage.split(whereSeparator: \.isNewline).first(where: { !$0.allSatisfy(\.isWhitespace) }) else { return nil }
        let text = first.trimmingCharacters(in: .whitespaces)
        line = text.count > 160 ? String(text.prefix(159)) + "…" : text
    }

    func adding(to draft: String) -> String {
        "> «\(line)»\n\n" + Self.removing(from: draft)
    }

    static func prefix(in draft: String) -> String? {
        guard draft.hasPrefix("> «"), let end = draft.firstIndex(of: "\n"), draft[..<end].hasSuffix("»"),
              draft[end...].hasPrefix("\n\n") else { return nil }
        return String(draft[...end]) + "\n"
    }

    static func removing(from draft: String) -> String {
        guard let prefix = prefix(in: draft) else { return draft }
        return String(draft.dropFirst(prefix.count))
    }

    /// Sent beside a photo, a quote can end the message: its empty lines are trimmed.
    static func split(_ message: String) -> (quote: String?, body: String) {
        guard let prefix = prefix(in: message + "\n\n") else { return (nil, message) }
        return (prefix.dropFirst(2).trimmingCharacters(in: .newlines), String(message.dropFirst(prefix.count)))
    }
}
