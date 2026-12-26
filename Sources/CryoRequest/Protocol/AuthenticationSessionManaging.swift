import Foundation

/// 应用认证状态。
public enum CryoAuthenticationState: String, Sendable {
    /// 当前持有有效登录会话。
    case authenticated

    /// 已开始处理退出，后续并发登录失效事件不应再次执行退出操作。
    case loggingOut

    /// 当前没有有效登录会话。
    case unauthenticated
}

/// 请求发出时的认证会话快照。
public struct CryoAuthenticationSnapshot: Sendable {
    /// 请求发出时的认证状态。
    public let state: CryoAuthenticationState

    /// 当前认证会话的唯一 revision。
    ///
    /// revision 只用于相等性比较，不表示大小或先后顺序。登录、退出或切换账号后会生成新的 UUID。
    public let revision: UUID

    /// 创建认证会话快照。
    /// - Parameters:
    ///   - state: 当前认证状态。
    ///   - revision: 当前认证会话唯一 revision。
    public init(state: CryoAuthenticationState, revision: UUID) {
        self.state = state
        self.revision = revision
    }
}

/// 认证会话状态管理协议。
///
/// 用户可实现该协议接入自己的账号系统与持久化方案；框架默认实现只维护运行期状态，
/// 不强制使用 Keychain、UserDefaults 或数据库。
public protocol CryoAuthenticationSessionManaging: Sendable {
    /// 获取当前认证状态与 revision 快照。
    func snapshot() async -> CryoAuthenticationSnapshot

    /// 当前请求 revision 仍属于现有登录会话时，原子切换到退出中。
    /// - Parameter expectedRevision: 请求发出时记录的会话 revision；为 `nil` 时只检查登录状态。
    /// - Returns: 当前调用是否获得执行退出操作的权限。
    func beginLogoutIfCurrent(expectedRevision: UUID?) async -> Bool

    /// 登录成功后切换到已登录状态，并生成新的会话 revision。
    func markAuthenticated() async

    /// 退出完成后切换到未登录状态，并生成新的会话 revision。
    func markLoggedOut() async
}

public extension CryoAuthenticationSessionManaging {
    /// 当前失败仍属于现有登录会话时，原子切换到退出中。
    ///
    /// 这是 ``beginLogoutIfCurrent(expectedRevision:)`` 的便捷封装，会自动使用
    /// ``CryoFailure/authenticationRevision``，适合在 `handleFailure` 中直接调用。
    /// - Parameter failure: 当前请求产生的统一失败信息。
    /// - Returns: 当前调用是否获得执行退出操作的权限。
    func beginLogoutIfCurrent(for failure: CryoFailure) async -> Bool {
        await beginLogoutIfCurrent(expectedRevision: failure.authenticationRevision)
    }
}

/// 线程安全的默认认证会话状态管理器。
///
/// 该实现通过 Actor 保证 revision 比较和状态切换为原子操作。Token 的持久化仍由用户自己的
/// `CryoTokenManaging` 或账号系统负责。
public actor CryoDefaultAuthenticationSessionManager: CryoAuthenticationSessionManaging {
    /// 当前认证状态。
    public private(set) var state: CryoAuthenticationState

    /// 当前认证会话的唯一 revision。
    public private(set) var revision: UUID

    /// 创建默认认证会话状态管理器。
    /// - Parameters:
    ///   - initialState: App 启动时根据持久化 Token 或账号状态恢复的初始状态。
    ///   - initialRevision: 初始会话 revision，默认自动生成 UUID。
    public init(
        initialState: CryoAuthenticationState = .unauthenticated,
        initialRevision: UUID = UUID()
    ) {
        self.state = initialState
        self.revision = initialRevision
    }

    /// 根据当前是否已登录创建默认认证会话状态管理器。
    ///
    /// 适合 App 启动时可以同步判断本地是否存在 Token 或账号信息的场景。
    /// - Parameters:
    ///   - isAuthenticated: 当前是否已登录。
    ///   - initialRevision: 初始会话 revision，默认自动生成 UUID。
    public init(
        isAuthenticated: Bool,
        initialRevision: UUID = UUID()
    ) {
        self.state = isAuthenticated ? .authenticated : .unauthenticated
        self.revision = initialRevision
    }

    /// 根据 Token 管理器中的持久化结果恢复默认认证状态管理器。
    /// - Parameter tokenManager: 用户配置的 Token 管理器。
    /// - Returns: 有 Token 时初始为已登录，否则初始为未登录的状态管理器。
    public static func restore(
        using tokenManager: CryoTokenManaging
    ) async -> CryoDefaultAuthenticationSessionManager {
        let token = await tokenManager.getToken()
        return CryoDefaultAuthenticationSessionManager(
            initialState: token == nil ? .unauthenticated : .authenticated
        )
    }

    /// 获取当前认证状态与 revision 快照。
    public func snapshot() -> CryoAuthenticationSnapshot {
        CryoAuthenticationSnapshot(state: state, revision: revision)
    }

    /// 当前 revision 匹配且处于已登录状态时，原子切换到退出中。
    public func beginLogoutIfCurrent(expectedRevision: UUID?) -> Bool {
        if let expectedRevision, expectedRevision != revision {
            return false
        }
        guard state == .authenticated else {
            return false
        }
        state = .loggingOut
        return true
    }

    /// 登录成功后切换到已登录状态，并生成新的会话 revision。
    public func markAuthenticated() {
        revision = UUID()
        state = .authenticated
    }

    /// 退出完成后切换到未登录状态，并生成新的会话 revision。
    public func markLoggedOut() {
        revision = UUID()
        state = .unauthenticated
    }
}

/// 为请求保存认证 revision 的内部线程安全上下文。
final class RequestAuthenticationContext: @unchecked Sendable {
    private let lock = NSLock()
    private var refreshed = false
    var didRefresh: Bool { lock.withLock { refreshed } }
    func markRefreshed() { lock.withLock { refreshed = true } }
    private var storedRevision: UUID?
    private var finalHTTPFailure: (failure: CryoFailure, consumed: Bool)?

    /// 记录最终 HTTP 结果，供同一请求的多个响应订阅者复用失效处理决定。
    func record(_ failure: CryoFailure, consumed: Bool) {
        lock.lock()
        defer { lock.unlock() }
        finalHTTPFailure = (failure, consumed)
    }

    /// 只复用已完成重试决策的 HTTP 失败，不替换其他错误或取消结果。
    func recordedHTTPFailure(status: Int?) -> (failure: CryoFailure, consumed: Bool)? {
        guard let status else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard finalHTTPFailure?.failure.statusCode == status else { return nil }
        return finalHTTPFailure
    }

    /// 请求首次适配时记录认证 revision；重试不会覆盖初始 revision。
    func captureIfNeeded(_ revision: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard storedRevision == nil else { return }
        storedRevision = revision
    }

    /// 返回请求首次适配时记录的认证 revision。
    var revision: UUID? {
        lock.lock()
        defer { lock.unlock() }
        return storedRevision
    }
}

/// 为拦截器提供可选认证会话状态管理器。
public protocol CryoAuthenticationSessionProviding: Sendable {
    /// 当前拦截器使用的认证会话状态管理器。
    var authenticationSession: CryoAuthenticationSessionManaging? { get }
}
