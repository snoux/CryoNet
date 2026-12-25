import Foundation
import Observation

/// 供 Swift、UIKit、SwiftUI 与网络层共享的可观察登录会话。每个账号环境保留一个实例。
///
/// 默认仅在内存中保存凭证。传入 ``KeychainTokenStore`` 后，初始化时尝试恢复一次。
/// 登录与退出先同步更新存储，再发布新状态。存储失败时保留上一次成功提交的会话。
/// - Important: 本地恢复只表示存在凭证，服务端仍可拒绝已过期的凭证。
@MainActor @Observable
public final class CryoSession: TokenManagerProtocol, AuthenticationSessionManaging {
    /// 进程内共享的内存会话。需要钥匙串、刷新策略或账号隔离时，请创建独立实例。
    /// 网络客户端仍需显式调用 ``CryoNetConfiguration/useSession(_:responseConfig:expiredBusinessCodes:handleFailure:)``。
    public static let shared = CryoSession()

    @ObservationIgnored private let observers = LoginObservers()

    /// 订阅已提交的登录状态。每个订阅独立，适合控制器或纯 Swift 对象。
    /// - Parameters:
    ///   - deliverCurrent: 默认在方法返回前同步发送当前状态。传 false 仅接收后续提交。
    ///   - handler: 主执行器回调。显式重新登录也会发送 true，凭证刷新不发送。请弱引用持有订阅的对象。
    /// - Returns: 需要由调用方持有的订阅，取消或释放后停止通知。
    public func observeLoginState(deliverCurrent: Bool = true,
                                  _ handler: @escaping @MainActor (Bool) -> Void) -> CryoSessionObservation {
        let observation = observers.add(handler)
        if deliverCurrent { handler(isLoggedIn) }
        return observation
    }

    /// 每次读取创建独立的登录状态流，先提供当前值，再提供已提交的变化。
    ///
    /// 最多缓存最新状态，慢消费者可能跳过中间变化。取消消费任务或释放会话时结束。
    /// 需要逐次处理登录或切换账号时请使用 ``observeLoginState(deliverCurrent:_:)``。
    public var loginStates: AsyncStream<Bool> { observers.stream(initial: isLoggedIn) }

    /// 会话输入校验错误，不包含凭据内容。
    public enum SessionError: Error {
        /// Token 为空或包含空白、换行、控制字符。
        case invalidToken
    }

    /// 在 SwiftUI 的 body 中读取此值即可观察登录状态。退出处理中返回 false。
    public var isLoggedIn: Bool { state == .authenticated }

    /// 最近一次读取、保存或删除失败的错误，下次成功访问存储后清空。
    public private(set) var storageError: Error?

    /// 本次登录的唯一标识。登录、账号切换和退出会更新，刷新同一会话的凭证时保持不变。
    public private(set) var revision = UUID()

    /// 每次提交登录或退出后在主线程通知宿主。切换账号也会发送 true。
    ///
    /// 设置闭包时不重播初始化结果，启动时应读取一次 ``isLoggedIn``。引用持有者时使用弱引用。
    @ObservationIgnored public var onLoginChange: (@MainActor (Bool) -> Void)?

    private var state: AuthenticationState = .unauthenticated
    @ObservationIgnored private var token: String?
    @ObservationIgnored private var pendingRefresh: Task<String?, Never>?
    @ObservationIgnored private var refreshID: UUID?
    /// 临时网络或写入错误不能视为服务端明确拒绝刷新。
    @ObservationIgnored fileprivate var refreshUnavailable = false
    private let store: (any SessionTokenStoring)?
    private let refresh: (@Sendable (String) async throws -> String?)?

    /// 创建会话，首次读取失败时保持未登录并记录 ``storageError``。
    /// - Parameters:
    ///   - store: 同步存储，默认 nil 表示仅存内存。请为不同环境使用不同的存储键。
    ///   - refresh: 接收当前 Token 并返回新值。返回 nil 表示凭证失效，临时失败请抛错以保留登录。
    ///     刷新接口应使用独立的未绑定会话的客户端。
    public init(store: (any SessionTokenStoring)? = nil,
                refresh: (@Sendable (String) async throws -> String?)? = nil) {
        self.store = store
        self.refresh = refresh
        try? restore()
    }

