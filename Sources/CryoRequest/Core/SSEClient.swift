import Alamofire
import Foundation

public extension CryoRequest {
    /// 创建前台 GET 订阅。调用 ``CryoSSEClient/connect(_:)`` 后才建立连接。
    ///
    /// - Parameters:
    ///   - path: 与 baseURL 直接拼接的路径，可带已编码查询参数。
    ///   - parameters: 未编码的查询字典。已有查询参数会保留。
    ///   - headers: 额外业务头，同名覆盖基础配置。Accept、Cache-Control 和游标由客户端管理。
    ///   - timeout: 等待网络数据的秒数，默认 60，非正值回退到全局超时。
    ///   - autoReconnect: 默认启用，关闭后仍允许一次 401 刷新。
    ///   - session: 覆盖当前配置的会话，默认复用 CryoRequest 的 Session。
    ///   - configuration: 退避、次数及缓冲上限，详见 ``CryoSSEConfiguration``。
    ///   - lastEventID: 本账号该订阅的初始游标，空值、含 CR、LF 或 NUL 时忽略。
    /// - Returns: 尚未启动的独立客户端，需要由调用方强引用。
    /// - Important: 退出登录或切换账号前应取消并销毁旧实例。
    ///
    /// ### 使用示例
    /// ```swift
    /// let client = net.sseClient(path: "/events")
    /// client.connect { update in
    ///     if case .event(let message) = update { print(message.data) }
    /// }
    /// ```
    @MainActor
    func sseClient(
        path: String,
        parameters: [String: Any]? = nil,
        headers: [HTTPHeader] = [],
        timeout: TimeInterval = 60,
        autoReconnect: Bool = true,
        session: Session? = nil,
        configuration: CryoSSEConfiguration = .init(),
        lastEventID: String? = nil
    ) -> CryoSSEClient {
        makeSSE(path: path, payload: .dictionary(parameters), headers: headers, timeout: timeout,
                autoReconnect: autoReconnect, session: session, configuration: configuration, lastEventID: lastEventID)
    }

    /// 创建前台 GET 订阅。调用 ``CryoSSEClient/connect(_:)`` 后才建立连接。
    ///
    /// - Parameters:
    ///   - path: 与 baseURL 直接拼接的路径，可带已编码查询参数。
    ///   - parameters: 顶层为对象的查询模型。编码失败通过 failed 事件报告。
    ///   - headers: 额外业务头，同名覆盖基础配置。Accept、Cache-Control 和游标由客户端管理。
    ///   - timeout: 等待网络数据的秒数，默认 60，非正值回退到全局超时。
    ///   - autoReconnect: 默认启用，关闭后仍允许一次 401 刷新。
    ///   - session: 覆盖当前配置的会话，默认复用 CryoRequest 的 Session。
    ///   - configuration: 退避、次数及缓冲上限，详见 ``CryoSSEConfiguration``。
    ///   - lastEventID: 本账号该订阅的初始游标，空值、含 CR、LF 或 NUL 时忽略。
    /// - Returns: 尚未启动的独立客户端，需要由调用方强引用。
    /// - Important: 退出登录或切换账号前应取消并销毁旧实例。
    ///
    /// ### 使用示例
    /// ```swift
    /// let client = net.sseClient(path: "/events")
    /// client.connect { update in
    ///     if case .event(let message) = update { print(message.data) }
    /// }
    /// ```
    @MainActor
    func sseClient<T: Encodable>(
        path: String,
        parameters: T,
        headers: [HTTPHeader] = [],
        timeout: TimeInterval = 60,
        autoReconnect: Bool = true,
        session: Session? = nil,
        configuration: CryoSSEConfiguration = .init(),
        lastEventID: String? = nil
    ) -> CryoSSEClient {
        makeSSE(path: path, payload: RequestParameters(parameters), headers: headers, timeout: timeout,
                autoReconnect: autoReconnect, session: session, configuration: configuration, lastEventID: lastEventID)
    }

