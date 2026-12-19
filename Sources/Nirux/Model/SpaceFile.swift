import Foundation
import NiruxCore

/// What one of a space's settings files (`board.json`, `defaults.json`) is
/// to this build.
enum SpaceFileStatus<Reason: Equatable & Sendable>: Equatable, Sendable {
    case missing
    case loaded
    /// Nothing this build can read: a save copies it aside first.
    case unreadable
    /// This build never writes it.
    case readOnly(Reason)
}

protocol SpaceFileReadOnlyReason: Equatable, Sendable {
    static var notARegularFile: Self { get }
    static var tooLarge: Self { get }
}

protocol SpaceFileSaveError: Error {
    associatedtype Reason: SpaceFileReadOnlyReason
    static var changedSinceLoaded: Self { get }
    static func readOnly(_ reason: Reason) -> Self
    static func couldNotSetAside(_ error: String) -> Self
    static func couldNotWrite(_ error: String) -> Self
}

struct SpaceFile {
    let url: URL
    let maxBytes: Int

    /// Writes what `encode` returns, after reading the file again: one that
    /// isn't `expected` any more or is read-only is left alone, and an
    /// unreadable one is first copied aside (`board.corrupt.….json`), or
    /// left alone when it can't be. Returns the bytes written and that copy.
    func replace<Failure: SpaceFileSaveError>(
        when isExpected: (Data?) -> Bool, status: (Data) -> SpaceFileStatus<Failure.Reason>, encode: () throws -> Data
    ) -> Result<(data: Data, copy: URL?), Failure> {
        let current = RegularFileRead.read(url, maxBytes: maxBytes)
        guard isExpected(current.contents) else { return .failure(.changedSinceLoaded) }
        var copy: URL?
        do {
            switch current {
            case .missing: break
            case .notARegularFile: return .failure(.readOnly(.notARegularFile))
            case .tooLarge: return .failure(.readOnly(.tooLarge))
            case .unreadableBytes: copy = try setAside(nil)
            case .data(let data):
                switch status(data) {
                case .missing, .loaded: break
                case .readOnly(let reason): return .failure(.readOnly(reason))
                case .unreadable: copy = try setAside(data)
                }
            }
        } catch {
            NiruxDebugLog.log("SpaceFile: could not set aside \(url.path): \(error)")
            return .failure(.couldNotSetAside(error.localizedDescription))
        }
        do {
            let data = try encode() + [0x0A]
            try PrivateFileWrite.write(data, to: url)
            return .success((data, copy))
        } catch {
            // The file is as it was: a retry mustn't leave another copy.
            if let copy { try? FileManager.default.removeItem(at: copy) }
            NiruxDebugLog.log("SpaceFile: could not save \(url.path): \(error)")
            return .failure(.couldNotWrite(error.localizedDescription))
        }
    }

    private func setAside(_ data: Data?) throws -> URL {
        let stamp = Int(Date().timeIntervalSince1970)
        let copy = url.deletingPathExtension()
            .appendingPathExtension("corrupt.\(stamp)-\(UUID().uuidString.prefix(8)).json")
        if let data {
            try PrivateFileWrite.write(data, to: copy)
        } else {
            try FileManager.default.copyItem(at: url, to: copy)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
        }
        return copy
    }
}
