import NiruxCore
import SwiftUI

struct SpaceSwitcher: View {
    let spaces: [NiruxCloud.Space]
    let selected: String?
    let browse: () -> Void

    var body: some View {
        let current = spaces.first { $0.id == selected }?.name ?? String(localized: "All Spaces")
        Button(action: browse) {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up").foregroundStyle(.tint)
                Text(current).lineLimit(1).truncationMode(.middle)
                if !spaces.isEmpty { Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary) }
            }
            .font(.body.weight(.semibold))
            .padding(.horizontal, 15)
            .frame(minHeight: 44)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .glassEffect(in: .capsule)
        .accessibilityLabel("Space").accessibilityValue(current)
        .disabled(spaces.isEmpty)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SessionLink<Detail: View>: View {
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    var here = false
    let open: () -> Void
    @ViewBuilder let detail: Detail
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let large = size.isAccessibilitySize
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 12))
        Button(action: open) {
            layout {
                if let role = task.role {
                    AgentBadge(character: role.character, state: .idle, side: 24, isLead: role.kind == .lead).accessibilityHidden(true)
                } else if !large {
                    Image(systemName: "doc.text").foregroundStyle(.tint)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(task.title).font(.headline)
                    detail.font(.subheadline).foregroundStyle(.secondary)
                }
                if !large { Spacer() }
                SessionMarks(list: list, task: task, showsDraft: false)
                if here {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark").accessibilityHidden(true)
                        Text("Here")
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.tint)
                } else if !large {
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Open session")
    }
}

struct DraftDetail: View {
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    var showsText = false
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let draft = list.draft(of: task.id)
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 5))
        layout {
            Text(showsText && !draft.text.isEmpty ? draft.text : String(localized: "Draft")).lineLimit(showsText ? 2 : 1)
            if draft.photos > 0 {
                HStack(spacing: 5) {
                    Image(systemName: "photo")
                    Text(draft.photos, format: .number)
                }
            }
        }
    }
}

struct SpacePicker: View {
    let list: TaskList
    let selected: String?
    let here: String?
    let choose: (String?) -> Void
    let open: (SessionRoute) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var size
    @State private var query = ""

    var body: some View {
        let counts = list.sessionCounts
        NavigationStack {
            List {
                if query.isEmpty { item(nil, title: String(localized: "All Spaces"), count: nil).listRowBackground(RowPane()) }
                ForEach(list.spaces, id: \.id) { space in
                    let matches = query.isEmpty || space.name.localizedStandardContains(query)
                    let rows = list.shortcuts(in: space.id, here: here).filter { matches || $0.title.localizedStandardContains(query) }
                    if matches || !rows.isEmpty {
                        Section {
                            item(space.id, title: space.name, count: counts[space.id])
                            ForEach(rows, id: \.id) { task in
                                SessionLink(task: task, list: list, here: task.id == here) {
                                    let route = SessionRoute(id: task.id, in: list)
                                    guard list.restorableSpace(route) == space.id else { return }
                                    open(route)
                                } detail: {
                                    detail(task).lineLimit(1)
                                }
                                .accessibilityValue(space.name)
                            }
                        }
                        .listRowBackground(RowPane())
                    }
                }
            }
            .listSectionSpacing(12)
            .contentMargins(.top, 6, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .background(HomeBackground())
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find a space or shortcut")
            .navigationTitle("Spaces")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder private func detail(_ task: NiruxCloud.TaskSummary) -> some View {
        if list.notes.value.hasDraft(task.id) {
            DraftDetail(task: task, list: list)
        } else if list.requests(task).contains(where: { $0.permission != nil }) {
            Text("Permission")
        } else if list.activity(task) == .asking {
            Text("Question")
        } else {
            let preview = SessionPreview(journal: list.journal(of: task), question: nil)
            switch preview.change {
            case .message(let text): Text(text)
            case .step(let step): Text(step.shown)
            case nil: Text(task.agentName)
            }
        }
    }

    private func item(_ id: String?, title: String, count: Int?) -> some View {
        Button { choose(id) } label: {
            HStack(spacing: 12) {
                if !size.isAccessibilitySize { Image(systemName: "square.stack.3d.up").foregroundStyle(.tint) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    if let count {
                        Text(count == 1 ? "1 session" : "\(count) sessions").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if id == selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(id == selected ? .isSelected : [])
    }
}
