import Alamofire
import Foundation

/// 源由协议、主机和有效端口共同确定。无可信基础地址时拒绝继承凭证。
struct HTTPOrigin: Equatable, Sendable {
    let scheme: String
    let host: String
    let port: Int

    init?(_ url: URL?) {
        guard let url, let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host?.lowercased(), !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        self.scheme = scheme
        self.host = host
        port = url.port ?? (scheme == "https" ? 443 : 80)
    }

    static func matches(_ base: String, _ target: String) -> Bool {
        guard let origin = HTTPOrigin(URL(string: base)) else { return false }
        return origin == HTTPOrigin(URL(string: target))
    }
}

/// 跨源不跟随，防止 307/308 重放凭证或请求体。同源仍尊重 Session 自定义重定向策略。
struct OriginRedirect: RedirectHandler {
    let upstream: RedirectHandler?

    func task(_ task: URLSessionTask, willBeRedirectedTo request: URLRequest, for response: HTTPURLResponse,
              completion: @escaping (URLRequest?) -> Void) {
        guard let origin = HTTPOrigin(response.url), origin == HTTPOrigin(request.url) else {
            completion(nil)
            return
        }
        guard let upstream else { completion(request); return }
        upstream.task(task, willBeRedirectedTo: request, for: response) { result in
            completion(HTTPOrigin(result?.url) == origin ? result : nil)
        }
    }
}

/// 请求适配和响应解析分开选择。匿名请求不会安装登录会话的重试器。
struct RequestPolicy {
    let headers: HTTPHeaders
    let response: CryoRequestIntercepting
    let adapter: InterceptorAdapter
    let context: RequestAuthenticationContext?
    let tokens: CryoTokenManaging
    let extra: CryoRequestAdapter?

    init(_ model: CryoEndpoint, config: CryoRequestConfiguration, headers explicit: [HTTPHeader]) {
        let url = model.fullURL(with: config.baseURL)
        let same = HTTPOrigin.matches(config.baseURL, url)
        let target = HTTPOrigin(URL(string: url))
        let independent = model.credentials
        let trusted = same || (!model.useBaseURL && independent != nil
            && independent !== config.authSession && independent !== (config.tokenManager as? CryoSession))
        let authenticated = trusted && target != nil && (model.shouldSendToken ?? config.sendToken)
        let selectedSession = independent ?? config.authSession
        tokens = authenticated ? (selectedSession ?? config.tokenManager) : CryoDefaultTokenManager()
        let additional = model.extraAdapter ?? (same ? config.requestAdapter : nil)
        extra = additional is CryoDisabledAdapter ? nil : additional
        var headers = HTTPHeaders()
        if same {
            for header in config.defaultHeaders { headers.update(header) }
        }
        if !authenticated || selectedSession != nil { headers.remove(name: "Authorization") }
        for header in explicit { headers.update(header) }
        self.headers = headers

        let handler = model.failures.inherits || model.failures.silent ? config.failureHandler : model.failures
        let quiet = model.failures.silent || handler.silent
        let rules = model.rules ?? config.responseConfig
        let bound: CryoDefaultInterceptor
        if authenticated, let selectedSession {
            bound = SessionInterceptor(session: selectedSession, responseConfig: rules,
                                       businessCodes: handler.codes, statusCodes: handler.statuses,
                                       onExpired: quiet ? nil : handler.expired,
                                       handleFailure: quiet ? nil : handler.ordinary)
        } else {
            bound = CryoDefaultInterceptor(responseConfig: rules, handleFailure: quiet ? nil : handler.ordinary)
        }
        response = bound
        let auth = bound.authenticationSession
        let context = auth == nil ? nil : RequestAuthenticationContext()
        self.context = context
        let adapter = InterceptorAdapter(interceptor: bound, tokenManager: tokens,
                                         authenticationSession: auth, authenticationContext: context,
                                         expectedOrigin: target)
        adapter.additionalAdapter = extra
        self.adapter = adapter
    }
}
