import NiruxCore
import SwiftUI

/// The paired phone: the tasks first, the board and inbox to come.
struct PairedView: View {
    let phone: Phone
    @State private var list: TaskList

    init(phone: Phone, link: PhoneLink) {
        self.phone = phone
        _list = State(initialValue: TaskList(link: link) { [phone] in phone.forget(link, note: $0) })
    }

    var body: some View {
        TabView {
            Tab("Tasks", systemImage: "checklist") { TasksTab(list: list, phone: phone) }
            Tab("Board", systemImage: "square.grid.2x2") {
                ContentUnavailableView("Board", systemImage: "square.grid.2x2", description: Text("Your spaces’ board comes to the iPhone later."))
            }
            Tab("Inbox", systemImage: "tray") {
                ContentUnavailableView("Inbox", systemImage: "tray", description: Text("Messages from your agents come here later."))
            }
            Tab(role: .search) { SearchTab(list: list) }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .task {
            while !Task.isCancelled {
                await list.load()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }
}

private struct SearchTab: View {
    let list: TaskList
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List(list.tasks.filter { query.isEmpty || $0.title.localizedStandardContains(query) }, id: \.id) { task in
                NavigationLink(value: task.id) { TaskTitle(task: task) }
            }
                .taskDestinations(list)
                .navigationTitle("Search")
                .searchable(text: $query, prompt: "Task titles")
        }
    }
}
