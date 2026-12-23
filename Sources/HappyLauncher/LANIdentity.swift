import Foundation
import CryptoKit
import Security

struct LANIdentityMaterial: Codable, Sendable {
    let certificate: Data
    let privateKey: Data
    var fingerprint: String { SHA256.hash(data: certificate).map { String(format: "%02x", $0) }.joined() }

    func identity() throws -> SecIdentity {
        var failure: Unmanaged<CFError>?
        guard let certificate = SecCertificateCreateWithData(nil, certificate as CFData),
              let key = SecKeyCreateWithData(privateKey as CFData, [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary, &failure),
              let identity = SecIdentityCreate(nil, certificate, key) else {
            throw LANError.message("无法读取本机设备身份，请检查钥匙串。")
        }
        return identity
    }

    static func generate() async throws -> LANIdentityMaterial {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HappyLauncher-identity-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [
            ["req", "-x509", "-newkey", "rsa:2048", "-sha256", "-nodes", "-days", "3650", "-subj", "/CN=HappyLauncher-" + UUID().uuidString,
             "-keyout", "identity.pem", "-out", "certificate.der", "-outform", "DER"],
            ["rsa", "-in", "identity.pem", "-outform", "DER", "-out", "key.der"]
        ] {
            let result = try await ProcessRunner.run(executable: "/usr/bin/openssl", arguments: args, directory: directory.path)
            guard result.exitCode == 0, !result.cancelled else { throw LANError.message("无法创建本机 TLS 身份。") }
        }
        let value = LANIdentityMaterial(certificate: try Data(contentsOf: directory.appendingPathComponent("certificate.der")),
                                        privateKey: try Data(contentsOf: directory.appendingPathComponent("key.der")))
        _ = try value.identity()
        return value
    }
}

enum LANIdentityVault {
    static func loadOrCreate(account: String) async throws -> LANIdentityMaterial {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: "HappyLauncher.LAN.Identity.v1", kSecAttrAccount as String: account]
        var result: CFTypeRef?
        var lookup = query; lookup[kSecReturnData as String] = true
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data { return try JSONDecoder().decode(LANIdentityMaterial.self, from: data) }
        guard status == errSecItemNotFound else { throw LANError.message("钥匙串不可用（\(status)），未开启网络服务。") }
        let value = try await LANIdentityMaterial.generate()
        var addition = query
        addition[kSecValueData as String] = try JSONEncoder().encode(value)
        addition[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let saved = SecItemAdd(addition as CFDictionary, nil)
        guard saved == errSecSuccess else { throw LANError.message("保存设备身份失败（\(saved)），未开启网络服务。") }
        return value
    }
}

enum LANError: LocalizedError {
    case message(String), transient(String), cancelled, rejected
    var errorDescription: String? {
        switch self {
        case .message(let text), .transient(let text): text
        case .cancelled: "传输已取消；未完成的接收文件已清理。"
        case .rejected: "对方拒绝了本次请求。"
        }
    }
}
