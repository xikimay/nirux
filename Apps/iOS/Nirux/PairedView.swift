import NiruxCore
import SwiftUI

/// The paired phone: the tasks first, the board and inbox to come.
struct PairedView: View {
    let phone: Phone
    let ringer: Ringer
    @State private var list: TaskList
    @State private var tab = Shown.tasks
    /// The task of a notification tapped, until the Tasks tab opens it.
    @State private var opened: Ringer.Opened?
    @Environment(\.scenePhase) private var phase

    private enum Shown { case tasks, board, inbox, search }
    /// What starts the token's offers again: coming back, or a new token.
    private struct Offer: Hashable { let active: Bool, token: Data? }

    init(phone: Phone, link: PhoneLink, ringer: Ringer) {
        self.phone = phone
        self.ringer = ringer
        _list = State(initialValue: TaskList(link: link) { [phone] in phone.forget(link, note: $0) })
    }

    var body: some View {
        TabView(selection: $tab) {
            Tab("Tasks", systemImage: "checklist", value: .tasks) { TasksTab(list: list, phone: phone, opened: $opened, silence: ringer.silence) }
            Tab("Board", systemImage: "square.grid.2x2", value: .board) {
                ContentUnavailableView("Board", systemImage: "square.grid.2x2", description: Text("Your spaces’ board comes to the iPhone later."))
            }
            Tab("Inbox", systemImage: "tray", value: .inbox) {
                ContentUnavailableView("Inbox", systemImage: "tray", description: Text("Messages from your agents come here later."))
            }
            Tab(value: .search, role: .search) { SearchTab(list: list) }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .task(id: Offer(active: phase == .active, token: ringer.token)) {
            guard phase == .active else { return }
            // Why: a token the server didn't take (a cut, a failed sign-in) is offered again, less and less often.
            var pause = Duration.seconds(5)
            while !Task.isCancelled, !(await ringer.offer(to: list.link)) {
                try? await Task.sleep(for: pause)
                pause = min(pause * 2, .seconds(300))
            }
        }
        .task {
            while !Task.isCancelled {
                await list.load()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .onChange(of: ringer.opened, initial: true) { _, ring in
            guard let ring else { return }
            tab = .tasks
            opened = ring
            ringer.opened = nil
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
