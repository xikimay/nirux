import NiruxCore
import SwiftUI

struct NewSessionButton: View {
    let start: PhoneStart
    let open: () -> Void

    var body: some View {
        Button("New Session", systemImage: "plus", action: open)
            .overlay(alignment: .topTrailing) {
                if start.isOut || start.failedUnseen {
                    Circle().fill(start.receipt?.state == .uncertain || start.failedUnseen ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
                        .frame(width: 10, height: 10)
                        .padding(6)
                        .accessibilityHidden(true)
                }
            }
            .glassEffect(in: .circle)
            .accessibilityValue(start.failedUnseen ? Text("Nothing started") : start.isOut ? Text("Request in progress") : Text(verbatim: ""))
    }
}

struct NewSession: View {
    let list: TaskList
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var size
    @FocusState private var writes: Bool
    @State private var copied = false

    var body: some View {
        let start = list.start ?? PhoneStart()
        NavigationStack {
            Form {
                if start.isOut, let request = start.request {
                    sent(request, receipt: start.receipt)
                } else {
                    notices(start)
                    destination
                    words(start)
                }
            }
            .contentMargins(.top, 6, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(HomeBackground())
            .navigationTitle("New Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() } }
                if !start.isOut {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Start") {
                            writes = false
                            Task { await list.startSession() }
                        }
                        .disabled(list.startOption() == nil || start.words.isEmpty || start.isTooLong || list.starts.isSending)
                    }
                }
            }
        }
        .presentationDragIndicator(.visible)
        .onChange(of: start.receipt, initial: true) { list.notes.value.start?.see() }
        .task(id: start.isOut) {
            while !Task.isCancelled {
                await list.loadStarts()
                try? await Task.sleep(for: .seconds(start.isOut ? 2 : 10))
            }
        }
    }

    // MARK: - Writing

