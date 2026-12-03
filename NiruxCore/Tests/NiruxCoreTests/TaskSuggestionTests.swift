import Foundation
import NiruxCore
import Testing

struct TaskSuggestionTests {
    @Test func explainFirstThenTwoFromTheRepository() {
        let issue = TaskSuggestion(title: "#1 a", description: "a")
        let todo = TaskSuggestion(title: "TODO: b", description: "b")
        #expect(TaskSuggestion.offered(issues: [], todos: []) == [.explainProject])
        #expect(TaskSuggestion.offered(issues: [issue, issue, issue], todos: [todo]) == [.explainProject, issue, issue])
        #expect(TaskSuggestion.offered(issues: [issue], todos: [todo, todo]) == [.explainProject, issue, todo])
    }

    @Test func openIssues() {
        let json = Data(#"[{"number":7,"title":"Login fails\non Safari"},{"number":9,"title":"   "}]"#.utf8)
        #expect(TaskSuggestion.issues(json: json) == [TaskSuggestion(
            title: "#7 Login fails on Safari",
            description: "Login fails on Safari (#7)\n\nResolve GitHub issue #7: `gh issue view 7` shows it."
        )])
        #expect(TaskSuggestion.issues(json: Data("gh: not logged in".utf8)).isEmpty)
    }

    @Test func fixmesThenTodosOfTheProjectOwnComments() {
        let output = [
            "Sources/Cart.swift\u{0}12\u{0}    // TODO: Handle empty carts",
            "Sources/Cart.swift\u{0}40\u{0}    /* TODO(ana): Cache the total */",
            "Pay.cs\u{0}3\u{0}# FIXME: Round half up\r",
            "é b:c.swift\u{0}9\u{0} * TODO: Name the colon file",
            "Sources/Other.swift\u{0}1\u{0}// TODO: Handle empty carts",
            "Tests/CartTests.swift\u{0}5\u{0} // TODO: in a string\",",
            "README.md\u{0}5\u{0}Say TODO: later, in a sentence",
            "Sources/Empty.swift\u{0}2\u{0}// TODO:",
            "Sources/Open.swift\u{0}2\u{0}// TODO(nobody",
            "Sources/Price.swift\u{0}7\u{0}// TODO: Show the price in \u{FFFD}",
        ].joined(separator: "\r\n") + "\r\nSources/Cut.swift\u{0}3\u{0}// TODO: Cut sh"
        #expect(TaskSuggestion.todos(gitGrep: output) == [
            TaskSuggestion(title: "FIXME: Round half up", description: "Round half up\n\nResolve the FIXME at Pay.cs:3, then remove its comment."),
            TaskSuggestion(
                title: "TODO: Handle empty carts", description: "Handle empty carts\n\nResolve the TODO at Sources/Cart.swift:12, then remove its comment."
            ),
            TaskSuggestion(
                title: "TODO: Cache the total", description: "Cache the total\n\nResolve the TODO at Sources/Cart.swift:40, then remove its comment."
            ),
            TaskSuggestion(
                title: "TODO: Name the colon file", description: "Name the colon file\n\nResolve the TODO at é b:c.swift:9, then remove its comment."
            ),
            TaskSuggestion(
                title: "TODO: Show the price in", description: "Show the price in\n\nResolve the TODO at Sources/Price.swift:7, then remove its comment."
            ),
        ])
    }
}