    @MainActor
    private func makeSSE(path: String, payload: RequestParameters, headers: [HTTPHeader], timeout: TimeInterval,
                         autoReconnect: Bool, session: Session?, configuration: CryoSSEConfiguration,
                         lastEventID: String?) -> CryoSSEClient {
        let config = getConfiguration()
        let trusted = HTTPOrigin.matches(config.baseURL, config.baseURL + path)
        let endpoint = CryoEndpoint(path: path, method: .get, timeout: timeout.isFinite ? timeout : 0)
        let policy = RequestPolicy(endpoint, config: config, headers: headers)
        var merged = policy.headers
        merged.update(.accept(.eventStream))
        merged.update(.cacheControl(.noCache))
        merged.remove(name: "Last-Event-ID")
        let prepared = PreparedRequest(endpoint, config: config, headers: merged, parameters: payload)
        return CryoSSEClient(prepared: prepared,
                         autoReconnect: autoReconnect, session: session ?? config.session,
                         configuration: configuration, lastEventID: lastEventID, logging: config.logging,
                         interceptor: trusted ? policy.response : nil, tokens: policy.tokens, extra: policy.extra)
    }
}

/// 每个实例绑定一个账号的一条订阅。由调用方持有，并在切换账号时销毁。
@MainActor
public final class CryoSSEClient {
    /// 连接状态快照，所有变更均发生在主线程。
    public enum State: Equatable, Sendable {
        /// 尚未连接或已主动停止。
        case idle
        /// 准备请求或等待响应头。
        case connecting
        /// 已接受 HTTP 200 事件流。
        case connected
        /// 正在等待共享 Token 刷新。
        case refreshing
        /// 正在等待退避计时结束。
        case reconnecting
        /// 正常结束，可手动重新连接。
        case closed
        /// 已终止的错误，可手动重新连接。
        case failed
    }

    /// 订阅的有序主线程通知。终止后不会再发送该连接的事件。
    public enum Update: Sendable {
        /// 响应状态和 MIME 类型均通过校验。
        case connected
        /// 完整业务消息，注释心跳不会触发。
        case event(CryoSSEEvent)
        /// 等待秒数及原因。正常 EOF 时原因为 nil。
        case reconnecting(TimeInterval, CryoFailure?)
        /// 终止性错误或重连预算耗尽。不会触发普通请求的全局失败回调。
        case failed(CryoFailure)
        /// HTTP 204，或正常 EOF 后已禁用重连或次数耗尽。
        case closed
    }

    /// 每次重连复用相同的查询参数，凭证和游标在连接前更新。
    private let prepared: PreparedRequest
    /// 是否允许临时故障自动重连。
    private let autoReconnect: Bool
    /// 发起并持有底层请求的会话。
    private let session: Session
    /// 每次连接前执行的请求适配器。
    private let interceptor: CryoRequestIntercepting?
    /// 与普通请求共享的凭证存储。
    private let tokens: CryoTokenManaging
    private let extra: CryoRequestAdapter?
    /// 可选的登录会话管理器。
    private let authentication: CryoAuthenticationSessionManaging?
    /// 首次连接绑定的登录会话标识。
    private var revision: UUID?
    /// 用于过滤过期回调的当前请求。
    private var request: DataStreamRequest?
    /// 等待退避、刷新或请求适配的任务。
    private var pending: Task<Void, Never>?
    /// 当前订阅回调，终止时释放。
    private var handler: (@MainActor (Update) -> Void)?
    /// 当前订阅使用的重连策略和解析上限。
    private let configuration: CryoSSEConfiguration
    /// 在握手阶段记录请求日志，不记录事件内容。
    private let logging: CryoLogConfiguration
    /// 当前连续 401 是否已尝试刷新。
    private var refreshed = false
    /// 当前基础等待秒数，服务端 retry 字段按毫秒换算。
    private var baseDelay: TimeInterval
    /// 上次交付消息后已安排的重连次数。
    private var retries = 0
    /// 当前连接阶段，初始为 idle。
    public private(set) var state: State = .idle
    /// 最近完整事件块提交的游标。取消后保留，空 id 会清除。需要服务端按此位置补发。
    public private(set) var lastEventID: String?