    @ViewBuilder private func notices(_ start: PhoneStart) -> some View {
        let outcome = list.starts.problem.map { Text($0) } ?? start.receipt.flatMap { ended($0, on: macName(start.request?.source)) }
        Section {
            if let outcome { notice(outcome, "exclamationmark.triangle", warns: true) }
            if let failure = list.starts.failure {
                notice(Text(failure), "wifi.exclamationmark", warns: true)
            } else if let listing = list.starts.listing {
                let obstacles = listing.obstacles(to: start.destination)
                ForEach(obstacles, id: \.self, content: obstacle)
                if obstacles.isEmpty, start.destination != nil, list.startOption() == nil {
                    notice(Text("What you picked is no longer offered. Choose again."), "arrow.triangle.branch", warns: true)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .listRowBackground(RowPane())
    }

    private func ended(_ receipt: NiruxCloud.StartReceipt, on mac: String) -> Text? {
        switch receipt.state {
        case .refused: receipt.detail.map { Text("\(mac) refused: \($0)") } ?? Text("\(mac) refused the request. Nothing started.")
        case .cancelled: Text("Request cancelled. Nothing started.")
        case .expired: Text("\(mac) didn’t answer within two minutes. Nothing started.")
        case .queued, .claimed, .started, .uncertain: nil
        }
    }

    @ViewBuilder private func obstacle(_ obstacle: NiruxCloud.StartListing.Obstacle) -> some View {
        switch obstacle {
        case .noMac:
            notice(Text("No Mac has said it can start sessions. Update and open Nirux on your Mac, then turn on “Let paired iPhones start sessions” in Settings › Nirux Cloud."),
                   "laptopcomputer.slash")
        case .off(let mac):
            notice(Text("Starting sessions is off on \(mac). On that Mac, turn on “Let paired iPhones start sessions” in Settings › Nirux Cloud."), "switch.2")
        case .away(let mac):
            notice(Text("\(mac) can’t be reached. Wake it and open Nirux, then press Start. Your request stays on this iPhone."), "laptopcomputer.slash")
        case .nothingShared(let mac):
            notice(Text("\(mac) has no space where a session can start. On that Mac, turn on “Show tasks in Nirux Cloud” in Space Settings › Defaults, and check that Claude or Codex is installed."),
                   "square.stack.3d.up.slash")
        }
    }

    private func notice(_ text: Text, _ symbol: String, warns: Bool = false) -> some View {
        Label { text } icon: {
            Image(systemName: symbol).foregroundStyle(warns ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
        }
        .font(.callout)
    }

    @ViewBuilder private var destination: some View {
        let options = list.starts.listing?.options ?? []
        if !options.isEmpty {
            let option = list.startOption()
            let picked = option?.destination(keeping: list.start?.destination)
            let manyMacs = Set(options.map(\.source)).count > 1
            Section {
                Picker("Space", selection: Binding(get: { option?.id }, set: { id in
                    let chosen = options.first { $0.id == id }
                    list.notes.value.start?.destination = chosen?.destination(keeping: picked)
                })) {
                    if option == nil { Text("Choose").tag(NiruxCloud.StartListing.Option.ID?.none) }
                    ForEach(options) { Text(manyMacs ? "\($0.space.name) · \($0.mac)" : $0.space.name).tag(Optional($0.id)) }
                }
                if let option, let picked {
                    if option.space.places.count > 1 {
                        Picker("Repository", selection: choice(picked, \.place)) {
                            ForEach(option.space.places, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                        }
                    }
                    if option.space.agents.count > 1 {
                        Picker("Agent", selection: choice(picked, \.agent)) {
                            ForEach(option.space.agents, id: \.self) { Text($0.name).tag($0) }
                        }
                    }
                }
            } footer: {
                if let option { Text("Runs on \(option.mac), with the permissions sessions have there.") }
            }
            .listRowBackground(RowPane())
        }
    }

    private func choice<Value>(_ picked: PhoneStart.Destination, _ path: WritableKeyPath<PhoneStart.Destination, Value>) -> Binding<Value> {
        Binding(get: { picked[keyPath: path] }, set: { value in
            var changed = picked
            changed[keyPath: path] = value
            list.notes.value.start?.destination = changed
        })
    }

    private func words(_ start: PhoneStart) -> some View {
        Section {
            TextField("What should the agent do?", text: Binding(
                get: { list.start?.text ?? "" }, set: { list.writeStart($0) }
            ), axis: .vertical)
            .lineLimit(size.isAccessibilitySize ? 3... : 6...)
            .focused($writes)
        } footer: {
            if start.isTooLong { Text("Shorten the request to 8,000 characters.").foregroundStyle(.orange) }
        }
        .listRowBackground(RowPane())
    }

    // MARK: - On its way

    private func macName(_ source: String?) -> String {
        source.flatMap { list.starts.listing?.name(of: $0) } ?? String(localized: "The Mac")
    }

    @ViewBuilder private func sent(_ request: NiruxCloud.StartRequest, receipt: NiruxCloud.StartReceipt?) -> some View {
        let mac = macName(request.source)
        Section {
            progress(receipt, on: mac)
            if let problem = list.starts.problem ?? list.starts.failure { notice(Text(problem), "wifi.exclamationmark", warns: true) }
        }
        .listRowBackground(RowPane())
        Section {
            Text(request.text).textSelection(.enabled)
        } footer: {
            let space = list.starts.listing?.options.first { $0.source == request.source && $0.space.id == request.space }?.space
            Text([mac, space?.name, space?.places.first { $0.id == request.place }?.name, request.agent.name].compactMap(\.self).joined(separator: " · "))
        }
        .listRowBackground(RowPane())
        Section { actions(request, receipt: receipt) }
            .listRowBackground(RowPane())
    }

    @ViewBuilder private func progress(_ receipt: NiruxCloud.StartReceipt?, on mac: String) -> some View {
        switch receipt?.state {
        case nil where list.starts.isSending: waiting(Text("Sending…"))
        case nil: notice(Text("This iPhone doesn’t know whether the request arrived. Sending it again never starts two sessions."), "questionmark.circle", warns: true)
        case .queued: waiting(Text("Waiting for \(mac). If it doesn’t answer within two minutes, nothing starts."))
        case .claimed: waiting(Text("\(mac) is starting the session…"))
        case .started: waiting(Text("Session started. It opens here once its agent is up."))
        case .uncertain: notice(Text("Check \(mac). The session may have started there."), "exclamationmark.triangle", warns: true)
        case .refused, .cancelled, .expired: EmptyView()
        }
    }

    private func waiting(_ text: Text) -> some View {
        HStack(spacing: 12) {
            ProgressView()
            text.font(.callout)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func actions(_ request: NiruxCloud.StartRequest, receipt: NiruxCloud.StartReceipt?) -> some View {
        Group {
            switch receipt?.state {
            case nil:
                Button("Send Again", systemImage: "arrow.clockwise") { Task { await list.sendStart() } }
                cancel
            case .queued: cancel
            case .uncertain:
                copy(request.text)
                close
            case .claimed: copy(request.text)
            case .started: close
            case .refused, .cancelled, .expired: EmptyView()
            }
        }
        .labelStyle(.row)
        .disabled(list.starts.isSending)
    }

    private func copy(_ text: String) -> some View {
        Button(copied ? "Text copied" : "Copy text", systemImage: "doc.on.doc") {
            UIPasteboard.general.string = text
            copied = true
        }
    }

    private var cancel: some View {
        Button(role: .destructive) { Task { await list.cancelStart() } } label: {
            Label("Cancel Request", systemImage: "xmark").labelStyle(.destructiveRow)
        }
    }

    private var close: some View {
        Button("Clear This Request", systemImage: "checkmark") { list.closeStart() }
    }
}
