import AVFoundation
import NiruxCore
import SwiftUI

struct RootView: View {
    let phone: Phone
    let ringer: Ringer
    @State private var approval = ""
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            switch phone.stage {
            case .ready:
                if let list = phone.active, let pairing = phone.pairings.saved.first(where: { $0.id == list.link.pairingID }) {
                    PairedView(phone: phone, pairing: pairing, list: list, ringer: ringer)
                        .id(pairing.id)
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
            case .verifyScreen(let server):
                PairingPage {
                    Text("Link Live Text?").font(.title.bold())
                    Text(server).font(.headline)
                    Text("Only continue if you scanned the code on your Mac. Live text can include secrets. This replaces any previous live text link for this pairing.")
                    Text("Enter the six digits shown on your Mac after you choose Allow.")
                    TextField("Six digits", text: $approval)
                        .keyboardType(.numberPad).textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 180).onDisappear { approval = "" }
                } action: {
                    Button("Link This Mac") { phone.confirmLiveScreen(approval) }
                        .buttonStyle(.glassProminent).disabled(approval.count != 6)
                    Button("Cancel", role: .cancel, action: phone.cancel)
                }
            case .claiming: WaitView(title: "Pairing…", code: nil, cancel: phone.cancel)
            case .waiting(let code): WaitView(title: "Compare codes", code: code, cancel: phone.cancel)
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
            else if case .verifyScreen = phone.stage { phone.cancel() }
            if phase == .background { for list in phone.lists.values { list.notes.finishSaving() } }
        }
        .onChange(of: phone.stage == .ready ? ringer.tapped : nil, initial: true) { _, tap in
            guard let tap else { return }
            if !phone.open(tap.ring) { ringer.tapped = nil }
        }
    }
}

private enum Pairing {
    static var scan: LocalizedStringKey { "Scan QR Code" }
    static var instructions: LocalizedStringKey { "Choose Pair iPhone\nMac · Settings › Nirux Cloud › Devices\nWindows · Nirux Cloud" }
}

private struct UnpairedView: View {
    let scan: () -> Void

    var body: some View {
        PairingPage {
            Image(systemName: "laptopcomputer.and.iphone").font(.system(size: 60)).foregroundStyle(.tint).accessibilityHidden(true)
            Text("Nirux").font(.largeTitle.bold())
            Text("View and answer shared tasks.")
            Text(Pairing.instructions).foregroundStyle(.secondary)
        } action: {
            Button(Pairing.scan, systemImage: "qrcode.viewfinder", action: scan)
                .buttonStyle(.glassProminent)
                .controlSize(.large)
        }
    }
}

private struct PairingPage<Content: View, Action: View>: View {
    @ViewBuilder let content: () -> Content
    @ViewBuilder let action: () -> Action

    var body: some View {
        GeometryReader { area in
            ScrollView {
                VStack(spacing: 20) {
                    Spacer()
                    content()
                    Spacer()
                    action()
                }
                .multilineTextAlignment(.center)
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: area.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(HomeBackground())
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
                    QRScanner(read: read) { note = String(localized: "The camera didn’t start: \($0.localizedDescription)") }
                        .ignoresSafeArea()
                        .overlay(alignment: .bottom) {
                            Text(note ?? String(localized: "Scan the code shown in Nirux on your computer."))
                                .multilineTextAlignment(.center)
                                .padding().glassEffect(in: .rect(cornerRadius: 22)).padding()
                        }
                } else {
                    ScrollView {
                        VStack(spacing: 16) {
                            Text(Pairing.instructions)
                            Text(camera == false ? "Allow camera access in Settings › Apps › Nirux." : "This device can’t scan codes.")
                            #if targetEnvironment(simulator)
                            TextField("nirux://pair?…", text: $pasted).textFieldStyle(.roundedBorder)
                            Button("Pair") { _ = read(pasted) }.disabled(pasted.isEmpty)
                            if let note { Text(note).foregroundStyle(.orange) }
                            #endif
                        }
                        .multilineTextAlignment(.center)
                        .padding(24)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
            .task { camera = await AVCaptureDevice.requestAccess(for: .video) }
            .navigationTitle(Pairing.scan)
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
            note = String(localized: "Unrecognized pairing code. Update Nirux on both devices.")
        }
        return false
    }
}

private struct WaitView: View {
    let title: LocalizedStringKey
    let code: String?
    let cancel: (() -> Void)?

    var body: some View {
        PairingPage {
            Image(systemName: "laptopcomputer").font(.system(size: 60)).foregroundStyle(.tint).accessibilityHidden(true)
            Text(title).font(.title.bold())
            if let code {
                Text(code)
                    .font(.system(size: 44, weight: .semibold, design: .monospaced)).kerning(5)
                    .lineLimit(1).minimumScaleFactor(0.5)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                    .background { AgentPane(character: nil).clipShape(.rect(cornerRadius: 22)) }
                    .accessibilityLabel(code.map(String.init).joined(separator: " "))
                Text("On your computer, choose Allow only if both codes match.")
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        } action: {
            if let cancel {
                Button("Cancel", role: .cancel, action: cancel).buttonStyle(.glass).controlSize(.large)
            }
        }
    }
}
