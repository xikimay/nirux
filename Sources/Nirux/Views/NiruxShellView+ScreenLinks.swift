import AppKit
import NiruxCore

@MainActor
final class ScreenListener {
    let grant: LiveScreenGrant
    let token: NiruxCloud.ServiceToken
    let reference = ScreenReference()
    var task: Task<Void, Never>?

    func stop() {
        task?.cancel()
        reference.reset()
    }

    init(grant: LiveScreenGrant, token: NiruxCloud.ServiceToken) {
        self.grant = grant
        self.token = token
    }

    deinit { task?.cancel() }
}

@MainActor
final class ScreenReference {
    private var reader: LiveScreenReader?
    private var interval: (turn: UUID, after: Int)?

    func reset() {
        reader = nil
        interval = nil
    }

    func sample(turn: UUID, after: Int?, read: (LiveScreenReader) -> String?) -> LiveScreenPreview? {
        guard let after else {
            reset()
            return nil
        }
        if turn != interval?.turn || after != interval?.after { reset() }
        let current = reader ?? LiveScreenReader()
        interval = (turn, after)
        reader = current
        guard let text = read(current) else { return nil }
        return LiveScreenPreview(turn: turn, after: after, text: text)
    }
}

extension NiruxShellView {
    func wireScreenLinks(closeCode: @escaping @MainActor () -> Void) {
        let center = NotificationCenter.default
        catchUpObservers.add(center.addObserver(forName: .liveScreenAvailabilityDidChange, object: self, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                closeCode()
                self?.stopLiveScreens()
                self?.followCloudJournalsAway(soon: true)
            }
        }, on: center)
        screenAccess.changed = { [weak self] in
            guard let self else { return }
            for (device, listener) in screenListeners where screenAccess.grants[device]?.channel != listener.grant.channel {
                listener.stop()
                screenListeners[device] = nil
            }
            followCloudJournalsAway(soon: true)
        }
    }

    func prepareScreenLinks(_ server: URL) {
        guard server == Self.currentCloudServer() else { return }
        screenAccess.select(server)
        setLiveScreenInstallation(screenAccess.installation, for: server)
    }

    func stopLiveScreens() {
        for listener in screenListeners.values { listener.stop() }
        screenListeners.removeAll()
    }

    func reconcileScreenLinks(_ client: NiruxCloudClient?) {
        guard let client, cloudJournalCenter.screenServers.contains(client.server),
              client.server == Self.currentCloudServer() else { return stopLiveScreens() }
        prepareScreenLinks(client.server)
        guard liveScreenEnabled else { return stopLiveScreens() }
        for grant in screenAccess.grants.values {
            if let listener = screenListeners[grant.device], listener.token == client.token, listener.grant.channel == grant.channel { continue }
            let listener = ScreenListener(grant: grant, token: client.token)
            screenListeners[grant.device]?.stop()
            screenListeners[grant.device] = listener
            listener.task = Task { [weak self, weak listener, reference = listener.reference] in
                defer {
                    if self?.screenListeners[grant.device] === listener { self?.screenListeners[grant.device] = nil }
                }
                var retry = Duration.milliseconds(400)
                while !Task.isCancelled, self?.listening(grant) == true {
                    do {
                        let devices = try await client.devices()
                        guard !Task.isCancelled, let access = self?.screenAccess, self?.listening(grant) == true else { return }
                        let device = devices.first { $0.id == grant.device }
                        if device?.state == .approved && device?.screenKey == nil { throw CancellationError() }
                        guard let device, grant.matches(device) else {
                            try? access.remove(grant.device, on: grant.server)
                            return
                        }
                        let started = ContinuousClock.now
                        defer { if started.duration(to: .now) > .seconds(10) { retry = .milliseconds(400) } }
                        try await client.serveScreens(for: grant) { [weak self] scope in
                            guard let self, listening(grant) else { throw CancellationError() }
                            return try sampleScreen(scope, server: grant.server, reference: reference)
                        } ended: { reference.reset() }
                    } catch {}
                    reference.reset()
                    try? await Task.sleep(for: retry)
                    retry = min(.seconds(5), retry * 2)
                }
            }
        }
    }

    private func listening(_ grant: LiveScreenGrant) -> Bool {
        liveScreenEnabled && cloudJournalCenter.screenServers.contains(grant.server)
            && screenListeners[grant.device]?.grant.channel == grant.channel
            && liveScreens.installation?.installation == grant.installation && screenAccess.server == grant.server
    }

    func sampleScreen(_ request: LiveScreenScope, server: URL, reference: ScreenReference) throws -> LiveScreenPreview? {
        guard let task = workspaces.first(where: { $0.cloudJournal?.line.taskID == request.task && $0.cloudJournal?.server == server }),
              task.profileID == request.space, !task.isLead, let journal = task.cloudJournal, journal.leadGeneration == nil,
              journal.retiredAt == nil, directAllowed(task, journal: journal), let binding = journal.conversation,
              binding.target == request.target, let turn = cloudJournalCenter.mail[journal.line.key]?.currentTurn,
              turn.id == request.turn, binding.process == turn.mark.process else {
            reference.reset()
            throw CancellationError()
        }
        return reference.sample(turn: turn.id, after: journal.line.liveScreenAfter) { reader in
            self.liveScreenText(in: task, journal: journal, binding: binding, turn: turn.mark, reader: reader)
        }
    }
}
