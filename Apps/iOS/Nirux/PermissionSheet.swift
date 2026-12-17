import NiruxCore
import SwiftUI

/// A permission in full on a partial-height sheet: what the agent would
/// run, then Deny or Allow, which takes Face ID for a push or a merge.
struct PermissionSheet: View {
    let request: TaskRequest
    let list: TaskList
    @Environment(\.dismiss) private var dismiss
    @State private var height: CGFloat = 320
    /// Why this sheet's answer didn't hold, kept once the wait has closed.
    @State private var refusal: String?

    var body: some View {
        Group {
            if let task = request.current(in: list) {
                permission(in: task)
            } else {
                VStack(spacing: 16) {
                    Text("Session no longer available").font(.headline)
                    Button("Close") { dismiss() }.buttonStyle(.glassProminent)
                }
            }
        }
        .padding(24)
        .padding(.top, 8)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .presentationDetents([.height(height)])
        .presentationDragIndicator(.visible)
    }

    private func permission(in task: NiruxCloud.TaskSummary) -> some View {
        let wait = request.wait
        let pending = list.waits(task).contains(wait) && !list.isAnswered(wait, in: task)
        return VStack(alignment: .leading, spacing: 16) {
            if case .permission(let tool, let summary) = wait.ask {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Asks to use \(tool)").font(.title3.weight(.semibold))
                    Text(task.title).font(.subheadline).foregroundStyle(.secondary)
                }
                ScrollView {
                    Text(summary)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 180)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .background(.fill.quaternary, in: .rect(cornerRadius: 12))
            }
            if wait.pushesOrMerges {
                Label("This pushes or merges: Face ID confirms it’s you.", systemImage: "faceid")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if pending, task.requiresLeadAccess, list.destination(task.id) == nil, let notice = ReplyAvailability.readOnly.notice {
                Text(notice).font(.footnote)
            } else if let refusal = refusal ?? list.refusal(wait, in: task) {
                Text(refusal).font(.footnote).foregroundStyle(.orange)
            }
            HStack(spacing: 12) {
                Button(role: .destructive) { decide(false) } label: { Text("Deny").frame(maxWidth: .infinity) }
                    .buttonStyle(.glass)
                Button { decide(true) } label: {
                    Label("Allow", systemImage: wait.pushesOrMerges ? "faceid" : "checkmark").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            }
            .controlSize(.large)
            .disabled(!request.canDecide(in: list))
        }
        .onChange(of: pending) {
            if !pending, !list.isAnswering(wait, in: task), refusal == nil { dismiss() }
        }
    }

    private func decide(_ allow: Bool) {
        request.decide(allow, in: list) { held in
            refusal = held ? nil : list.refusal(request.wait, in: request.task)
            if held { dismiss() }
        }
    }
}
