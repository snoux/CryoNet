import Foundation
import SwiftyJSON

// MARK: - Token 管理协议与默认实现

/// `TokenManagerProtocol` 定义访问和管理 Token 的接口，支持异步获取、设置和刷新。
///
/// 可自定义实现以适配不同的 Token 存储、刷新逻辑（如 OAuth、JWT、API Key 等）。
///
/// ### 使用示例
/// ```swift
/// class MyTokenManager: TokenManagerProtocol {
///     func getToken() async -> String? { ... }
///     func setToken(_ newToken: String) async { ... }
///     func clearToken() async { ... }
///     func refreshToken() async -> String? { ... }
/// }
/// ```
public protocol TokenManagerProtocol: Sendable {
    /// 并发刷新按此对象的身份合并。引用类型默认使用自身，值类型可返回共享凭证存储。
    var refreshIdentity: AnyObject? { get }
    /// 获取当前 Token
    func getToken() async -> String?
    /// 设置新的 Token
    func setToken(_ newToken: String) async
    /// 清除当前 Token 及其持久化副本，完成后 getToken() 应返回 nil。
    func clearToken() async
    /// 刷新 Token（如支持则返回新 token）
    func refreshToken() async -> String?
}

public extension TokenManagerProtocol {
    var refreshIdentity: AnyObject? {
        type(of: self) is AnyObject.Type ? self as AnyObject : nil
    }
}

/// 线程安全的 token 存储 Actor，封装单实例 Token。
actor TokenStorageActor {
    private var token: String?

    /// 创建 Token 存储。
    /// - Parameter token: 初始 Token。
    init(token: String? = nil) {
        self.token = token
    }
    
    /// 获取 token
    func get() -> String? {
        token
    }
    
    /// 设置 token
    func set(_ newToken: String?) {
        token = newToken
    }
}