    /// 保存工厂合并的请求配置，过滤不适合作为请求头的初始游标。
    /// - Parameters:
    ///   - prepared: 已编码的 GET 请求。
    ///   - autoReconnect: 是否自动恢复临时连接故障。
    ///   - session: 发送订阅请求的会话。
    ///   - configuration: 重连与缓冲策略。
    ///   - lastEventID: 可选的已确认游标。
    ///   - logging: 经过脱敏的请求日志配置。
    ///   - tokens: 当前账号的凭证管理器。
    ///   - extra: 每次建立连接前执行的附加适配器。
    fileprivate init(prepared: PreparedRequest,
                     autoReconnect: Bool, session: Session,
                     configuration: CryoSSEConfiguration, lastEventID: String?, logging: CryoLogConfiguration,
                     interceptor: CryoRequestIntercepting?, tokens: CryoTokenManaging, extra: CryoRequestAdapter?) {
        self.extra = extra
        self.configuration = configuration
        self.logging = logging
        self.baseDelay = configuration.initialDelay
        if let lastEventID, !lastEventID.isEmpty, !lastEventID.utf8.contains(where: { [0, 10, 13].contains($0) }) {
            self.lastEventID = lastEventID
        }
        self.prepared = prepared
        self.autoReconnect = autoReconnect
        self.session = session
        self.interceptor = interceptor
        self.tokens = tokens
        authentication = (interceptor as? CryoAuthenticationSessionProviding)?.authenticationSession
    }

    /// 释放客户端时停止等待任务与实际网络连接。
    deinit {
        pending?.cancel()
        request?.cancel()
    }

    /// 连接中、刷新中或等待重连时重复调用无效。所有回调都在主线程。
    /// - Parameter receive: 按接收顺序执行的通知闭包。引用持有者时请使用弱引用。
    public func connect(_ receive: @escaping @MainActor (Update) -> Void) {
        guard handler == nil else { return }
        logging.sse("正在连接 " + logging.safeURL(try? prepared.asURLRequest().url))
        handler = receive
        refreshed = false
        retries = 0
        start()
    }

    /// 静默取消当前请求和待执行任务，保留已分发的游标供下次 connect 使用。
    public func cancel() {
        handler = nil
        pending?.cancel()
        pending = nil
        request?.cancel()
        request = nil
        state = .idle
    }

    /// 安排下一次连接。等待期间不强持有客户端。
    /// - Parameters:
    ///   - delay: 等待秒数，默认立即执行。
    ///   - failure: 触发凭证刷新的 401，刷新失败时原样交付。
    ///   - authorization: 被拒绝的凭证，用于判断是否已被其他请求刷新。
    private func start(after delay: TimeInterval = 0, refreshing failure: CryoFailure? = nil, authorization: String? = nil) {
        state = delay > 0 ? .reconnecting : (failure == nil ? .connecting : .refreshing)
        pending = Task { [weak self, authentication, tokens, interceptor, extra, prepared] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            let snapshot = await authentication?.snapshot()
            guard !Task.isCancelled, self?.accepts(snapshot) == true else { return }
            if let failure {
                let success = await TokenRefreshCoordinator.shared.refresh(
                    tokens, authorization: authorization, session: authentication, revision: snapshot?.revision)
                let refreshedSnapshot = await authentication?.snapshot()
                guard !Task.isCancelled, self?.accepts(refreshedSnapshot) == true else { return }
                guard success else {
                    self?.finish(.failed(failure), authorization: authorization)
                    return
                }
            }
            self?.state = .connecting
            do {
                var input = try prepared.asURLRequest()
                input.cachePolicy = .reloadIgnoringLocalCacheData
                input.setValue(self?.lastEventID, forHTTPHeaderField: "Last-Event-ID")
                // 只复用请求适配，避免普通请求的 retrier 和 SSE 同时刷新或重试。
                var adapted = await interceptor?.interceptRequest(input, tokenManager: tokens) ?? input
                if let extra { adapted = try await extra.adapt(adapted) }
                let current = await authentication?.snapshot()
                guard !Task.isCancelled, self?.accepts(current) == true else { return }
                guard HTTPOrigin(adapted.url) == HTTPOrigin(input.url) else { throw URLError(.badURL) }
                self?.open(adapted)
            } catch {
                self?.finish(.failed(.wrapping(error, response: nil, responseData: nil)))
            }
        }
    }

