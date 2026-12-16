import Foundation
import Testing
@testable import NiruxCore

struct ReplyRequestTests {
    private func turn(_ text: String?) -> [NiruxCloud.Entry] {
        let said = text.map { [NiruxCloud.Entry(seq: 1, data: .message(from: .agent, text: $0, answers: nil))] } ?? []
        let opened = NiruxCloud.Runner().after(.waits(at: [.init(name: "turn-1")])).write
        return said + opened.map { .init(seq: 2, data: $0) }
    }

    @Test(arguments: [
        nil, "Done.", "Tout est prêt.", "Bien reçu !", "Tests passed. See `try?`.", "> Shall I deploy?",
        "Why?\n\nFixed.", "https://example.invalid/?", "Le titre est « Prêt ? »", "J’ai terminé. Merci !"
    ])
    func quietTurnsStillAcceptDelivery(_ text: String?) {
        let entries = turn(text)
        #expect(NiruxCloud.openWaits(entries) == ["turn-1"])
        #expect(NiruxCloud.ringing(of: "turn-1", in: nil, journal: entries) == nil)
    }

    @Test(arguments: ["Quel papier ?", "Please confirm the branch.", "J’attends ton accord.", "Which one?\n\n1. A\n2. B", "**On continue ?**"])
    func questionsCanRing(_ text: String) {
        #expect(NiruxCloud.ringing(of: "turn-1", in: nil, journal: turn(text))?.answers == .reply)
    }

    @Test func staleTurnsNeverSuppressPermissions() {
        for event: NiruxCloud.EntryData in [
            .message(from: .agent, text: "Done.", answers: nil), .message(from: .user, text: "OK", answers: nil),
            .status("working"), .status("stopped"), .unread("stop.requested"), .waitClosed("turn-1", by: nil), .waitOpened("turn-2")
        ] {
            let entries = turn("Ready?") + [.init(seq: 3, data: event),
                                            .init(seq: 4, data: .permissionRequested(wait: "p", tool: "Read", summary: "file"))]
            #expect(NiruxCloud.ringing(of: "turn-1", in: nil, journal: entries) == nil)
            #expect(NiruxCloud.ringing(of: "p", in: nil, journal: entries)?.answers == .allowOrDeny)
        }
    }

    @Test func duplicatePagesAndDeliveredDirectMessages() {
        let entries = turn("Ready?")
        let repeated = NiruxCloud.Digest(entries + entries)
        #expect(repeated.current.count == 1)
        #expect(repeated.question?.opened == 2)
        let message = NiruxCloud.DirectMessage(id: UUID(), to: .init(target: UUID(), mode: .send), text: "OK", images: [])
        let queued = entries + [.init(seq: 3, data: .direct(message))]
        for state: NiruxCloud.DirectReceipt.State in [.queued, .cancelled, .refused, .delivered, .active] {
            let journal = queued + [.init(seq: 4, data: .receipt(.init(message.id, state)))]
            #expect((NiruxCloud.Digest(journal).question == nil) == [NiruxCloud.DirectReceipt.State.delivered, .active].contains(state))
        }
    }
}
