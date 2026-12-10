import Foundation
import Security

enum ProxyCredentialStore {
    private static func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.claudesandbox.managed-proxy",
         kSecAttrAccount as String: id.uuidString]
    }

    static func load(_ id: UUID) throws -> ManagedProxyProfile {
        var request = query(id)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound {
            throw WorkspaceError("钥匙串里没有这项代理配置，请重新配置代理。")
        }
        try check(status)
        guard let data = result as? Data,
              let profile = try? JSONDecoder().decode(ManagedProxyProfile.self, from: data) else {
            throw WorkspaceError("钥匙串中的代理配置无法读取，请重新配置代理。")
        }
        return profile
    }

    static func save(_ profile: ManagedProxyProfile, for id: UUID) throws {
        let data = try JSONEncoder().encode(profile)
        var item = query(id)
        item[kSecAttrLabel as String] = "Gank 工作台代理"
        item[kSecValueData as String] = data
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            try check(SecItemUpdate(query(id) as CFDictionary, [kSecValueData as String: data] as CFDictionary))
        } else {
            try check(status)
        }
    }

    static func remove(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? String(status)
        throw WorkspaceError("无法访问 Mac 钥匙串（\(detail)）。")
    }
}
