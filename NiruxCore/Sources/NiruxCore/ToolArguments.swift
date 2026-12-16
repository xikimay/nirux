import Foundation

/// A tool call's arguments, read one way by every tool: what is missing is nil, what is wrong is refused with its
/// sentence.
enum ToolArguments {
    static func string(_ arguments: [String: Any], _ key: String) -> String? {
        (arguments[key] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Nil when left out or blank.
    static func text(_ arguments: [String: Any], _ key: String, limit: Int) throws -> String? {
        guard let value = arguments[key], !(value is NSNull) else { return nil }
        return try text(value, key, limit: limit)
    }

    static func text(_ value: Any, _ key: String, limit: Int) throws -> String? {
        guard let raw = value as? String else { throw Plan.Problem("\(key) must be a string.") }
        guard let text = AgentText.clean(raw, maxLength: limit * 4) else { return nil }
        guard text.count <= limit else { throw Plan.Problem("\(key) must hold at most \(limit) characters.") }
        return text
    }

    /// Text kept on its lines, each cleaned.
    static func lines(_ arguments: [String: Any], _ key: String, limit: Int) throws -> String? {
        guard let value = arguments[key], !(value is NSNull) else { return nil }
        guard let raw = value as? String else { throw Plan.Problem("\(key) must be a string.") }
        let text = raw.components(separatedBy: .newlines).map { AgentText.clean($0, maxLength: limit * 4) ?? "" }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= limit else { throw Plan.Problem("\(key) must hold at most \(limit) characters.") }
        return text.isEmpty ? nil : text
    }

    static func texts(_ arguments: [String: Any], _ key: String, limit: Int) throws -> [String] {
        guard let value = arguments[key], !(value is NSNull) else { return [] }
        guard let items = value as? [Any] else { throw Plan.Problem("\(key) must list strings.") }
        return try items.map { item in
            guard let text = try text(item as Any, key, limit: limit) else { throw Plan.Problem("\(key) must list strings, none blank.") }
            return text
        }
    }

    static func flag(_ arguments: [String: Any], _ key: String, default fallback: Bool = false) throws -> Bool {
        guard let value = arguments[key], !(value is NSNull) else { return fallback }
        guard let flag = value as? Bool else { throw Plan.Problem("\(key) must be true or false.") }
        return flag
    }
}
