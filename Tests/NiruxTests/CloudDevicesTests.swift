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
        XCTAssertTrue(sheet.allowButton.isHidden)

        server.device = .claimed
        waitUntil("the claim, now \(sheet.stage)") { if case .claimed = sheet.stage { true } else { false } }
        XCTAssertEqual(sheet.codeLabel.stringValue, "123 456")
        XCTAssertEqual(sheet.titleLabel.stringValue, "“Test iPhone” wants to pair")
        XCTAssertFalse(sheet.allowButton.isHidden || sheet.denyButton.isHidden)
        sheet.allow()
        waitUntil("the pairing, now \(sheet.stage)") { sheet.stage == .paired("Test iPhone") }
        let approval = try XCTUnwrap(server.requests.first { $0.url?.path == "/devices/dev_0000000001/approve" })
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(approval.httpBody)) as? [String: String], ["code": "123456"])
        XCTAssertEqual(approval.value(forHTTPHeaderField: "CF-Access-Client-Id"), mac.clientID, "the Mac allows, with its own token")

        sheet.close()
        waitUntil("the list") { section.paired.map(\.id) == ["dev_0000000001"] }
        XCTAssertNil(section.sheet)
        XCTAssertFalse(server.requests.contains { $0.httpMethod == "DELETE" }, "a phone allowed stays")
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
        section.remove(section.paired[0])
        XCTAssertFalse(server.requests.contains { $0.httpMethod == "DELETE" })

        section.remove(section.paired[0])
        waitUntil("the list, now “\(section.statusLabel.stringValue)”") {
            section.paired.isEmpty && section.statusLabel.stringValue == "No phone paired yet."
        }
        XCTAssertTrue(server.requests.contains { $0.httpMethod == "DELETE" && $0.url?.path == "/devices/dev_0000000001" })
        XCTAssertTrue(section.list.arrangedSubviews.isEmpty)
    }

    @MainActor
    func testAServerWithoutPhonesSaysHowToSetThemUp() throws {
        let (section, server, _) = try devices()
        server.phones = false
        section.refresh()
        waitUntil("the answer, now “\(section.statusLabel.stringValue)”") {
            section.statusLabel.stringValue == "nirux.example.com offers no pairing yet: set NIRUX_PHONES_CLIENT_ID on the server "
                + "(nirux-cloud’s deploy/README.md, Phones)."
        }
        XCTAssertFalse(server.requests.contains { $0.url?.path == "/devices" }, "an older server has no such route")
    }

    // MARK: - Helpers

    /// The section on its own, the Mac connected, the phones' token saved
    /// unless not `phonesSaved`; `PairingServer` answers.
    @MainActor
    private func devices(phonesSaved: Bool = true) throws -> (CloudDevicesSection, PairingServer, (macs: MemoryTokens, phones: MemoryTokens)) {
        let stores = (macs: MemoryTokens(), phones: MemoryTokens())
        try stores.macs.save(mac, for: address)
        if phonesSaved { try stores.phones.save(phones, for: address) }
        let server = PairingServer()
        let section = CloudDevicesSection(phones: stores.phones, macs: stores.macs, readServer: { [address] in address }) {
            NiruxCloudClient(server: $0, token: $1, transport: server.answer)
        }
        _ = section.views
        return (section, server, stores)
    }

    /// Add a Device…, with the sheet kept off screen, once it shows the QR code.
    @MainActor
    private func openSheet(_ section: CloudDevicesSection) throws -> DevicePairingSheet {
        var shown: DevicePairingSheet?
        section.present = { shown = $0 }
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

    /// nirux-cloud's pairing routes, for one pairing in the state a test sets.
    private final class PairingServer: @unchecked Sendable {
        enum Stage: String { case offered, claimed, approved, denied, expired, revoked }

        private let lock = NSLock()
        private var kept: [URLRequest] = []
        private var stage = Stage.offered
        private var takesPhones = true

        var requests: [URLRequest] { lock.withLock { kept } }
        var device: Stage {
            get { lock.withLock { stage } }
            set { lock.withLock { stage = newValue } }
        }
        var phones: Bool {
            get { lock.withLock { takesPhones } }
            set { lock.withLock { takesPhones = newValue } }
        }

        func answer(_ request: URLRequest) -> (Data, URLResponse) {
            lock.withLock {
                kept.append(request)
                let (status, body) = route(request.httpMethod ?? "GET", request.url?.path ?? "")
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(body.utf8), response)
            }
        }

        private func route(_ method: String, _ path: String) -> (Int, String) {
            let pairing = "/devices/dev_0000000001"
            switch (method, path) {
            case ("GET", "/protocol"):
                return (200, #"{"version":4,"phones":\#(takesPhones)}"#)
            case ("POST", "/devices"):
                stage = .offered
                let secret = Data(repeating: 7, count: 32).base64EncodedString()
                    .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
                return (201, #"{"id":"dev_0000000001","secret":"\#(secret)","expiresAt":"2026-12-10T10:02:00.000Z"}"#)
            case ("GET", "/devices"):
                return (200, stage == .approved ? "[\(shown)]" : "[]")
            case ("GET", pairing):
                return (200, shown)
            case ("POST", pairing + "/approve"):
                guard stage == .claimed else { return (409, #"{"error":"this request is no longer waiting"}"#) }
                stage = .approved
                return (200, shown)
            case ("POST", pairing + "/deny"):
                stage = .denied
                return (200, shown)
            case ("DELETE", pairing):
                stage = stage == .approved ? .revoked : .expired
                return (200, shown)
            default:
                return (404, #"{"error":"not found"}"#)
            }
        }

        private var shown: String {
            let claimed = stage == .offered ? "" : #","name":"Test iPhone","code":"123456""#
            return #"{"id":"dev_0000000001","state":"\#(stage.rawValue)"\#(claimed),"#
                + #""createdAt":"2026-12-10T10:00:00.000Z","expiresAt":"2026-12-10T10:02:00.000Z"}"#
        }
    }
}
