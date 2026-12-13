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
            case .unpaired(let note): UnpairedView(note: note, scan: phone.scan)
            case .unread(let note): UnpairedView(note: note, scan: phone.scan)
            case .scanning: ScanView(phone: phone)
            case .claiming: WaitView(title: "Pairing…", code: nil, cancel: phone.cancel)
            case .waiting(let code): WaitView(title: "Check the code on your Mac", code: code, cancel: phone.cancel)
            case .paired(let link): PairedView(phone: phone, link: link, ringer: ringer)
            case .unpairing: WaitView(title: "Unpairing…", code: nil, cancel: nil)
            }
        }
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
        .onChange(of: phase) { if phase == .active { phone.reread() } }
        .onChange(of: ringer.opened != nil && !holdsAPairing, initial: true) { _, stale in
            if stale { ringer.opened = nil }
        }
    }

    /// Whether a pairing shows, or may once the Keychain is read: where a
    /// ring tapped opens its task.
    private var holdsAPairing: Bool {
        switch phone.stage {
        case .paired, .unread: true
        case .unpaired, .scanning, .claiming, .waiting, .unpairing: false
        }
    }
}

private struct UnpairedView: View {
    let note: String?
    let scan: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Text("Nirux").font(.largeTitle.bold())
            Text("Pair this iPhone with Nirux on your Mac: open Settings › Nirux Cloud › Devices and choose Add a Device…")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if let note {
                Text(note).font(.callout).multilineTextAlignment(.center).foregroundStyle(.orange)
            }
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
                            if let note { Text(note).padding().glassEffect().padding() }
                        }
                } else {
                    VStack(spacing: 16) {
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