    /// 重新读取存储，例如在设备解锁后重试。未配置存储时不改变内存会话。
    /// - Throws: 存储读取错误或 ``SessionError/invalidToken``，原状态保持不变。
    public func restore() throws {
        guard let store else { return }
        do {
            let saved = try store.load()
            if let saved { try validate(saved) }
            storageError = nil
            if token != saved { commit(saved) }
        } catch {
            storageError = error
            throw error
        }
    }

    /// 登录或切换账号。即使 Token 相同，显式登录也会产生新版本。
    /// - Parameter token: 登录接口返回的原始凭证，无需添加 Bearer 前缀。
    /// - Throws: 无效凭证或持久化错误。
    public func login(token: String) throws {
        try save(token)
        commit(token)
    }

    /// 清除本地凭证并退出。重复调用不会重复通知宿主。
    /// - Throws: 持久化删除错误。删除失败时保留原登录状态，可稍后重试。
    public func logout() throws {
        do {
            try store?.delete()
            storageError = nil
            if token != nil { commit(nil) }
        } catch {
            storageError = error
            if token != nil { state = .authenticated }
            throw error
        }
    }

    /// 仅在失败属于当前登录时处理失效。可用于宿主自定义的业务错误。
    /// - Parameter expected: 失败请求首次适配时的 ``CryoFailure/authenticationRevision``。
    /// - Returns: 本次是否执行了退出。匿名、重复和过期的通知返回 false。
    /// - Throws: 无法删除持久凭证时抛出存储错误。
    @discardableResult
    public func invalidate(ifCurrent expected: UUID) throws -> Bool {
        guard isLoggedIn, expected == revision else { return false }
        try logout()
        return true
    }

    private func validate(_ value: String) throws {
        guard isValidSessionToken(value) else { throw SessionError.invalidToken }
    }

    private func save(_ value: String) throws {
        try validate(value)
        do {
            try store?.save(value)
            storageError = nil
        } catch {
            storageError = error
            throw error
        }
    }

    /// 新登录边界使旧刷新立即失去写入资格，即使刷新服务忽略取消也不会覆盖新账号。
    private func commit(_ value: String?) {
        pendingRefresh?.cancel()
        pendingRefresh = nil
        refreshID = nil
        refreshUnavailable = false
        token = value
        revision = UUID()
        state = value == nil ? .unauthenticated : .authenticated
        let committed = revision
        observers.publish(isLoggedIn) { revision == committed }
        if revision == committed { onLoginChange?(isLoggedIn) }
    }

    fileprivate var currentCredential: String? { isLoggedIn ? token : nil }

    /// 返回可供网络适配器使用的凭证，匿名和退出过程中返回 nil。
    public func getToken() async -> String? { currentCredential }

    /// 通过 Token 管理协议登录。需要处理错误时请使用 ``login(token:)``。
    /// - Parameter newToken: 不含 Bearer 前缀的原始 Token。
    public func setToken(_ newToken: String) async { try? login(token: newToken) }

    /// 通过 Token 管理协议退出。需要处理删除错误时请使用 ``logout()``。
    public func clearToken() async { try? logout() }

    /// 主动刷新当前凭证，与并发的同会话刷新共用一次操作。
    /// - Returns: 成功保存的新 Token。未配置刷新、刷新失败或会话已变化时返回 nil。
    public func refreshToken() async -> String? {
        await refreshToken(for: revision)
    }

