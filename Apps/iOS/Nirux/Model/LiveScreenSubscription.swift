import Foundation
import NiruxCore

extension ScreenFeed {
    typealias Delivery = @MainActor @Sendable (LiveScreenPreview?) throws -> Void
    typealias Connect = @MainActor (PhoneLink, LiveScreenScope, LiveScreenGrant, @escaping Delivery) async throws -> Void

    static func live(connect: @escaping Connect = { link, scope, grant, receive in
        try await link.watchScreen(scope, grant: grant, receive: receive)
    }) -> Self {
        Self(id: { list, row in
            guard let grant = list.screenGrant, let scope = LiveScreenScope(row),
                  list.visits[row.id] == nil, list.stopOffer(row)?.turn == scope.turn,
                  LiveScreenPreview.boundary(in: list.journal(of: row)) != nil else { return nil }
            return grant.channel.uuidString + "." + scope.target.uuidString
        }, watch: { list, row, receive in
            await list.watchLiveScreen(row, connect: connect, receive: receive)
        })
    }
}

extension TaskList {
    @MainActor private final class ScreenAttempt {
        var active = true
    }

    fileprivate func watchLiveScreen(_ row: NiruxCloud.TaskSummary, connect: @escaping ScreenFeed.Connect, receive: @escaping ScreenFeed.Receive) async {
        guard !Task.isCancelled, let grant = screenGrant, grant.matches(link.phone, pairingID: link.pairingID),
              let scope = LiveScreenScope(row), let watch = screenScope(for: row, visit: notes.readings.visit(row.id)) else { return }
        let reader = Task { [weak self, link] in
            var pause = Duration.milliseconds(400)
            while !Task.isCancelled, self?.screenScope(for: row, visit: watch.visit) == watch {
                let started = ContinuousClock.now
                do {
                    let attempt = ScreenAttempt()
                    defer { attempt.active = false }
                    try await connect(link, scope, grant) { [weak self] value in
                        guard attempt.active, !Task.isCancelled, let self,
                              screenScope(for: row, visit: watch.visit) == watch else { throw CancellationError() }
                        guard let frame = value, frame.turn == watch.turn,
                              let after = LiveScreenPreview.boundary(in: journal(of: row)), after <= frame.after else { return receive(nil) }
                        receive(frame)
                    }
                } catch let failure as NiruxCloudClient.Failure where failure.saysThePhoneIsGone {
                    if !Task.isCancelled { _ = self?.reading(failure) }
                    return
                } catch {}
                guard !Task.isCancelled, self?.screenScope(for: row, visit: watch.visit) == watch else { return }
                receive(nil)
                if started.duration(to: .now) > .seconds(10) { pause = .milliseconds(400) }
                try? await Task.sleep(for: pause)
                pause = min(pause * 2, .seconds(5))
            }
        }
        screenReader?.cancel()
        screenReader = reader
        await withTaskCancellationHandler {
            await reader.value
        } onCancel: { reader.cancel() }
        if screenReader == reader { screenReader = nil }
    }
}
