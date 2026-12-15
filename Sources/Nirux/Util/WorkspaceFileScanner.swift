import Foundation

/// Lists files under a directory for the editor's file picker. Skips heavy /
/// generated directories (node_modules, .build, .git, …) so the scan stays
/// fast even on chunky monorepos.
enum WorkspaceFileScanner {
    struct Files: Sendable {
        private let paths: [String]
        private let lowercased: [String]

        init(_ paths: [String]) {
            self.paths = paths
            lowercased = paths.map { $0.lowercased() }
        }

        func matching(_ query: String) -> [String] {
            guard !query.isEmpty else { return paths }
            let search = FoldedSearch([query.lowercased()])
            return paths.indices.compactMap { search.matches(lowercased[$0]) ? paths[$0] : nil }
        }
    }


    /// Directory names to never descend into.
    static let skipDirs: Set<String> = [
        ".git", ".build", ".swiftpm", ".next", ".nuxt", ".turbo",
        "node_modules", "build", "dist", "target", "out", "bin", "obj",
        "Pods", "DerivedData", "vendor", ".venv", "venv", "__pycache__",
        ".idea", ".vscode", ".gradle", "coverage", ".cache", ".parcel-cache"
    ]

    /// Filenames to skip outright.
    static let skipFiles: Set<String> = [
        ".DS_Store"
    ]

    /// Hard caps to keep the picker snappy on huge trees.
    static let maxFiles = 5000
    static let maxDepth = 8

    /// Returns relative paths (POSIX-style) under `cwd`, at most `maxFiles`,
    /// in Finder's order.
    static func scan(cwd: String, locale: Locale = .current) -> [String] {
        var results: [String] = []
        results.reserveCapacity(512)
        let cleanRoot = cwd.hasSuffix("/") && cwd.count > 1 ? String(cwd.dropLast()) : cwd
        scanRecursive(absDir: cleanRoot, relativePrefix: "", depth: 0, results: &results)
        return sorted(results, locale: locale)
    }

    private static func scanRecursive(
        absDir: String,
        relativePrefix: String,
        depth: Int,
        results: inout [String]
    ) {
        guard depth <= maxDepth, results.count < maxFiles else { return }
        DirectoryEntries.forEach(in: absDir) { entry, type in
            if skipFiles.contains(entry) { return true }
            let isDir: Bool
            if type == UInt8(DT_DIR) {
                isDir = true
            } else if type == UInt8(DT_REG) {
                isDir = false
            } else {
                var info = stat()
                guard stat(absDir + "/" + entry, &info) == 0 else { return true }
                isDir = (info.st_mode & S_IFMT) == S_IFDIR
            }
            if isDir {
                if entry.hasPrefix(".") || skipDirs.contains(entry) { return true }
                scanRecursive(absDir: absDir + "/" + entry, relativePrefix: relativePrefix + entry + "/", depth: depth + 1, results: &results)
            } else {
                results.append(relativePrefix + entry)
            }
            return results.count < maxFiles
        }
    }

    /// Languages whose order of printable ASCII names (`printableASCIIOrder`)
    /// was checked against Foundation's (FuzzyMatchTests).
    static let byteOrderLanguages: Set<String> = [
        "en", "fr", "de", "es", "it", "pt", "nl", "sv", "fi", "pl", "ru", "uk", "el", "ja", "zh", "ko"
    ]

    /// Finder's order (`localizedStandardCompare`'s) for `locale`. In a
    /// language checked against Foundation, printable ASCII names compare
    /// byte by byte; any other name, language, variant (POSIX orders by code
    /// point) or chosen collation sorts through Foundation.
    static func sorted(_ paths: [String], locale: Locale) -> [String] {
        let byBytes = locale.collation == .standard && locale.variant == nil
            && locale.language.languageCode.map { byteOrderLanguages.contains($0.identifier) } == true
        return paths.sorted { lhs, rhs in
            let order = (byBytes ? printableASCIIOrder(lhs, rhs) : nil) ?? finderOrder(lhs, rhs, locale: locale)
            return order == .orderedAscending
        }
    }

