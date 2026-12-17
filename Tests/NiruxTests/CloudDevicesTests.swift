import AppKit
import XCTest
@testable import Nirux

/// Settings › Nirux Cloud › Devices pairs a phone with the server: the
/// phones' token apart from the Mac's, one QR code per pairing, Allow only
/// with the code both screens show, a pairing still open cancelled when its
/// sheet closes, Remove… only once the user says so.
final class CloudDevicesTests: XCTestCase {
    private let address = URL(string: "https://nirux.example.com")!
    private let mac = NiruxCloud.ServiceToken(clientID: "mac.access", clientSecret: "m4c-s3cr3t")
    private let phones = NiruxCloud.ServiceToken(clientID: "phones.access", clientSecret: "ph0nes-s3cr3t")

    @MainActor
    func testThePhonesTokenIsNeverTheMacsAndGetsThroughToTheServer() throws {
        let (section, server, stores) = try devices(phonesSaved: false)
        XCTAssertTrue(server.requests.isEmpty, "Settings builds the pane each time it opens: nothing asked before it shows")
        section.phoneIDField.stringValue = mac.clientID
        section.phoneSecretField.stringValue = "an0ther"
        section.savePhonesToken()
        XCTAssertEqual(
            section.statusLabel.stringValue,
            "That is this Mac’s token. Phones need a token of their own, so a QR code never carries the Mac’s."
        )
        XCTAssertFalse(stores.phones.hasToken(for: address))

        section.phoneIDField.stringValue = phones.clientID
        section.phoneSecretField.stringValue = phones.clientSecret
        section.savePhonesToken()
        waitUntil("the check, now “\(section.statusLabel.stringValue)”") {
            section.statusLabel.stringValue == "Saved: phones get through to nirux.example.com."
        }
        XCTAssertEqual(try stores.phones.token(for: address), phones)
        XCTAssertEqual(try stores.macs.token(for: address), mac)
        XCTAssertEqual(section.phoneSecretField.stringValue, "")
        let check = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(check.url?.path, "/protocol")
        XCTAssertEqual(check.value(forHTTPHeaderField: "CF-Access-Client-Id"), phones.clientID, "asked as a phone would")
    }

