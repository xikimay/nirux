import NiruxCore
import SwiftUI

/// The tasks the server holds, read with this phone's device token.
struct TasksView: View {
    let phone: Phone
    let link: PhoneLink
    @State private var tasks: [NiruxCloud.TaskSummary] = []
    @State private var failure: String?
    @State private var confirmingUnpair = false

    var body: some View {
        NavigationStack {
            List {
                if let failure {
                    Text(failure).foregroundStyle(.orange)
                }
                ForEach(tasks, id: \.id) { task in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(task.title)
                        if let status = task.status {
                            Text(status).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .overlay {
                if tasks.isEmpty && failure == nil {
                    ContentUnavailableView("No Tasks", systemImage: "tray", description: Text("Tasks you start in Nirux Cloud show here."))
                }
            }
            .navigationTitle("Tasks")
            .refreshable { await load() }
            .task { await load() }
            .toolbar {
                Menu("More", systemImage: "ellipsis") {
                    Button("Unpair This iPhone", systemImage: "iphone.slash", role: .destructive) { confirmingUnpair = true }
                }
            }
            .confirmationDialog("Unpair this iPhone?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) { Task { await phone.unpair() } }
            } message: {
                Text("To use Nirux here again, pair it from your Mac.")
            }
        }
    }

    private func load() async {
        do {
            tasks = try await link.call { try await $0.tasks() }
            failure = nil
        } catch let refusal as NiruxCloudClient.Failure where refusal.saysThePhoneIsGone {
            phone.forget(link, note: "Your Mac removed this iPhone. Pair it again from Settings › Nirux Cloud › Devices.")
        } catch {
            guard !Task.isCancelled else { return }
            failure = NiruxCloud.phoneDiagnosis(of: error, server: link.phone.server)
        }
    }
}