    /// `localizedStandardCompare` in any locale.
    static func finderOrder(_ lhs: String, _ rhs: String, locale: Locale) -> ComparisonResult {
        lhs.compare(rhs, options: [.caseInsensitive, .numeric, .widthInsensitive, .forcedOrdering], locale: locale)
    }

    /// Finder's order of two printable ASCII names: digits as numbers,
    /// letters in either case, a case or a leading zero deciding last. Nil
    /// for any other byte (a control character, which Finder ignores, or
    /// one beyond ASCII) and for a run of more than 18 digits.
    static func printableASCIIOrder(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        var a = lhs
        var b = rhs
        return a.withUTF8 { ab in
            b.withUTF8 { bb in
                let isPrintable = { (byte: UInt8) in byte >= 0x20 && byte < 0x7F }
                guard ab.allSatisfy(isPrintable), bb.allSatisfy(isPrintable) else { return nil }
                let ac = ab.count
                let bc = bb.count
                var i = 0
                var j = 0
                var firstCaseDiff: ComparisonResult?
                while i < ac && j < bc {
                    let ca = ab[i]
                    let cb = bb[j]
                    let da = ca >= 0x30 && ca <= 0x39
                    let db = cb >= 0x30 && cb <= 0x39
                    if da && db {
                        let aStart = i
                        let bStart = j
                        while i < ac && ab[i] == 0x30 { i += 1 }
                        while j < bc && bb[j] == 0x30 { j += 1 }
                        let aSig = i
                        let bSig = j
                        while i < ac && ab[i] >= 0x30 && ab[i] <= 0x39 { i += 1 }
                        while j < bc && bb[j] >= 0x30 && bb[j] <= 0x39 { j += 1 }
                        // Beyond 18 digits Foundation's number no longer holds the run.
                        guard i - aStart <= 18, j - bStart <= 18 else { return nil }
                        let aLen = i - aSig
                        let bLen = j - bSig
                        if aLen != bLen { return aLen < bLen ? .orderedAscending : .orderedDescending }
                        for k in 0..<aLen {
                            let x = ab[aSig + k]
                            let y = bb[bSig + k]
                            if x != y { return x < y ? .orderedAscending : .orderedDescending }
                        }
                        if firstCaseDiff == nil && (i - aStart) != (j - bStart) {
                            firstCaseDiff = (i - aStart) < (j - bStart) ? .orderedAscending : .orderedDescending
                        }
                        continue
                    }
                    let la = (ca >= 0x41 && ca <= 0x5A) ? (ca | 0x20) : ca
                    let lb = (cb >= 0x41 && cb <= 0x5A) ? (cb | 0x20) : cb
                    if la != lb {
                        let ra = asciiRank(la)
                        let rb = asciiRank(lb)
                        if ra != rb { return ra < rb ? .orderedAscending : .orderedDescending }
                        return la < lb ? .orderedAscending : .orderedDescending
                    }
                    if firstCaseDiff == nil && ca != cb {
                        firstCaseDiff = ca < cb ? .orderedDescending : .orderedAscending
                    }
                    i += 1
                    j += 1
                }
                if i != ac || j != bc { return i == ac ? .orderedAscending : .orderedDescending }
                return firstCaseDiff ?? .orderedSame
            }
        }
    }

    /// Where localizedStandardCompare puts ASCII punctuation, in order;
    /// digits come after, letters last.
    private static let punctuationOrder = Array(#" _-,;:!?.'"()[]{}@*/\&#%`^+<=>|~$"#.utf8)

    @inline(__always)
    private static func asciiRank(_ lower: UInt8) -> Int {
        if lower >= 0x61 && lower <= 0x7A { return 300 + Int(lower) }
        if lower >= 0x30 && lower <= 0x39 { return 200 + Int(lower) }
        return punctuationOrder.firstIndex(of: lower) ?? Int(lower)
    }
}