    /// 检查登录会话是否匹配，旧会话静默停止。
    /// - Parameter snapshot: 可选会话快照。
    /// - Returns: 当前连接能否继续。
    private func accepts(_ snapshot: CryoAuthenticationSnapshot?) -> Bool {
        guard let snapshot else { return true }
        if snapshot.state == .loggingOut || (revision != nil && revision != snapshot.revision) {
            cancel()
            return false
        }
        revision = snapshot.revision
        return true
    }

    /// 建立一次流式请求，在独立串行队列解析，按顺序回主线程交付。
    /// - Parameter input: 经过请求拦截器适配的 GET 请求。
    private func open(_ input: URLRequest) {
        let decoder = SSEDecoder(SSEParser(lastID: lastEventID, configuration: configuration))
        let queue = DispatchQueue(label: "CryoRequest.SSE.decoder", qos: .userInitiated)
        let stream = session.streamRequest(input).redirect(using: OriginRedirect(upstream: session.redirectHandler))
        request = stream
        stream.onHTTPResponse(on: .main) { [weak self, weak stream] response, disposition in
            MainActor.assumeIsolated {
                guard let self, let stream, self.request === stream else {
                    disposition(.cancel)
                    return
                }
                if self.interceptor is SessionInterceptor, !(200..<300).contains(response.statusCode) {
                    disposition(.allow)
                    return
                }
                guard response.statusCode == 200, response.mimeType?.lowercased() == "text/event-stream" else {
                    self.request = nil
                    disposition(.cancel)
                    self.reject(response, authorization: input.value(forHTTPHeaderField: "Authorization"))
                    return
                }
                self.refreshed = false
                self.state = .connected
                disposition(.allow)
                self.logging.sse("连接成功 HTTP 200")
                self.handler?(.connected)
            }
        }.responseStream(on: queue) { [weak self, weak stream] chunk in
            guard let stream else { return }
            switch chunk.event {
            case .stream(.success(let bytes)):
                guard !stream.isCancelled else { return }
                if let status = stream.response?.statusCode, !(200..<300).contains(status) {
                    if decoder.collectError(bytes) { stream.cancel() }
                    return
                }
                let output = decoder.decode(bytes)
                guard !output.isEmpty else { return }
                DispatchQueue.main.async { [weak self] in self?.deliver(output, from: stream) }
            case .complete(let completion):
                let body = decoder.errorBody
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.request === stream else { return }
                    self.request = nil
                    if let response = completion.response, !(200..<300).contains(response.statusCode) {
                        self.reject(response, authorization: completion.request?.value(forHTTPHeaderField: "Authorization"),
                                    body: body.isEmpty ? nil : body)
                    } else {
                        self.ended(completion.error)
                    }
                }
            }
        }
        if !session.startRequestsImmediately { stream.resume() }
    }

    /// 逐条检查请求身份，允许在回调中取消，避免提前提交后续消息游标。
    /// - Parameters:
    ///   - output: 同一批数据的解析结果。
    ///   - stream: 产生结果的请求。
    private func deliver(_ output: [SSEParser.Output], from stream: DataStreamRequest) {
        for item in output {
            guard request === stream, !stream.isCancelled else { return }
            switch item {
            case .retry(let ms):
                baseDelay = min(configuration.maximumDelay, max(configuration.minimumDelay, Double(ms) / 1000))
            case .cursor(let id): lastEventID = id
            case .event(let event):
                retries = 0
                logging.sse("收到事件", event: event)
                handler?(.event(event))
            case .overflow:
                finish(.failed(CryoFailure(kind: .decoding, message: "SSE 行或事件超过字节上限")))
            }
        }
    }

    /// 处理拒绝的响应，区分永久失败、一次鉴权刷新以及临时错误。
    /// - Parameters:
    ///   - response: 服务端响应头。
    ///   - authorization: 本次请求的鉴权字段。
    ///   - body: 有界的 HTTP 错误正文，不作为事件解析。
    private func reject(_ response: HTTPURLResponse, authorization: String?, body: Data? = nil) {
        let code = response.statusCode
        if code == 204 { return finish(.closed) }
        let bound = interceptor as? SessionInterceptor
        let failure = bound?.httpFailure(status: code, data: body, revision: revision) ?? CryoFailure(
            kind: code == 401 ? .authenticationExpired : (code == 200 ? .decoding : .http),
            message: code == 200 ? "SSE 响应类型应为 text/event-stream" : "SSE HTTP \(code)",
            statusCode: code, authenticationRevision: revision)
        if code == 401, interceptor != nil, !refreshed {
            refreshed = true
            start(refreshing: failure, authorization: authorization)
        } else if bound?.matches(failure) == true {
            finish(.failed(failure), authorization: authorization)
        } else if [408, 429, 500, 502, 503, 504].contains(code) {
            reconnect(failure, retryAfter: CryoSSEConfiguration.retryAfter(response))
        } else {
            finish(.failed(failure), authorization: authorization)
        }
    }

    /// 处理传输完成，仅临时网络错误和普通 EOF 可恢复。
    /// - Parameter error: 底层错误，正常 EOF 时为 nil。
    private func ended(_ error: AFError?) {
        guard let error else { return reconnect(nil) }
        let code = (error.underlyingError as? URLError)?.code
        if error.isExplicitlyCancelledError || code == .cancelled { return cancel() }
        let failure = CryoFailure(kind: .network, message: error.localizedDescription,
                                  authenticationRevision: revision, underlyingError: error)
        switch code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet,
             .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            reconnect(failure)
        default: finish(.failed(failure))
        }
    }

    /// 根据连续失败次数计算指数退避，加上可选抖动，并遵循服务器等待下限。
    /// - Parameters:
    ///   - failure: 临时错误，正常 EOF 时为 nil。
    ///   - retryAfter: HTTP 响应要求的最短等待秒数。
    private func reconnect(_ failure: CryoFailure?, retryAfter: TimeInterval = 0) {
        guard autoReconnect, retries < (configuration.maximumRetries ?? Int.max) else {
            return finish(failure.map(Update.failed) ?? .closed)
        }
        let exponential = baseDelay * pow(2.0, Double(min(20, retries)))
        let jittered = exponential * (1 + Double.random(in: 0...configuration.jitter))
        let delay = max(retryAfter, min(configuration.maximumDelay, jittered))
        retries += 1
        start(after: delay)
        logging.sse("等待 \\(delay) 秒，第 \\(retries) 次重连", failure: failure)
        handler?(.reconnecting(delay, failure))
    }

    /// 清理当前订阅后发送唯一终止通知，允许回调内再次连接。
    /// - Parameters:
    ///   - update: 正常关闭或最终失败。
    ///   - authorization: 核对最终失败所对应的凭证。
    private func finish(_ update: Update, authorization: String? = nil) {
        let receive = handler
        cancel()
        if case .failed = update { state = .failed } else { state = .closed }
        if case .failed(let failure) = update,
           let bound = interceptor as? SessionInterceptor {
            bound.expire(failure, authorization: authorization)
        }
        if case .failed(let failure) = update {
            let expired = (interceptor as? SessionInterceptor)?.didInvalidate == true
            logging.sse(expired ? "登录失效，已退出登录" : "连接失败", failure: failure)
        }
        else { logging.sse("订阅结束") }
        receive?(update)
    }
}
