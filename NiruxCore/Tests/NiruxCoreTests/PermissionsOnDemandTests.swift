import Foundation
@testable import NiruxCore
import Testing

struct PermissionsOnDemandTests {
    @Test func onlyAnInstallWithNoStateWaits() {
        #expect(PermissionsOnDemand.atLaunch(saved: nil, hasStoredState: false) == .fresh)
        #expect(PermissionsOnDemand.atLaunch(saved: nil, hasStoredState: true) == nil, "a state from before asks at launch")
        let asked = PermissionsOnDemand(notificationsWait: false, hooksWait: true)
        #expect(PermissionsOnDemand.atLaunch(saved: asked, hasStoredState: true) == asked)
    }

    @Test func aMissingKeyReadsAsAsked() throws {
        let decoded = try JSONDecoder().decode(PermissionsOnDemand.self, from: Data(#"{"hooksWait":true}"#.utf8))
        #expect(decoded == PermissionsOnDemand(notificationsWait: false, hooksWait: true))
        let saved = try JSONEncoder().encode(PermissionsOnDemand.fresh)
        #expect(try JSONDecoder().decode(PermissionsOnDemand.self, from: saved) == .fresh)
    }
}
