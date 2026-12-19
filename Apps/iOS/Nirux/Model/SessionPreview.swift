import Foundation
import NiruxCore

struct SessionPreview: Equatable {
    enum Change: Equatable {
        case message(String)
        case step(NiruxCloud.Step)
    }

    private(set) var change: Change?
    private(set) var question: String?

    init(journal: [NiruxCloud.Entry], question wait: NiruxCloud.Wait?) {
        var asking: String?
        if case .reply(let said)? = wait?.ask { asking = said }
        for entry in journal.reversed() {
            switch entry.data {
            case .steps(let steps, _):
                if let step = steps.last {
                    change = .step(step)
                    return
                }
            case .message(let author, let text, _, let images):
                let excerpt = String(text.suffix(512))
                let lines = TurnProse.linesFromTheEnd(of: excerpt).filter { $0.kind == .prose }
                if author == .agent, text == asking {
                    asking = nil
                    // A question can end with a list of choices.
                    let prose = lines.drop { TurnProse.listItemText($0.trimmed) != nil && !TurnProse.endsWithQuestionMark($0.trimmed) }
                    let line = prose.first?.trimmed ?? excerpt
                    if let split = line.range(of: ". ", options: .backwards) {
                        change = Self.clean(String(line[...split.lowerBound])).map(Change.message)
                        question = Self.clean(String(line[split.upperBound...]))
                        return
                    }
                    question = Self.clean(line)
                    if let prior = prose.dropFirst().first, let content = Self.clean(prior.trimmed) {
                        change = .message(content)
                        return
                    }
                } else {
                    if let content = Self.clean(lines.first?.trimmed ?? excerpt) {
                        change = .message(author == .user ? String(localized: "You · \(content)") : content)
                    } else if !images.isEmpty {
                        change = .message(String(localized: "Photo"))
                    }
                    return
                }
            default: continue
            }
        }
    }

    private static func clean(_ text: String) -> String? {
        AgentText.clean(AgentText.withoutMarks(text), maxLength: 180)
    }
}
