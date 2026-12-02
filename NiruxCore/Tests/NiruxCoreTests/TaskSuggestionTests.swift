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
            "Sources/Cart.swift:12:    // TODO: Handle empty carts",
            "Sources/Cart.swift:40:    /* TODO(ana): Cache the total */",
            "Sources/Pay.swift:3:// FIXME: Round half up",
            "Sources/Other.swift:1:// TODO: Handle empty carts",
            "node_modules/x/index.js:1:// FIXME: not ours",
            "web/app.min.js:1:// TODO: minified",
            "web/bundle.js:1:" + String(repeating: "x", count: 300) + "// TODO: a minified line",
            "Sources/Empty.swift:2:// TODO:",
            "Sources/Open.swift:2:// TODO(nobody",
        ].joined(separator: "\n")
        #expect(TaskSuggestion.todos(gitGrep: output) == [
            TaskSuggestion(title: "FIXME: Round half up", description: "Round half up\n\nResolve the FIXME at Sources/Pay.swift:3, then remove its comment."),
            TaskSuggestion(
                title: "TODO: Handle empty carts", description: "Handle empty carts\n\nResolve the TODO at Sources/Cart.swift:12, then remove its comment."
            ),
            TaskSuggestion(
                title: "TODO: Cache the total", description: "Cache the total\n\nResolve the TODO at Sources/Cart.swift:40, then remove its comment."
            ),
        ])
    }
}
