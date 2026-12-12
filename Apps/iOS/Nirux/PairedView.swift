import NiruxCore
import SwiftUI

/// The paired phone: the tasks first, the board and inbox to come.
struct PairedView: View {
    let phone: Phone
    let ringer: Ringer
    @State private var list: TaskList
    @State private var tab = Shown.tasks
    @Environment(\.scenePhase) private var phase

    private enum Shown { case tasks, board, inbox, search }

    init(phone: Phone, link: PhoneLink, ringer: Ringer) {
        self.phone = phone
        self.ringer = ringer
        _list = State(initialValue: TaskList(link: link) { [phone] in phone.forget(link, note: $0) })
    }

    var body: some View {
        TabView(selection: $tab) {
            Tab("Tasks", systemImage: "checklist", value: .tasks) { TasksTab(list: list, phone: phone, ringer: ringer) }
            Tab("Board", systemImage: "square.grid.2x2", value: .board) {
                ContentUnavailableView("Board", systemImage: "square.grid.2x2", description: Text("Your spaces’ board comes to the iPhone later."))
            }
            Tab("Inbox", systemImage: "tray", value: .inbox) {
                ContentUnavailableView("Inbox", systemImage: "tray", description: Text("Messages from your agents come here later."))
            }
            Tab(value: .search, role: .search) { SearchTab(list: list) }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .task(id: phase == .active ? ringer.token : nil) {
            if phase == .active { await ringer.offer(to: list.link) }
        }
        .task {
            while !Task.isCancelled {
                await list.load()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .onChange(of: ringer.opened, initial: true) { _, task in
            if task != nil { tab = .tasks }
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
