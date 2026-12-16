import AVFoundation
import NiruxCore
import SwiftUI

struct RootView: View {
    let phone: Phone
    let ringer: Ringer
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            switch phone.stage {
            case .ready:
                if let pairing = phone.pairings.saved.first(where: { $0.id == phone.pairings.selected }) {
                    if let list = phone.active {
                        PairedView(phone: phone, pairing: pairing, list: list, ringer: ringer)
                            .id(pairing.id)
                    } else {
                        UnavailablePairing(phone: phone, item: pairing)
                    }
                } else {
                    UnpairedView(scan: phone.scan)
                }
            case .unread(let note):
                ContentUnavailableView {
                    Label("Couldn’t Read Pairings", systemImage: "lock")
                } description: {
                    Text(note)
                } actions: {
                    Button("Try Again", action: phone.reread)
                }
            case .scanning: ScanView(phone: phone)
            case .claiming: WaitView(title: "Pairing…", code: nil, cancel: phone.cancel)
            case .waiting(let code): WaitView(title: "Check the code on your Mac", code: code, cancel: phone.cancel)
            }
        }
        .background {
            if phase == .active {
                ForEach(phone.pairings.saved) { pairing in
                    if let list = phone.lists[pairing.id] {
                        Color.clear.task(id: ringer.token) { await ringer.register(list) }
                    }
                }
            }
        }
        .alert("Nirux", isPresented: Binding(get: { phone.notice != nil }, set: { if !$0 { phone.notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(phone.notice ?? "") }
        .safeAreaInset(edge: .bottom) {
            if phone.noteFiles.needsCleanup {
                VStack(spacing: 8) {
                    Label("Couldn’t remove drafts and follows from a previous pairing.", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                    Button("Retry Removal") { phone.noteFiles.retry() }.buttonStyle(.glass)
                }
                .padding()
            }
        }
        .onChange(of: phase) {
            if phase == .active { phone.reread() }
            if phase == .background { for list in phone.lists.values { list.notes.finishSaving() } }
        }
        .onChange(of: phone.stage == .ready ? ringer.tapped : nil, initial: true) { _, tap in
            guard let tap else { return }
            if !phone.open(tap.ring) { ringer.tapped = nil }
        }
    }
}

private struct UnavailablePairing: View {
    let phone: Phone
    let item: PhonePairings.Saved
    @State private var choosing = false
    @State private var removing = false

    var body: some View {
        ContentUnavailableView {
            Label("Pairing Unavailable", systemImage: "lock")
        } description: {
            Text("Couldn’t open the key for \(item.address).")
        } actions: {
            Button("Try Again", action: phone.reread)
            Button("Choose a Nirux") { choosing = true }
            Button("Unpair This iPhone", role: .destructive) { removing = true }
        }
        .sheet(isPresented: $choosing) { PairingPicker(phone: phone) }
        .confirmationDialog("Unpair from \(item.address)?", isPresented: $removing, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) { Task { await phone.unpair(item) } }
        } message: {
            Text("This removes its local data. You’ll also need to remove this iPhone on your Mac.")
        }
    }
}

private struct UnpairedView: View {
    let scan: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Text("Nirux").font(.largeTitle.bold())
            Text("Pair this iPhone with Nirux on your Mac: open Settings › Nirux Cloud › Devices and choose Add a Device…")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Scan the Code", systemImage: "qrcode.viewfinder", action: scan)
                .buttonStyle(.glassProminent)
                .controlSize(.large)
        }
        .padding(32)
    }
}

private struct ScanView: View {
    let phone: Phone
    /// Whether Nirux may use the camera, once asked.
    @State private var camera: Bool?
    @State private var pasted = ""
    @State private var note: String?

    var body: some View {
        NavigationStack {
            Group {
                if camera == nil {
                    ProgressView()
                } else if camera == true, QRScanner.works {
                    QRScanner(read: read) { note = "The camera didn’t start: \($0.localizedDescription)" }
                        .ignoresSafeArea()
                        .overlay(alignment: .bottom) {
                            Text(note ?? "On your Mac, open Settings › Nirux Cloud › Devices and choose Add a Device…")
                                .multilineTextAlignment(.center)
                                .padding().glassEffect(in: .rect(cornerRadius: 22)).padding()
                        }
                } else {
                    VStack(spacing: 16) {
                        Text("On your Mac, open Settings › Nirux Cloud › Devices and choose Add a Device…")
                            .multilineTextAlignment(.center)
                        Text(camera == false ? "Nirux needs the camera to scan the code: allow it in Settings › Apps › Nirux." : "This device can’t scan codes.")
                            .multilineTextAlignment(.center)
                        #if targetEnvironment(simulator)
                        TextField("nirux://pair?…", text: $pasted).textFieldStyle(.roundedBorder)
                        Button("Pair") { _ = read(pasted) }.disabled(pasted.isEmpty)
                        if let note { Text(note).foregroundStyle(.orange) }
                        #endif
                    }
                    .padding(32)
                }
            }
            .task { camera = await AVCaptureDevice.requestAccess(for: .video) }
            .navigationTitle("Scan the Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel", role: .cancel, action: phone.cancel) }
        }
    }
}

extension ScanView {
    /// Takes a pairing code; says so when a Nirux code isn't one this app reads, and skips any other.
    private func read(_ text: String) -> Bool {
        if phone.scanned(text) { return true }
        if text.lowercased().hasPrefix("nirux:") {
            note = "This Nirux code isn’t a pairing code this iPhone reads: update Nirux on your Mac and here."
        }
        return false
    }
}

private struct WaitView: View {
    let title: String
    let code: String?
    let cancel: (() -> Void)?

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Text(title).font(.title2.bold())
            if let code {
                Text(code).font(.system(size: 48, weight: .semibold, design: .monospaced)).kerning(6)
                Text("If your Mac shows the same code, choose Allow there.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
            Spacer()
            if let cancel {
                Button("Cancel", role: .cancel, action: cancel).buttonStyle(.glass)
            }
        }
        .padding(32)
    }
}
