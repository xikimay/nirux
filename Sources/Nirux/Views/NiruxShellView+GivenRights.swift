import Foundation

// MARK: - The rights that count (GivenRights)

extension NiruxShellView {
    /// A space's defaults with only the rights the user gave here.
    func spaceDefaults(_ spaceID: String) -> SpaceDefaults {
        counted(SpaceDefaultsStore.defaults(forSpace: spaceID), inSpace: spaceID)
    }

    func mergeRights(inSpace spaceID: String) -> Set<MergeRight> { spaceDefaults(spaceID).mergeRights }

    func counted(_ defaults: SpaceDefaults, inSpace spaceID: String) -> SpaceDefaults {
        (givenRights ?? GivenRights()).counted(defaults, inSpace: spaceID)
    }

    /// Why a right the file holds doesn't count; nil when each does.
    func uncountedRights(in defaults: SpaceDefaults, ofSpace spaceID: String) -> String? {
        guard !defaults.mergeRights.subtracting(counted(defaults, inSpace: spaceID).mergeRights).isEmpty else { return nil }
        return givenRights == nil
            ? "Nirux can’t keep in the Keychain which rights to merge you gave: none counts until it can, or you turn it on again here."
            : "defaults.json holds a right to merge that wasn’t given with a click in Nirux. It doesn’t count."
    }

    func forgetRights(ofSpace spaceID: String) {
        guard let givenRights, givenRights != givenRights.forgetting(space: spaceID) else { return }
        self.givenRights = givenRights.forgetting(space: spaceID)
        do { try rightsStore.save(givenRights.forgetting(space: spaceID)) } catch {
            NiruxDebugLog.log("GivenRights: could not forget a deleted space: \(error)")
        }
    }

    /// Has the record hold `given` and not the rest of `changed`. One taken back is out for this run even when that
    /// can't be written. The record before.
    func recordRights(_ changed: Set<MergeRight>, given: Set<MergeRight>, inSpace spaceID: String) throws -> GivenRights {
        let rights = try givenRights ?? rightsStore.load() ?? GivenRights()
        let next = changed.reduce(rights) { $0.setting($1, to: given.contains($1), inSpace: spaceID) }
        if changed.isDisjoint(with: given) { givenRights = next }
        try rightsStore.save(next)
        givenRights = next
        return rights
    }
}
