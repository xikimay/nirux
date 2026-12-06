import Foundation

/// A folder's entries as readdir gives them.
enum DirectoryEntries {
    /// Each entry's name and `d_type`, "." and ".." left out, until `visit`
    /// returns false. Nothing when the folder can't be opened.
    static func forEach(in path: String, _ visit: (_ name: String, _ type: UInt8) -> Bool) {
        guard let folder = opendir(path) else { return }
        defer { closedir(folder) }
        while let entry = readdir(folder) {
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: UnsafeRawBufferPointer(rebasing: $0.prefix(length)), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            if !visit(name, entry.pointee.d_type) { return }
        }
    }
}