    @MainActor
    func testAPhonePairsOnlyWithTheCodeBothScreensShow() throws {
        let (section, server, _) = try devices()
        let sheet = try openSheet(section)
        guard case .showing(let code, _) = sheet.stage else { return XCTFail("no QR code: \(sheet.stage)") }
        XCTAssertEqual([code.device, code.server.absoluteString], ["dev_0000000001", "https://nirux.example.com"])
        XCTAssertEqual(code.token, phones, "the QR code carries the phones' token, never the Mac's")
        XCTAssertEqual(NiruxCloud.PairingCode(url: code.url), code)
        XCTAssertNotNil(sheet.qrView.image)
        XCTAssertTrue(sheet.detailLabel.stringValue.contains("Scan QR Code"))
        XCTAssertTrue(sheet.allowButton.isHidden)
        section.addDevice()
        XCTAssertEqual(server.requests.filter { $0.httpMethod == "POST" && $0.url?.path == "/devices" }.count, 1, "one pairing at a time")

        server.device = .claimed
        waitUntil("the claim, now \(sheet.stage)") { if case .claimed = sheet.stage { true } else { false } }
        XCTAssertEqual(sheet.codeLabel.stringValue, "123 456")
        XCTAssertTrue(sheet.detailLabel.stringValue.contains("only if both codes match"))
        XCTAssertTrue(sheet.detailLabel.stringValue.contains("answer shared tasks on nirux.example.com"))
        XCTAssertEqual(sheet.titleLabel.stringValue, "“Test iPhone” wants to pair")
        XCTAssertFalse(sheet.allowButton.isHidden || sheet.denyButton.isHidden)
        XCTAssertEqual(sheet.allowButton.keyEquivalent, "", "a stray Return never lets a phone in")
        sheet.allow()
        waitUntil("the pairing, now \(sheet.stage)") { sheet.stage == .paired("Test iPhone") }
        let approval = try XCTUnwrap(server.requests.first { $0.url?.path == "/devices/dev_0000000001/approve" })
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(approval.httpBody)) as? [String: String], ["code": "123456"])
        XCTAssertEqual(approval.value(forHTTPHeaderField: "CF-Access-Client-Id"), mac.clientID, "the Mac allows, with its own token")

        sheet.close()
        XCTAssertNil(section.sheet)
        section.refresh()
        waitUntil("the list") { section.paired.map(\.id) == ["dev_0000000001"] }
        XCTAssertFalse(server.requests.contains { $0.httpMethod == "DELETE" }, "a phone allowed stays")
    }

    @MainActor
    func testAPollThatFailsKeepsThePairing() throws {
        let (section, server, _) = try devices()
        let sheet = try openSheet(section)
        server.failingPolls = 2
        waitUntil("two polls refused") { server.failingPolls == 0 }
        server.device = .claimed
        waitUntil("the claim, now \(sheet.stage)") { if case .claimed = sheet.stage { true } else { false } }
        XCTAssertFalse(server.requests.contains { $0.httpMethod == "DELETE" }, "only the user ends a pairing, or the server")
    }

    /// Past its expiry, a pairing that can't be read says why instead of a
    /// code that no longer works, and leaves the pairing to the server. One
    /// the server says it no longer has has ended; a bare 404 says nothing.
    @MainActor
    func testAPairingThatCantBeReadEndsWithItsExpiry() throws {
        let (section, server, _) = try devices()
        server.expiresAt = Date().addingTimeInterval(-1)
        let sheet = try openSheet(section)
        server.failingPolls = 1_000
        waitUntil("the failure, now \(sheet.stage)") { if case .failed = sheet.stage { true } else { false } }
        XCTAssertEqual(sheet.titleLabel.stringValue, "Pairing failed")
        sheet.close()

        server.failingPolls = 0
        server.expiresAt = Date().addingTimeInterval(120)
        let forgotten = try openSheet(section)
        XCTAssertFalse(server.requests.contains { $0.httpMethod == "DELETE" }, "the server ends a pairing at its expiry")
        let reads = { server.requests.filter { $0.httpMethod == "GET" && $0.url?.path == "/devices/dev_0000000001" }.count }
        server.routeLost = true
        let before = reads()
        waitUntil("two reads answered a bare 404") { reads() >= before + 2 }
        guard case .showing = forgotten.stage else { return XCTFail("a bare 404 ended the pairing: \(forgotten.stage)") }
        server.routeLost = false
        server.forgets = true
        waitUntil("the end, now \(forgotten.stage)") { forgotten.stage == .ended }
        forgotten.close()
    }

    /// Allow whose answer is lost, and the read after it: the sheet doesn't
    /// say it failed, it follows the pairing until the server answers.
    @MainActor
    func testAnAllowWhoseAnswerIsLostFollowsTheServer() throws {
        let (section, server, _) = try devices()
        let sheet = try openSheet(section)
        server.device = .claimed
        waitUntil("the claim, now \(sheet.stage)") { if case .claimed = sheet.stage { true } else { false } }
        server.losesAllowsAnswer = true
        sheet.allow()
        waitUntil("the pairing, now \(sheet.stage)") { sheet.stage == .paired("Test iPhone") }
        XCTAssertFalse(server.requests.contains { $0.httpMethod == "DELETE" })
    }

    /// Allow whose answer and reads are lost: the sheet waits for the server,
    /// and closing it then leaves the phone the server may have let in.
    @MainActor
    func testClosingAfterALostAllowKeepsThePhone() throws {
        let (section, server, _) = try devices()
        let sheet = try openSheet(section)
        server.device = .claimed
        waitUntil("the claim, now \(sheet.stage)") { if case .claimed = sheet.stage { true } else { false } }
        server.losesAllowsAnswer = true
        server.failingPolls = 1_000
        sheet.allow()
        waitUntil("Allow landed") { server.device == .approved }
        guard case .answered = sheet.stage else { return XCTFail("not waiting for the server: \(sheet.stage)") }
        XCTAssertTrue(sheet.allowButton.isHidden)
        XCTAssertEqual(sheet.closeButton.title, "Close", "closing no longer cancels")
        sheet.close()
        section.refresh()
        waitUntil("the list") { section.paired.map(\.id) == ["dev_0000000001"] }
        XCTAssertFalse(server.requests.contains { $0.httpMethod == "DELETE" })
    }

    /// Allow that failed may still land: a read showing the claim still
    /// waiting brings back neither Allow nor Cancel, and closing deletes nothing.
    @MainActor
    func testAFailedAllowStillWaitsForTheServer() throws {
        let (section, server, _) = try devices()
        let reads = { server.requests.filter { $0.httpMethod == "GET" && $0.url?.path == "/devices/dev_0000000001" }.count }
        for reply in [(503, ""), (504, "")] {
            let sheet = try openSheet(section)
            server.allowReply = nil
            server.device = .claimed
            waitUntil("the claim, now \(sheet.stage)") { if case .claimed = sheet.stage { true } else { false } }
            server.allowReply = .success(reply)
            let before = reads()
            sheet.allow()
            waitUntil("two reads after Allow answered \(reply.0)") { reads() >= before + 2 }
            guard case .answered = sheet.stage else { return XCTFail("\(reply.0): \(sheet.stage)") }
            XCTAssertTrue(sheet.allowButton.isHidden)
            XCTAssertTrue(sheet.detailLabel.stringValue.hasSuffix("Waiting to see whether nirux.example.com took your answer…"))
            sheet.close()
        }
        section.refresh()
        waitUntil("the list") { server.requests.contains { $0.httpMethod == "GET" && $0.url?.path == "/devices" } }
        XCTAssertFalse(server.requests.contains { $0.httpMethod == "DELETE" })
    }

    /// Allow the API refuses, on a claim still waiting: the sheet says why
    /// and ends the claim, so the phone can scan a new code. Unless the
    /// claim can't be read: an earlier send may have landed.
    @MainActor
    func testAnAllowRefusedSaysWhy() throws {
        let (section, server, _) = try devices()
        let refusal: Result<(Int, String), URLError> = .success((409, #"{"error":"this request is no longer waiting, or shows another code"}"#))
        let unread = try openSheet(section)
        server.device = .claimed
        waitUntil("the claim, now \(unread.stage)") { if case .claimed = unread.stage { true } else { false } }
        server.allowReply = refusal
        server.failingPolls = 1_000
        unread.allow()
        waitUntil("the reason, now \(unread.stage)") { if case .answered(_, _?) = unread.stage { true } else { false } }
        unread.close()
        server.failingPolls = 0

        server.allowReply = nil
        let sheet = try openSheet(section)
        server.device = .claimed
        waitUntil("the claim, now \(sheet.stage)") { if case .claimed = sheet.stage { true } else { false } }
        XCTAssertFalse(server.requests.contains { $0.httpMethod == "DELETE" }, "nothing deleted on a claim it couldn't read")
        server.allowReply = refusal
        sheet.allow()
        waitUntil("the failure, now \(sheet.stage)") { if case .failed = sheet.stage { true } else { false } }
        XCTAssertEqual(sheet.detailLabel.stringValue, "The server answered 409: this request is no longer waiting, or shows another code.")
        XCTAssertFalse(sheet.againButton.isHidden)
        waitUntil("the claim ended") { server.device == .expired }
    }

    /// Allow that never reached the API (a rate limit, a tunnel's 404)
    /// changed nothing: the sheet says why and lets the user answer again.
    @MainActor
    func testAnAllowNotSentCanBeAnsweredAgain() throws {
        let (section, server, _) = try devices()
        let sheet = try openSheet(section)
        server.device = .claimed
        waitUntil("the claim, now \(sheet.stage)") { if case .claimed = sheet.stage { true } else { false } }
        let replies: [Result<(Int, String), URLError>] = [
            .success((429, "")), .success((404, "Not Found")), .success((403, #"{"error":"Cloudflare Access refused this request"}"#)),
            .failure(URLError(.notConnectedToInternet))
        ]
        for reply in replies {
            server.allowReply = reply
            sheet.allow()
            waitUntil("Allow again after \(reply), now \(sheet.stage)") { if case .claimed(_, _?) = sheet.stage { true } else { false } }
            XCTAssertFalse(sheet.allowButton.isHidden)
            XCTAssertTrue(sheet.detailLabel.stringValue.hasSuffix("Answer again only if your iPhone still shows the same code."))
        }
        server.allowReply = nil
        sheet.allow()
        waitUntil("the pairing, now \(sheet.stage)") { sheet.stage == .paired("Test iPhone") }
    }

    @MainActor
    func testASheetClosedWhileAllowIsOnItsWayLetsItLand() throws {
        try checkLateAllow(losesReply: false)
        try checkLateAllow(losesReply: true)
    }

    @MainActor
    private func checkLateAllow(losesReply: Bool) throws {
        let (section, server, _) = try devices()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [], backing: .buffered, defer: true)
        window.contentView = section.list
        defer { window.contentView = nil }
        waitUntil("the initial list") { section.statusLabel.stringValue == "No phone paired yet." }
        let sheet = try openSheet(section)
        server.device = .claimed
        waitUntil("the claim, now \(sheet.stage)") { if case .claimed = sheet.stage { true } else { false } }
        server.holdsAllow = true
        server.losesAllowsAnswer = losesReply
        sheet.allow()
        waitUntil("Allow on its way") { server.allowHeld }
        let beforeClose = server.requests.count
        var listed = false
        section.onResize = { listed = true }
        sheet.close()
        XCTAssertNil(section.sheet)
        waitUntil("Close listed the phones before Allow landed") { listed }
        XCTAssertTrue(section.paired.isEmpty)
        server.holdsAllow = false
        waitUntil("the approved phone to appear automatically (lost reply: \(losesReply))") { section.paired.map(\.id) == ["dev_0000000001"] }
        XCTAssertEqual(section.list.arrangedSubviews.count, 1)
        XCTAssertFalse(server.requests.dropFirst(beforeClose).contains { $0.httpMethod == "GET" && $0.url?.path == "/devices/dev_0000000001" })
        guard case .answered = sheet.stage else { return XCTFail("a closed sheet moved on: \(sheet.stage)") }
        XCTAssertFalse(server.requests.contains { $0.httpMethod == "DELETE" })
    }

    /// Allow whose answer and reads are lost until the claim's expiry: the
    /// sheet can't tell what the server took, and offers no second code.
    @MainActor
    func testAnAllowNeverAnsweredSaysWhereToLook() throws {
        let (section, server, _) = try devices()
        let sheet = try openSheet(section)
        server.expiresAt = Date().addingTimeInterval(3)
        server.device = .claimed
        waitUntil("the claim, now \(sheet.stage)") { if case .claimed = sheet.stage { true } else { false } }
        server.losesAllowsAnswer = true
        server.failingPolls = 1_000
        sheet.allow()
        waitUntil("the sheet giving up, now \(sheet.stage)") { if case .unanswered = sheet.stage { true } else { false } }
        XCTAssertEqual(sheet.titleLabel.stringValue, "No answer from nirux.example.com")
        XCTAssertTrue(sheet.againButton.isHidden, "a new code could pair the same phone twice")
        sheet.close()
    }

    /// A phones' token the server refuses shows no QR code: the scan would fail.
    @MainActor
    func testAPhonesTokenTheServerRefusesShowsNoCode() throws {
        let (section, server, _) = try devices()
        server.refusesPhones = true
        var shown: DevicePairingSheet?
        section.present = { shown = $0; return true }
        section.addDevice()
        let sheet = try XCTUnwrap(shown)
        waitUntil("the failure, now \(sheet.stage)") { if case .failed = sheet.stage { true } else { false } }
        XCTAssertTrue(
            sheet.detailLabel.stringValue.hasPrefix("Phones don’t get through yet. Cloudflare Access refused the service token"),
            sheet.detailLabel.stringValue
        )
        XCTAssertFalse(server.requests.contains { $0.httpMethod == "POST" && $0.url?.path == "/devices" })
        sheet.close()
    }

    @MainActor
    func testAllowRacingTheClaimsExpiryEndsThePairing() throws {
        let (section, server, _) = try devices()
        let sheet = try openSheet(section)
        server.device = .claimed
        waitUntil("the claim, now \(sheet.stage)") { if case .claimed = sheet.stage { true } else { false } }
        server.claimExpiresFirst = true
        sheet.allow()
        waitUntil("the end, now \(sheet.stage)") { sheet.stage == .ended }
        XCTAssertEqual(sheet.titleLabel.stringValue, "The pairing ended")
        XCTAssertFalse(server.requests.contains { $0.httpMethod == "DELETE" })
    }

    @MainActor
    func testDenyEndsTheClaimAndClosingCancelsAPairingStillOpen() throws {
        let (section, server, _) = try devices()
        let denied = try openSheet(section)
        server.device = .claimed
        waitUntil("the claim, now \(denied.stage)") { if case .claimed = denied.stage { true } else { false } }
        denied.deny()
        waitUntil("the denial, now \(denied.stage)") { denied.stage == .denied }
        XCTAssertTrue(server.requests.contains { $0.url?.path == "/devices/dev_0000000001/deny" })
        denied.close()

        server.device = .offered
        let open = try openSheet(section)
        open.close()
        waitUntil("the cancel") { server.requests.contains { $0.httpMethod == "DELETE" && $0.url?.path == "/devices/dev_0000000001" } }
        XCTAssertEqual(server.requests.filter { $0.httpMethod == "DELETE" }.count, 1, "the denied pairing was over already")
    }

    @MainActor
    func testRemoveEndsAPhonesAccessOnceTheUserSaysSo() throws {
        let (section, server, _) = try devices()
        server.device = .approved
        section.refresh()
        waitUntil("the list") { section.paired.count == 1 }
        XCTAssertEqual(section.list.arrangedSubviews.count, 1)
        var answers = [false, true]
        section.confirmRemove = { _, answer in answer(answers.removeFirst()) }
        let first = try removeButton(in: section)
        first.performClick(nil)
        section.refresh()
        waitUntil("the second list") { !first.isDescendant(of: section.list) }
        XCTAssertFalse(server.requests.contains { $0.httpMethod == "DELETE" }, "not without the user's word")

        try removeButton(in: section).performClick(nil)
        waitUntil("the list, now “\(section.statusLabel.stringValue)”") {
            section.paired.isEmpty && section.statusLabel.stringValue == "No phone paired yet."
        }
        XCTAssertTrue(server.requests.contains { $0.httpMethod == "DELETE" && $0.url?.path == "/devices/dev_0000000001" })
        XCTAssertTrue(section.list.arrangedSubviews.isEmpty)
    }

    @MainActor
    func testSwitchingServersInvalidatesOldButtonsAndOpenConfirmationsEvenWithTheSameIDs() throws {
        var current = address
        let other = try XCTUnwrap(URL(string: "https://other.invalid"))
        let (section, server, stores) = try devices(namesake: true, readServer: { current })
        try stores.macs.save(mac, for: other)
        server.device = .approved
        section.refresh()
        waitUntil("first server’s pairings") { section.paired.count == 2 }
        let old = try removeButton(in: section)
        var confirmation: ((Bool) -> Void)?
        section.confirmRemove = { alert, answer in
            XCTAssertTrue(alert.messageText.contains(NiruxCloud.name(current)))
            confirmation = answer
        }
        old.performClick(nil)
        let confirmOld = try XCTUnwrap(confirmation)
        confirmation = nil
        current = other
        section.serverChanged()
        XCTAssertTrue(section.paired.isEmpty)
        XCTAssertTrue(section.list.arrangedSubviews.isEmpty)
        section.removeAction(old)
        XCTAssertNil(confirmation)
        waitUntil("second server’s pairings") { section.paired.count == 2 }
        let fresh = try removeButton(in: section)
        XCTAssertEqual(old.identifier, fresh.identifier)
        old.performClick(nil)
        XCTAssertNil(confirmation)
        confirmOld(true)
        fresh.performClick(nil)
        try XCTUnwrap(confirmation)(true)
        waitUntil("the second server lost only its second pairing") { section.paired.map(\.id) == ["dev_9000000001"] }
        let removed = server.requests.filter { $0.httpMethod == "DELETE" }
        XCTAssertEqual(removed.compactMap { $0.url?.absoluteString }, ["https://other.invalid/devices/dev_0000000001"])
    }

    @MainActor
    func testRemoveDistinguishesTwoPhonesWithTheSameNameAndDate() throws {
        let (section, server, _) = try devices(namesake: true)
        server.device = .approved
        section.refresh()
        waitUntil("both pairings") { section.paired.count == 2 }
        let ids = ["dev_9000000001", "dev_0000000001"]
        let buttons = try section.list.arrangedSubviews.enumerated().map { index, view in
            let row = try XCTUnwrap(view as? NSStackView)
            let label = try XCTUnwrap(row.arrangedSubviews.first as? NSTextField)
            let remove = try XCTUnwrap(row.arrangedSubviews.last as? NSButton)
            let name = "Test iPhone · \(ids[index])"
            XCTAssertTrue(label.stringValue.hasPrefix(name))
            XCTAssertEqual(remove.accessibilityLabel(), "Remove \(name)")
            return remove
        }
        section.confirmRemove = { alert, answer in
            XCTAssertEqual(alert.messageText, "Remove “Test iPhone · dev_0000000001” from nirux.example.com?")
            XCTAssertTrue(alert.informativeText.contains("all spaces"))
            answer(true)
        }
        try XCTUnwrap(buttons.last).performClick(nil)
        waitUntil("only the first pairing remains") { section.paired.map(\.id) == [ids[0]] }
        XCTAssertEqual(server.requests.filter { $0.httpMethod == "DELETE" }.compactMap { $0.url?.path }, ["/devices/\(ids[1])"])
    }

    @MainActor
    func testAServerWithoutPhonesSaysHowToSetThemUp() throws {
        let (section, server, _) = try devices()
        server.spoken = #"{"version":5,"phones":false}"#
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [], backing: .buffered, defer: true)
        window.contentView = section.list
        defer { window.contentView = nil }
        waitUntil("the answer, now “\(section.statusLabel.stringValue)”") {
            section.statusLabel.stringValue
                == "nirux.example.com offers no pairing yet: set up phones on the server as nirux-cloud’s deploy/README.md says (Phones)."
        }
        XCTAssertFalse(server.requests.contains { $0.url?.path == "/devices" }, "an older server has no such route")
    }

    /// A server from before phones (protocol 4 has steps, not pairing): Devices
    /// and Pair iPhone… say to update it, and ask it nothing it lacks.
    @MainActor
    func testAnOlderServerAsksForAnUpdate() throws {
        let (section, server, _) = try devices()
        server.spoken = #"{"version":4}"#
        let update = "nirux.example.com runs a nirux-cloud from before phones: update nirux-cloud on the server, then pair."
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [], backing: .buffered, defer: true)
        window.contentView = section.list
        defer { window.contentView = nil }
        waitUntil("the answer, now “\(section.statusLabel.stringValue)”") { section.statusLabel.stringValue == update }

        var shown: DevicePairingSheet?
        section.present = { shown = $0; return true }
        section.addDevice()
        let sheet = try XCTUnwrap(shown)
        waitUntil("the sheet's answer, now \(sheet.stage)") { if case .failed(update) = sheet.stage { true } else { false } }
        XCTAssertFalse(server.requests.contains { $0.url?.path.hasPrefix("/devices") == true })
        sheet.close()
    }

    // MARK: - Helpers

    @MainActor
    private func removeButton(in section: CloudDevicesSection) throws -> NSButton {
        let row = try XCTUnwrap(section.list.arrangedSubviews.last as? NSStackView)
        return try XCTUnwrap(row.arrangedSubviews.last as? NSButton)
    }

    /// The section on its own, the Mac connected, the phones' token saved
    /// unless not `phonesSaved`; `PairingServer` answers.
    @MainActor
    private func devices(
        phonesSaved: Bool = true, namesake: Bool = false, readServer: (() -> URL?)? = nil
    ) throws -> (CloudDevicesSection, PairingServer, (macs: MemoryTokens, phones: MemoryTokens)) {
        let stores = (macs: MemoryTokens(), phones: MemoryTokens())
        try stores.macs.save(mac, for: address)
        if phonesSaved { try stores.phones.save(phones, for: address) }
        let server = PairingServer(namesake: namesake)
        let section = CloudDevicesSection(phones: stores.phones, macs: stores.macs, readServer: readServer ?? { [address] in address }) {
            NiruxCloudClient(server: $0, token: $1, transport: server.answer)
        }
        _ = section.views
        return (section, server, stores)
    }

    /// Pair iPhone…, with the sheet kept off screen, once it shows the QR code.
    @MainActor
    private func openSheet(_ section: CloudDevicesSection) throws -> DevicePairingSheet {
        var shown: DevicePairingSheet?
        section.present = { shown = $0; return true }
        section.addDevice()
        let sheet = try XCTUnwrap(shown)
        XCTAssertTrue(section.sheet === sheet)
        waitUntil("the QR code, now \(sheet.stage)") { if case .showing = sheet.stage { true } else { false } }
        return sheet
    }

    private final class MemoryTokens: CloudTokenStore {
        private var kept: [URL: NiruxCloud.ServiceToken] = [:]

        func hasToken(for server: URL) -> Bool { kept[server] != nil }
        func token(for server: URL) throws -> NiruxCloud.ServiceToken? { kept[server] }
        func save(_ token: NiruxCloud.ServiceToken, for server: URL) throws { kept[server] = token }
        func delete(for server: URL) throws { kept[server] = nil }
    }

    /// nirux-cloud's pairing routes, with an optional second phone of the same name.
    private final class PairingServer: @unchecked Sendable {
        enum Stage: String { case offered, claimed, approved, denied, expired, revoked }

        private let lock = NSLock()
        private var kept: [URLRequest] = []
        private var stage = Stage.offered
        private var spokenProtocol = #"{"version":5,"phones":true}"#
        private var refusedPolls = 0
        private var expiresFirst = false
        private var expiry = Date().addingTimeInterval(120)
        private var forgotten = false
        private var losesAnswer = false
        private var holding = false
        private var held = false
        private var refusing = false
        private var lost = false
        private var allowAnswer: Result<(Int, String), URLError>?
        /// The code the request being answered carries.
        private var approvalCode: String?

        private let namesake: Bool

        init(namesake: Bool = false) {
            self.namesake = namesake
        }

        var requests: [URLRequest] { lock.withLock { kept } }
        var device: Stage {
            get { lock.withLock { stage } }
            set { lock.withLock { stage = newValue } }
        }
        /// What GET /protocol answers.
        var spoken: String {
            get { lock.withLock { spokenProtocol } }
            set { lock.withLock { spokenProtocol = newValue } }
        }
        /// The next polls the server answers 503.
        var failingPolls: Int {
            get { lock.withLock { refusedPolls } }
            set { lock.withLock { refusedPolls = newValue } }
        }
        var expiresAt: Date {
            get { lock.withLock { expiry } }
            set { lock.withLock { expiry = newValue } }
        }
        /// GET of the pairing answers 404, as for a pairing removed.
        var forgets: Bool {
            get { lock.withLock { forgotten } }
            set { lock.withLock { forgotten = newValue } }
        }
        /// Allow lands, but its answer and the read after it are lost.
        var losesAllowsAnswer: Bool {
            get { lock.withLock { losesAnswer } }
            set { lock.withLock { losesAnswer = newValue } }
        }
        /// Allow stays on its way while this holds, unless the sheet gives it up.
        var holdsAllow: Bool {
            get { lock.withLock { holding } }
            set { lock.withLock { holding = newValue } }
        }
        var allowHeld: Bool { lock.withLock { held } }
        /// Access turns the phones' token away.
        var refusesPhones: Bool {
            get { lock.withLock { refusing } }
            set { lock.withLock { refusing = newValue } }
        }
        /// What Allow answers, or throws, instead of landing.
        var allowReply: Result<(Int, String), URLError>? {
            get { lock.withLock { allowAnswer } }
            set { lock.withLock { allowAnswer = newValue } }
        }
        /// GET of the pairing answers a bare 404, as a tunnel or a redeploy does.
        var routeLost: Bool {
            get { lock.withLock { lost } }
            set { lock.withLock { lost = newValue } }
        }
        /// The claim expires just before Allow reaches the server.
        var claimExpiresFirst: Bool {
            get { lock.withLock { expiresFirst } }
            set { lock.withLock { expiresFirst = newValue } }
        }

        func answer(_ request: URLRequest) async throws -> (Data, URLResponse) {
            if request.url?.path.hasSuffix("/approve") == true, holdsAllow {
                lock.withLock { held = true }
                defer { lock.withLock { held = false } }
                while holdsAllow { try await Task.sleep(for: .milliseconds(20)) }
            }
            if request.url?.path.hasSuffix("/approve") == true, case .failure(let cut)? = allowReply { throw cut }
            return lock.withLock {
                kept.append(request)
                approvalCode = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }?["code"]
                let refused = refusing && request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "phones.access"
                let (status, body) = refused ? (403, "") : route(request.httpMethod ?? "GET", request.url?.path ?? "")
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(body.utf8), response)
            }
        }

        private func route(_ method: String, _ path: String) -> (Int, String) {
            let pairing = "/devices/dev_0000000001"
            switch (method, path) {
            case ("GET", "/protocol"):
                return (200, spokenProtocol)
            case ("POST", "/devices"):
                stage = .offered
                let secret = Data(repeating: 7, count: 32).base64EncodedString()
                    .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
                return (201, #"{"id":"dev_0000000001","secret":"\#(secret)","expiresAt":"\#(iso(expiry))"}"#)
            case ("GET", "/devices"):
                var rows = stage == .approved ? [shown] : []
                if namesake { rows.insert(record("dev_9000000001", .approved), at: 0) }
                return (200, "[" + rows.joined(separator: ",") + "]")
            case ("GET", pairing):
                if lost { return (404, "Not Found") }
                if forgotten { return (404, #"{"error":"device not found"}"#) }
                guard refusedPolls == 0 else {
                    refusedPolls -= 1
                    return (503, "")
                }
                return (200, shown)
            case ("POST", pairing + "/approve"):
                if case .success(let reply)? = allowAnswer { return reply }
                if expiresFirst { stage = .expired }
                guard stage == .claimed, approvalCode == "123456" else {
                    return (409, #"{"error":"this request is no longer waiting, or shows another code"}"#)
                }
                stage = .approved
                if losesAnswer {
                    refusedPolls = max(refusedPolls, 1)
                    return (503, "")
                }
                return (200, shown)
            case ("POST", pairing + "/deny"):
                guard stage == .claimed else { return (409, #"{"error":"this request is no longer waiting"}"#) }
                stage = .denied
                return (200, shown)
            case ("DELETE", pairing):
                guard [.offered, .claimed, .approved].contains(stage) else {
                    return (409, #"{"error":"this device is already removed, denied or expired"}"#)
                }
                stage = stage == .approved ? .revoked : .expired
                return (200, shown)
            default:
                return (404, #"{"error":"not found"}"#)
            }
        }

        private var shown: String { record("dev_0000000001", stage) }

        private func record(_ id: String, _ stage: Stage) -> String {
            let claimed = stage == .offered ? "" : #","name":"Test iPhone","code":"123456""#
            let approved = stage == .approved ? #","approvedAt":"2026-12-10T10:00:00.000Z""# : ""
            return #"{"id":"\#(id)","state":"\#(stage.rawValue)"\#(claimed)\#(approved),"#
                + #""createdAt":"2026-12-10T10:00:00.000Z","expiresAt":"\#(iso(expiry))"}"#
        }

        private func iso(_ date: Date) -> String {
            date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        }
    }
}
