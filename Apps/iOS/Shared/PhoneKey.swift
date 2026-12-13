import CryptoKit
import Foundation
import NiruxCore

/// The key this phone paired with. In the Secure Enclave on an iPhone, where
/// it never leaves; on the simulator, which has none, a plain key.
enum PhoneKey {
    static func make() throws -> (signer: any DeviceKey, data: Data) {
        #if targetEnvironment(simulator)
        let key = P256.Signing.PrivateKey()
        return (key, key.rawRepresentation)
        #else
        var refused: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, &refused) else {
            throw refused!.takeRetainedValue() as Error
        }
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
        return (key, key.dataRepresentation)
        #endif
    }

    /// The key `make` gave the data of: on an iPhone, only its Secure Enclave reads it.
    static func restore(_ data: Data) throws -> any DeviceKey {
        #if targetEnvironment(simulator)
        try P256.Signing.PrivateKey(rawRepresentation: data)
        #else
        try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data)
        #endif
    }
}
