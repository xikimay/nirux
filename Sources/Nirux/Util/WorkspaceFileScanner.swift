import Foundation

/// Lists files under a directory for the editor's file picker. Skips heavy /
/// generated directories (node_modules, .build, .git, …) so the scan stays
/// fast even on chunky monorepos.
enum WorkspaceFileScanner {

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

    /// Returns relative paths (POSIX-style) under `cwd`, sorted by name.
    static func scan(cwd: String) -> [String] {
        var results: [String] = []
        results.reserveCapacity(512)
        let cleanRoot = cwd.hasSuffix("/") && cwd.count > 1 ? String(cwd.dropLast()) : cwd
        scanRecursive(absDir: cleanRoot, relativePrefix: "", depth: 0, results: &results)
        results.sort(by: comparePaths)
        return results
    }

    private static func scanRecursive(
        absDir: String,
        relativePrefix: String,
        depth: Int,
        results: inout [String]
    ) {
        guard depth <= maxDepth, results.count < maxFiles else { return }
        guard let dir = opendir(absDir) else { return }
        defer { closedir(dir) }

        while let raw = readdir(dir) {
            let d = raw.pointee
            let len = Int(d.d_namlen)
            guard len > 0 else { continue }
            let dType = d.d_type
            let entryOpt: (name: String, isDot: Bool)? = withUnsafePointer(to: d.d_name) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: len) { bytes in
                    let first = bytes[0]
                    if first == 0x2E {
                        if len == 1 || (len == 2 && bytes[1] == 0x2E) { return nil }
                        if dType == UInt8(DT_DIR) { return nil }
                    }
                    let name = String(decoding: UnsafeBufferPointer(start: bytes, count: len), as: UTF8.self)
                    return (name, first == 0x2E)
                }
            }
            guard let (entry, isDot) = entryOpt else { continue }
            if skipFiles.contains(entry) { continue }

            let isDir: Bool
            if dType == UInt8(DT_DIR) {
                isDir = true
            } else if dType == UInt8(DT_REG) {
                isDir = false
            } else {
                var info = stat()
                let absPath = absDir + "/" + entry
                guard stat(absPath, &info) == 0 else { continue }
                isDir = (info.st_mode & S_IFMT) == S_IFDIR
            }

            if isDir {
                if isDot || skipDirs.contains(entry) { continue }
                let absSub = absDir + "/" + entry
                let relSub = relativePrefix.isEmpty ? entry + "/" : relativePrefix + entry + "/"
                scanRecursive(absDir: absSub, relativePrefix: relSub, depth: depth + 1, results: &results)
                if results.count >= maxFiles { return }
            } else {
                results.append(relativePrefix.isEmpty ? entry : relativePrefix + entry)
                if results.count >= maxFiles { return }
            }
        }
    }

    /// Natural case-insensitive ASCII comparison matching Finder/localizedStandardCompare
    /// for printable ASCII paths; falls back to localizedStandardCompare for any other byte
    /// (a control character, which it ignores, or one beyond ASCII).
    private static func comparePaths(_ lhs: String, _ rhs: String) -> Bool {
        var a = lhs
        var b = rhs
        let asciiOrder: ComparisonResult? = a.withUTF8 { ab in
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
        if let asciiOrder { return asciiOrder == .orderedAscending }
        return lhs.localizedStandardCompare(rhs) == .orderedAscending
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
