import Foundation
import Security

enum AddressVault {
    private static func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "LocalRecorder.SourceURL",
         kSecAttrAccount as String: id.uuidString]
    }

    static func read(_ id: UUID) -> URL? {
        var request = query(id)
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return nil }
        return URL(string: String(decoding: data, as: UTF8.self))
    }

    static func store(_ channel: Channel) throws {
        let request = query(channel.id)
        let fields: [String: Any] = [kSecValueData as String: Data(channel.url.absoluteString.utf8),
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(request as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(request.merging(fields) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw StreamIssue("无法保存授权地址，请检查签名权限") }
    }

    static func remove(_ id: UUID) {
        SecItemDelete(query(id) as CFDictionary)
    }
}
