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
        let outcome = list.starts.problem.map { Text($0) } ?? start.receipt.flatMap { ended($0, on: hostName(start.request)) }
        Section {
            if let outcome { notice(outcome, "exclamationmark.triangle", warns: true) }
            if let failure = list.starts.failure {
                notice(Text(failure), "wifi.exclamationmark", warns: true)
            } else if let listing = list.starts.listing {
                let choice = list.startChoice(), picked = choice?.destination ?? start.destination
                let obstacles = listing.obstacles(to: picked)
                ForEach(obstacles, id: \.self) { obstacle($0, choice != nil) }
                if obstacles.isEmpty, let picked, list.startOption() == nil {
                    if let option = choice?.option, let host = option.host(of: picked), let place = option.space.places.first(where: { $0.id == picked.place }), !host.places.contains(place) {
                        notice(Text("\(place.name) is only on \(option.mac): \(host.name) has no address to copy it from. Choose another repository, or a new folder."),
                               "arrow.triangle.branch")
                    } else {
                        notice(Text("What you picked is no longer offered. Choose again."), "arrow.triangle.branch", warns: true)
                    }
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

    /// `elsewhere`: the space can still start one on a machine.
    @ViewBuilder private func obstacle(_ obstacle: NiruxCloud.StartListing.Obstacle, _ elsewhere: Bool) -> some View {
        switch obstacle {
        case .noMac:
            notice(Text("No Mac has said it can start sessions. Update and open Nirux on your Mac, then turn on “Let paired iPhones start sessions” in Settings › Nirux Cloud."),
                   "laptopcomputer.slash")
        case .off(let mac):
            notice(Text("Starting sessions is off on \(mac). On that Mac, turn on “Let paired iPhones start sessions” in Settings › Nirux Cloud."), "switch.2")
        case .away(let mac) where elsewhere:
            notice(Text("\(mac) can’t be reached. Choose where to run the session, or wake the Mac. Your request stays on this iPhone."), "laptopcomputer.slash")
        case .away(let mac):
            notice(Text("\(mac) can’t be reached. Wake it and open Nirux, then press Start. Your request stays on this iPhone."), "laptopcomputer.slash")
        case .nothingShared(let mac):
            notice(Text("\(mac) has no space where a session can start. On that Mac, turn on “Show tasks in Nirux Cloud” in Space Settings › Defaults, and check that Claude or Codex is installed."),
                   "square.stack.3d.up.slash")
        case .machineAway(let name):
            notice(Text("\(name) can’t be reached. Check that it is on."), "server.rack")
        case .noAgent(let machine, let why):
            notice(why.map { Text("No agent is ready on \(machine). \($0)") } ?? Text("No agent is ready on \(machine)."), "server.rack")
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
            let choice = list.startChoice()
            let option = choice?.option, picked = choice?.destination ?? list.start?.destination
            let host = picked.flatMap { option?.host(of: $0) }
            let manyMacs = Set(options.map(\.source)).count > 1
            Section {
                picker("Space", options.map(\.id), picked: option?.id, always: true) { id in
                    options.first { $0.id == id }.map { manyMacs ? "\($0.space.name) · \($0.mac)" : $0.space.name } ?? ""
                } pick: { id in
                    list.notes.value.start?.destination = options.first { $0.id == id }?.destination(keeping: picked)
                }
                if let option, let picked {
                    picker("Runs on", option.hosts.map(\.id), picked: host?.id) { id in option.hosts.first { $0.id == id }?.name ?? "" } pick: {
                        list.notes.value.start?.destination = option.destination(keeping: picked.with(\.machine, $0.machine))
                    }
                    if let host {
                        picker("Repository", host.places.map { $0.id } + (host.takesNewFolder ? [nil] : []), picked: picked.place) { id in
                            host.places.first { $0.id == id }?.name ?? String(localized: "New Folder")
                        } pick: { list.notes.value.start?.destination = picked.with(\.place, $0) }
                        picker("Agent", host.agents, picked: picked.agent, always: Set(option.hosts.flatMap(\.agents)).count > 1) { $0.name } pick: {
                            list.notes.value.start?.destination = picked.with(\.agent, $0)
                        }
                    }
                }
            } footer: {
                if let option, let host, let picked { footer(option, host, picked) }
            }
            .listRowBackground(RowPane())
        }
    }

    /// Hidden when the only choice is the one made.
    @ViewBuilder private func picker<Value: Hashable>(
        _ title: LocalizedStringKey, _ choices: [Value], picked: Value?, always: Bool = false,
        name: @escaping (Value) -> String, pick: @escaping (Value) -> Void
    ) -> some View {
        let isOffered = picked.map(choices.contains) == true
        if always || !isOffered || choices.count > 1 {
            Picker(title, selection: Binding(get: { isOffered ? picked : nil }, set: { $0.map(pick) })) {
                if !isOffered { Text("Choose").tag(Value?.none) }
                ForEach(choices, id: \.self) { Text(name($0)).tag(Optional($0)) }
            }
        }
    }

    private func footer(
        _ option: NiruxCloud.StartListing.Option, _ host: NiruxCloud.StartListing.Host, _ picked: PhoneStart.Destination
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let system = host.system {
                if picked.place == nil {
                    Text("Runs on \(host.name) (\(system)), in a new folder.")
                } else if let place = host.places.first(where: { $0.id == picked.place })?.name {
                    Text("Runs on \(host.name) (\(system)), in a fresh copy of \(place): what you haven’t pushed isn’t there.")
                }
                let left = option.space.places.filter { $0.id != picked.place && !host.places.contains($0) }.map(\.name)
                if !left.isEmpty { Text("Only on \(option.mac): \(left.formatted()).") }
            } else {
                Text("Runs on \(host.name), with the permissions sessions have there.")
            }
        }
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

    private func hostName(_ request: NiruxCloud.StartRequest?) -> String {
        request.flatMap { list.starts.listing?.host(of: $0) } ?? (request?.machine == nil ? String(localized: "The Mac") : String(localized: "The server"))
    }

    @ViewBuilder private func sent(_ request: NiruxCloud.StartRequest, receipt: NiruxCloud.StartReceipt?) -> some View {
        let host = hostName(request)
        Section {
            progress(receipt, on: host)
            if let problem = list.starts.problem ?? list.starts.failure { notice(Text(problem), "wifi.exclamationmark", warns: true) }
        }
        .listRowBackground(RowPane())
        Section {
            Text(request.text).textSelection(.enabled)
        } footer: {
            let mac = list.starts.listing?.macs.first { $0.source == request.source }
            let space = mac?.offer.spaces?.first { $0.id == request.space }
            Text([host, space?.name, space?.places.first { $0.id == request.place }?.name, request.agent.name].compactMap(\.self).joined(separator: " · "))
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
