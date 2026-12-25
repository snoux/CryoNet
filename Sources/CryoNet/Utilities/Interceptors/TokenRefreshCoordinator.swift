import Foundation

/// 每个 Token 存储、每次登录只允许一个在途刷新。等待者取消不影响其他请求。
actor TokenRefreshCoordinator {
    /// 刷新接口自身返回 401 时不可等待自己。
    @TaskLocal static var isRefreshing = false
    static let shared = TokenRefreshCoordinator()

    private struct Key: Hashable {
        let storage: ObjectIdentifier
        let revision: UUID?
    }
    private var flights: [Key: Task<Bool, Never>] = [:]

    /// 仅在当前请求所属会话仍有效时复用或刷新凭证。
    func refresh(_ manager: TokenManagerProtocol, authorization: String?,
                 session: AuthenticationSessionManaging?, revision: UUID?) async -> Bool {
        guard await Self.isCurrent(session, revision), !Task.isCancelled else { return false }
        // 值类型可显式提供共享存储。没有标识时不合并，避免误用其他账号凭证。
        let storage = manager.refreshIdentity ?? NSObject()
        let key = Key(storage: ObjectIdentifier(storage), revision: revision)
        let success: Bool
        if let existing = flights[key] {
            success = await existing.value
        } else {
            let task = Task {
                // 迟到的 401 可能对应已经被其他请求替换的 Bearer。
                if let authorization, authorization.hasPrefix("Bearer "),
                   let token = await manager.getToken(), !token.isEmpty,
                   authorization != "Bearer " + token {
                    return true
                }
                guard await Self.isCurrent(session, revision) else { return false }
                if #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *),
                   let unified = manager as? CryoSession, let revision {
                    return await unified.refreshToken(for: revision) != nil
                }
                return await Self.$isRefreshing.withValue(true) {
                    await manager.refreshToken()?.isEmpty == false
                }
            }
            flights[key] = task
            success = await task.value
            flights[key] = nil
        }
        withExtendedLifetime(storage) {}
        guard success, !Task.isCancelled else { return false }
        return await Self.isCurrent(session, revision)
    }

    private static func isCurrent(_ session: AuthenticationSessionManaging?, _ revision: UUID?) async -> Bool {
        guard let session else { return true }
        let current = await session.snapshot()
        return current.state == .authenticated && current.revision == revision
    }
}
