import Foundation

// MARK: - The rights that count (GivenRights)

extension NiruxShellView {
    /// A space's defaults with only the rights the user gave here.
    func spaceDefaults(_ spaceID: String) -> SpaceDefaults {
        counted(SpaceDefaultsStore.defaults(forSpace: spaceID), inSpace: spaceID)
    }

    /// Tries the record again first while it, or a file it is to trust, couldn't be read: every ten minutes, since the
    /// Keychain may ask the user.
    func mergeRights(inSpace spaceID: String) -> Set<MergeRight> {
        if givenRights?.unread.isEmpty != true, Date().timeIntervalSince(rightsReadAt) >= 600 { tryRightsAgain() }
        return spaceDefaults(spaceID).mergeRights
    }

    private func tryRightsAgain() {
        guard givenRights == nil else { return _ = try? rightsRecord() }
        guard !isReadingRights else { return }
        isReadingRights = true
        Task { [weak self, rightsStore] in
            // Its question to a user who is away must stop nothing else.
            let read = await Task.detached { Result { try rightsStore.load() } }.value
            guard let self else { return }
            (isReadingRights, rightsReadAt) = (false, Date())
            guard let rights = try? rightsStore.take(read, at: sideEffects.wallNow()) else { return }
            (givenRights, storedRights) = (rights, rights)
            endRights()
        }
    }

    func counted(_ defaults: SpaceDefaults, inSpace spaceID: String) -> SpaceDefaults {
        (givenRights ?? GivenRights()).counted(defaults, inSpace: spaceID, at: sideEffects.wallNow())
    }

    /// Until when those that count do; none for the ones given for good.
    func rightEnds(inSpace spaceID: String) -> [MergeRight: Date] {
        let counted = mergeRights(inSpace: spaceID)
        return (givenRights?.given(inSpace: spaceID) ?? [:]).filter { counted.contains($0.key) && $0.value != .distantFuture }
    }

    /// When those over by now ended.
    func endedRights(inSpace spaceID: String) -> [MergeRight: Date] {
        let now = sideEffects.wallNow()
        return (givenRights?.given(inSpace: spaceID) ?? [:]).filter { $0.value <= now }
    }

    /// Why a right the file holds doesn't count; nil when each does, or did until its end.
    func uncountedRights(in defaults: SpaceDefaults, ofSpace spaceID: String) -> String? {
        let uncounted = defaults.mergeRights.subtracting(counted(defaults, inSpace: spaceID).mergeRights)
        guard !uncounted.subtracting(endedRights(inSpace: spaceID).keys).isEmpty else { return nil }
        guard let givenRights else {
            return "Nirux can’t keep in the Keychain which rights to merge you gave: none counts until it can. It tries again when you open Space Settings."
        }
        return givenRights.unread.contains(spaceID)
            ? "Nirux couldn’t read defaults.json at its update: the rights to merge it holds count once you open Space Settings, or in ten minutes at most."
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
        try? keepRights(rights.following(defaults, ofSpace: spaceID, at: sideEffects.wallNow()))
    }

    /// The record, read or written again while it, or a space's file it is to trust, couldn't be. `mayAsk`: the user is
    /// there to answer macOS.
    func rightsRecord(mayAsk: Bool = true) throws -> GivenRights {
        guard !isReadingRights, mayAsk || givenRights != nil else { throw GivenRights.NoAnswerYet() }
        rightsReadAt = Date()
        let now = sideEffects.wallNow()
        guard let known = givenRights else {
            let rights = try rightsStore.take(at: now)
            (givenRights, storedRights) = (rights, rights)
            return rights
        }
        let files = known.unread.isEmpty ? nil : try? SpaceDefaultsStore.all()
        let rights = files.map { known.keeping($0, at: now) } ?? known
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

    // MARK: The end of a right

    /// Those over leave their space's file, and what shows them follows. No merge rests on it: each reads the end again
    /// (`counted`).
    func endRights() {
        for space in profiles.map(\.id) {
            let over = SpaceDefaultsStore.defaults(forSpace: space).mergeRights.intersection(endedRights(inSpace: space).keys)
            guard !over.isEmpty else { continue }
            changeSpaceDefaults(spaceID: space) { defaults in over.forEach { defaults[keyPath: $0.key] = nil } }
        }
        waitForRightsEnd()
        refreshSpaceSettingsLead()
        updateSidebar()
    }

    func waitForRightsEnd() {
        guard let end = givenRights?.firstEnd(after: sideEffects.wallNow()), end != rightsEnd else { return }
        rightsEnd = end
        sideEffects.atWallTime(end) { [weak self] in
            guard let self, rightsEnd == end else { return }
            rightsEnd = nil
            endRights()
        }
    }
}
