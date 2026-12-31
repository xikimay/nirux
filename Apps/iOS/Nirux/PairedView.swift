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
                async let starts: Void = keep { await list.loadStarts() }
                await keep { await list.load() }
                await starts
            }
            .onChange(of: phone.opensRings ? ringer.tapped : nil, initial: true) { _, tap in
                guard let tap, phone.active === list, phone.pairings.destination(for: tap.ring)?.id == pairing.id else { return }
                opened = Ringer.Opened(task: tap.ring.task, review: tap.review ? tap.ring.wait : nil, opened: tap.ring.opened)
                ringer.tapped = nil
            }
    }

    private func keep(_ reading: @MainActor @Sendable () async -> Void) async {
        while !Task.isCancelled {
            await reading()
            try? await Task.sleep(for: .seconds(10))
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
