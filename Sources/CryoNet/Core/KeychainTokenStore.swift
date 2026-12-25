import Foundation
import Security

/// 拒绝无法安全放入 Bearer 请求头的空值及分隔符。
func isValidSessionToken(_ value: String) -> Bool {
    !value.isEmpty && value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
}

/// 可选的会话持久化后端。实现应在失败时抛错，保留上一次成功的值。
public protocol SessionTokenStoring: Sendable {
    /// 未保存凭据时返回 nil。
    func load() throws -> String?
    /// 原位保存新凭据。
    /// - Parameter token: 未添加 Bearer 前缀的 Token。
    func save(_ token: String) throws
    /// 幂等删除当前凭据。
    func delete() throws
}

/// 仅本机解锁时可访问，禁止 iCloud 同步。按服务和账号隔离会话。
public struct KeychainTokenStore: SessionTokenStoring {
    /// 钥匙串操作错误，不携带凭据内容。
    public enum StoreError: Error {
        /// Token 无效或已有条目无法解码。
        case invalidToken
        /// Security 框架返回的系统状态码。
        case keychain(OSStatus)
    }

    private let service: String
    private let account: String

    /// 使用已有 service 和 account 可直接接续原钥匙串条目。
    /// - Parameters:
    ///   - service: 业务与环境唯一的命名空间，建议使用 App 的 bundle ID 加环境名。
    ///   - account: 条目名称，默认 session-token。多个账号需要独立存储时请使用不同名称。
    public init(service: String, account: String = "session-token") {
        self.service = service
        self.account = account
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }

    /// 读取已保存的 token。没有条目时返回 nil。
    /// - Throws: 条目无法读取或内容无效时抛出 StoreError。
    public func load() throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw StoreError.keychain(status) }
        guard let data = result as? Data,
              let token = String(data: data, encoding: .utf8),
              isValidSessionToken(token) else {
            throw StoreError.invalidToken
        }
        return token
    }

    /// 原位替换已有 token，或创建仅在本机解锁时可读取的条目。
    /// - Parameter token: 待保存的原始 Token。
    /// - Throws: 无效凭证或系统写入错误。
    public func save(_ token: String) throws {
        guard isValidSessionToken(token) else { throw StoreError.invalidToken }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw StoreError.keychain(updateStatus) }

        let item = query.merging(attributes) { _, new in new }
        let addStatus = SecItemAdd(item as CFDictionary, nil)
        // 其他调用同时写入时，更新已存在的条目。
        let status = addStatus == errSecDuplicateItem
            ? SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            : addStatus
        guard status == errSecSuccess else { throw StoreError.keychain(status) }
    }

    /// 清除持久凭据；条目已经不存在时视作成功。
    /// - Throws: 系统拒绝删除时抛出 StoreError.keychain。
    public func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw StoreError.keychain(status)
        }
    }
}
