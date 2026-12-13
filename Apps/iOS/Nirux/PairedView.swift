import NiruxCore
import SwiftUI

/// The paired phone: its tasks, read again every 10 s.
struct PairedView: View {
    let phone: Phone
    let ringer: Ringer
    @State private var list: TaskList
    /// The task of a notification tapped, until the list opens it.
    @State private var opened: Ringer.Opened?
    @Environment(\.scenePhase) private var phase

    /// What starts the token's offers again: coming back, or a new token.
    private struct Offer: Hashable { let active: Bool, token: Data? }

    init(phone: Phone, link: PhoneLink, ringer: Ringer) {
        self.phone = phone
        self.ringer = ringer
        _list = State(initialValue: TaskList(link: link) { [phone] in phone.forget(link, note: $0) })
    }

    var body: some View {
        TasksView(list: list, phone: phone, opened: $opened, silence: ringer.silence)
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
                list.notes.restore(list.link.phone, in: .applicationSupportDirectory)
                while !Task.isCancelled {
                    await list.load()
                    try? await Task.sleep(for: .seconds(10))
                }
            }
            .onChange(of: phase) { if phase == .background { list.notes.finishSaving() } }
            .onChange(of: ringer.opened, initial: true) { _, ring in
                guard let ring else { return }
                opened = ring
                ringer.opened = nil
            }
    }
}
