import CryptoKit
import Foundation
import Security

// The login Keychain remains the source of truth. Keep a device-bound envelope
// outside SQLite so neither a database copy nor a portable backup carries it.
struct LocalVaultUnlock {
    let url: URL

    static var current: Self {
        let folder: URL
        if ProcessInfo.processInfo.environment["HAPPY_LAUNCHER_DATA_DIR"] != nil {
            folder = AppPaths.dataDirectory
        } else {
            folder = URL.applicationSupportDirectory.appending(path: "com.happyelements.HappyLauncher")
        }
        return Self(url: folder.appending(path: ".local-unlock-v1"))
    }

    private struct Envelope: Codable {
        let deviceKey: Data
        let publicKey: Data
        let sealedMaster: Data

        func open(account: String) throws -> SymmetricKey {
            let device = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: deviceKey)
            let peer = try P256.KeyAgreement.PublicKey(x963Representation: publicKey)
            let wrapping = try LocalVaultUnlock.wrappingKey(device, peer, account)
            var bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: sealedMaster), using: wrapping)
            defer { bytes.resetBytes(in: bytes.indices) }
            guard bytes.count == 32 else { throw CryptoKitError.incorrectKeySize }
            return SymmetricKey(data: bytes)
        }
    }

    private static func wrappingKey(_ device: SecureEnclave.P256.KeyAgreement.PrivateKey,
                                    _ peer: P256.KeyAgreement.PublicKey, _ account: String) throws -> SymmetricKey {
        let secret = try device.sharedSecretFromKeyAgreement(with: peer)
        return secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(account.utf8),
            sharedInfo: Data("HappyLauncher.local-unlock.v1".utf8), outputByteCount: 32)
    }

    func load(account: String) -> SymmetricKey? {
        guard SecureEnclave.isAvailable,
              let data = try? Data(contentsOf: url),
              let envelope = try? PropertyListDecoder().decode(Envelope.self, from: data) else { return nil }
        return try? envelope.open(account: account)
    }

    // Optional optimization. Never change the Keychain entry or block an
    // otherwise valid launch if this Mac can't create a hardware-backed key.
    func save(_ master: SymmetricKey, account: String) throws {
        guard SecureEnclave.isAvailable,
              let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                          .privateKeyUsage, nil) else { return }
        let device = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
        let peer = P256.KeyAgreement.PrivateKey().publicKey
        let wrapping = try Self.wrappingKey(device, peer, account)
        var bytes = master.withUnsafeBytes { Data($0) }
        defer { bytes.resetBytes(in: bytes.indices) }
        guard let box = try AES.GCM.seal(bytes, using: wrapping).combined else { throw CryptoKitError.authenticationFailure }
        let envelope = Envelope(deviceKey: device.dataRepresentation, publicKey: peer.x963Representation, sealedMaster: box)
        guard try envelope.open(account: account) == master else { throw CryptoKitError.authenticationFailure }
        try PrivateFile.write(PropertyListEncoder().encode(envelope), to: url)
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try file.setResourceValues(values)
    }
}
