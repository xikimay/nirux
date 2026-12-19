import NiruxCore
import SwiftUI

struct PairedView: View {
    let phone: Phone
    let pairing: PhonePairings.Saved
    let list: TaskList
    let ringer: Ringer
    @Environment(\.scenePhase) private var phase
    @State private var opened: Ringer.Opened?

    var body: some View {
        TasksView(list: list, phone: phone, pairing: pairing, opened: $opened, silence: ringer.silence(for: pairing.id))
            .task(id: phase == .active) {
                guard phase == .active else { return }
                list.notes.restore(list.link.phone, in: phone.noteFiles)
                while !Task.isCancelled {
                    async let starts: Void = list.loadStarts()
                    await list.load()
                    await starts
                    try? await Task.sleep(for: .seconds(10))
                }
            }
            .onChange(of: ringer.tapped, initial: true) { _, tap in
                guard let tap, phone.active === list, phone.pairings.destination(for: tap.ring)?.id == pairing.id else { return }
                opened = Ringer.Opened(task: tap.ring.task, review: tap.review ? tap.ring.wait : nil, opened: tap.ring.opened)
                ringer.tapped = nil
            }
    }
}

struct PairingPicker: View {
    let phone: Phone
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(phone.pairings.saved) { item in
                        Button {
                            dismiss()
                            phone.select(item.id)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "server.rack").foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.name).font(.headline)
                                    if item.name != item.address {
                                        Text(item.address).font(.subheadline).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if item.id == phone.pairings.selected {
                                    Image(systemName: "checkmark").bold().foregroundStyle(.tint)
                                }
                            }
                            .padding(.vertical, 6)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(item.id == phone.pairings.selected ? .isSelected : [])
                    }
                } footer: {
                    Text("Computers on the same server share sessions and spaces.")
                }
                Button("Add a Nirux", systemImage: "qrcode.viewfinder") {
                    dismiss()
                    phone.scan()
                }
            }
            .navigationTitle("Choose a Nirux")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }
}
