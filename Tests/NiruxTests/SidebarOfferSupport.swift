import Foundation
@testable import Nirux

extension SidebarWorkspaceCardRenderResult {
    /// What the button at the right of the row's sentence does; nil without one.
    var offer: SidebarOfferClick? { hitAreas.lazy.compactMap(\.offer).first }
}

extension SidebarHitArea {
    var offer: SidebarOfferClick? {
        if case let .offer(_, workspaceID, action) = region { SidebarOfferClick(workspaceID: workspaceID, action: action) } else { nil }
    }
}

@MainActor
extension WorkspaceInfo {
    var choices: [SidebarRowOffer.Choice] { offers(now: Date()).flatMap(\.choices) }

    func choice(_ action: SidebarRowAction) -> SidebarRowOffer.Choice? { choices.first { $0.action == action } }
}