    /// 在同一主线程隔离区校验请求版本并取得旧凭证，防止协调器等待期间切换账号。
    func refreshToken(for expected: UUID) async -> String? {
        guard let refresh, let current = token, isLoggedIn, revision == expected else { return nil }
        if let pendingRefresh {
            let result = await pendingRefresh.value
            return revision == expected && isLoggedIn ? result : nil
        }
        let id = UUID()
        refreshID = id
        let task = Task { @MainActor [weak self] () -> String? in
            guard !Task.isCancelled else { return nil }
            let result: String?
            do {
                result = try await TokenRefreshCoordinator.$isRefreshing.withValue(true) {
                    try await refresh(current)
                }
            } catch {
                if let self, self.refreshID == id { self.refreshUnavailable = true }
                return nil
            }
            guard let self, !Task.isCancelled, self.refreshID == id,
                  self.revision == expected, self.isLoggedIn, self.token == current else { return nil }
            self.refreshUnavailable = false
            guard let updated = result else { return nil }
            do {
                try self.save(updated)
            } catch {
                self.refreshUnavailable = true
                return nil
            }
            self.token = updated
            return updated
        }
        pendingRefresh = task
        let result = await task.value
        if refreshID == id {
            pendingRefresh = nil
            refreshID = nil
        }
        return revision == expected && isLoggedIn ? result : nil
    }

    /// 返回当前认证状态与请求版本，不包含凭证。
    public func snapshot() async -> AuthenticationSnapshot {
        AuthenticationSnapshot(state: state, revision: revision)
    }

    /// 为手动协调的退出流程取得一次执行权。
    /// - Parameter expectedRevision: 原请求的版本，nil 时只检查登录状态。
    /// - Returns: 当前调用是否成功进入退出中。
    public func beginLogoutIfCurrent(expectedRevision: UUID?) async -> Bool {
        guard isLoggedIn, expectedRevision == nil || expectedRevision == revision else { return false }
        state = .loggingOut
        return true
    }

    /// 只在仍持有凭证时恢复登录状态，首次登录应调用 ``login(token:)``。
    public func markAuthenticated() async {
        if let token, !isLoggedIn { commit(token) }
    }

    /// 完成此前取得的退出操作，忽略已经切换到新登录的迟到通知。
    public func markLoggedOut() async {
        if state == .loggingOut { try? logout() }
    }
}

/// 只为显式启用统一会话的请求处理最终 401，保留其他拦截器原有行为。
final class SessionInterceptor: DefaultInterceptor, @unchecked Sendable {
    @MainActor
    func expire(revision: UUID?, authorization: String?) {
        guard let session = authenticationSession as? CryoSession, let revision,
              !session.refreshUnavailable, let token = session.currentCredential,
              authorization == "Bearer " + token else { return }
        _ = try? session.invalidate(ifCurrent: revision)
    }
}

public extension CryoNetConfiguration {
    /// 将同一个实例用于 Token 注入、会话版本检查和最终认证失效处理。
    ///
    /// - Parameters:
    ///   - session: 宿主持有的登录会话，不影响 Alamofire 的网络会话。
    ///   - responseConfig: 业务响应格式。默认接受 HTTP 成功的 JSON 并保留原结构。
    ///   - expiredBusinessCodes: 额外表示登录失效的业务错误码，默认空集合。仅业务判定失败后生效。
    ///   - handleFailure: 原有全局失败回调，不保证运行在主线程。
    /// - Important: 此方法替换原 tokenManager 和 interceptor。最终 HTTP 401 才会触发自动退出，
    ///   普通业务失败和 HTTP 403 不会退出。业务错误码不会触发 HTTP 重试。
    mutating func useSession(_ session: CryoSession,
                             responseConfig: ResponseStructureConfig = DefaultResponseStructure(),
                             expiredBusinessCodes: Set<Int> = [],
                             handleFailure: (@Sendable (CryoFailure, URLRequest?) -> Void)? = nil) {
        tokenManager = session
        interceptor = SessionInterceptor(responseConfig: responseConfig, authenticationSession: session) { failure, request in
            if failure.kind == .business, let code = failure.businessCode, expiredBusinessCodes.contains(code),
               let revision = failure.authenticationRevision {
                let authorization = request?.value(forHTTPHeaderField: "Authorization")
                Task { @MainActor in
                    guard let token = session.currentCredential, authorization == "Bearer " + token else { return }
                    _ = try? session.invalidate(ifCurrent: revision)
                }
            }
            handleFailure?(failure, request)
        }
    }
}
