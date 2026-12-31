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
            ? "Nirux can’t keep in the Keychain which rights to merge you gave: none counts until it can. It tries again when you open Space Settings."
            : "defaults.json holds a right to merge that wasn’t given with a click in Nirux. It doesn’t count."
    }

    func forgetRights(ofSpace spaceID: String) {
        guard let givenRights, givenRights != givenRights.forgetting(space: spaceID) else { return }
        self.givenRights = givenRights.forgetting(space: spaceID)
        do { try rightsStore.save(givenRights.forgetting(space: spaceID)) } catch {
            NiruxDebugLog.log("GivenRights: could not forget a deleted space: \(error)")
        }
    }

    /// The record, read again while it, or a space's file it is to trust, couldn't be.
    func rightsRecord() throws -> GivenRights {
        guard let known = givenRights else {
            let rights = try rightsStore.take()
            givenRights = rights
            return rights
        }
        if !known.unread.isEmpty, let rights = try? rightsStore.take() { givenRights = rights }
        return givenRights ?? known
    }

    /// The space's rights are `given` from now on. One taken back is out for this run even when that can't be written.
    func recordRights(_ given: Set<MergeRight>, inSpace spaceID: String) throws {
        let rights = try rightsRecord(), next = rights.setting(given, inSpace: spaceID)
        guard next != rights else { return }
        if given.allSatisfy({ rights.has($0, inSpace: spaceID) }) { givenRights = next }
        try rightsStore.save(next)
        givenRights = next
    }
}
