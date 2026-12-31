import Foundation

// MARK: - The rights that count (GivenRights)

extension NiruxShellView {
    /// A space's defaults with only the rights the user gave here.
    func spaceDefaults(_ spaceID: String) -> SpaceDefaults {
        counted(SpaceDefaultsStore.defaults(forSpace: spaceID), inSpace: spaceID)
    }

    /// Reads the record again first, once a minute, while it couldn't be.
    func mergeRights(inSpace spaceID: String) -> Set<MergeRight> {
        if givenRights == nil, Date().timeIntervalSince(rightsReadAt) >= 60 { _ = try? rightsRecord() }
        return spaceDefaults(spaceID).mergeRights
    }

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
        guard let givenRights else { return }
        do { try keepRights(givenRights.forgetting(space: spaceID)) } catch {
            NiruxDebugLog.log("GivenRights: could not forget a deleted space: \(error)")
        }
    }

    /// The space's file was written whole: what it lost isn't given any more.
    func followRights(in defaults: SpaceDefaults, ofSpace spaceID: String) {
        guard let rights = try? rightsRecord() else { return }
        try? keepRights(rights.setting(rights.counted(defaults, inSpace: spaceID).mergeRights, inSpace: spaceID))
    }

    /// The record, read or written again while it, or a space's file it is to trust, couldn't be.
    func rightsRecord() throws -> GivenRights {
        guard let known = givenRights else {
            rightsReadAt = Date()
            let rights = try rightsStore.take()
            (givenRights, storedRights) = (rights, rights)
            return rights
        }
        let files = known.unread.isEmpty ? nil : try? SpaceDefaultsStore.all()
        let rights = files.map(known.keeping) ?? known
        guard rights != storedRights, (try? rightsStore.save(rights)) != nil else { return known }
        (givenRights, storedRights) = (rights, rights)
        return rights
    }

    /// A right taken back is out for this run even when that can't be written.
    func keepRights(_ next: GivenRights) throws {
        if try next.isWithin(rightsRecord()) { givenRights = next }
        if next != storedRights { try rightsStore.save(next) }
        (givenRights, storedRights) = (next, next)
    }
}
