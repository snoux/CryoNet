import Alamofire
import Foundation

/// 决定单个接口使用哪一套请求和响应处理逻辑，不修改共享客户端。
public enum RequestInterception: Sendable {
    /// 同源沿用客户端配置。跨源只复用可分离的响应规则，不携带原会话。
    case inherit
    /// 跳过 CryoNet 拦截器，请用 response 系列读取结果。HTTP 状态校验仍生效。
    case disabled
    /// 使用指定拦截器代替全局拦截器。跨源时仅提供空的凭证管理器。
    case custom(RequestInterceptorProtocol)
    /// 仅替换成功判断、数据和错误字段提取规则。同源保留原会话与全局失败回调。
    case response(ResponseStructureConfig)
}

/// 单个请求对客户端凭证的使用方式。两种模式均不会把客户端凭证传给其他源。
public enum RequestTokenPolicy: Sendable {
    /// 同源且启用拦截器时允许读取客户端 Token，并按会话配置处理失效。
    case automatic
    /// 跳过自动鉴权、刷新和会话失效处理，保留响应解析。适合登录和公开接口。
    case disabled
}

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
    let response: RequestInterceptorProtocol?
    let adapter: InterceptorAdapter?
    let context: RequestAuthenticationContext?

    init(_ model: RequestModel, config: CryoNetConfiguration, headers explicit: [HTTPHeader],
         override: RequestInterceptorProtocol?) {
        let same = HTTPOrigin.matches(config.baseURL, model.fullURL(with: config.baseURL))
        let mode = override.map(RequestInterception.custom) ?? model.interception
        var headers = HTTPHeaders()
        if same {
            for header in config.basicHeaders { headers.update(header) }
        }
        let enabled: Bool
        if case .disabled = mode { enabled = false } else { enabled = model.tokenPolicy == .automatic }
        if !enabled { headers.remove(name: "Authorization") }
        for header in explicit { headers.update(header) }
        self.headers = headers

        let source: RequestInterceptorProtocol?
        let rules: ResponseStructureConfig?
        switch mode {
        case .inherit: source = config.interceptor; rules = nil
        case .disabled: source = nil; rules = nil
        case .custom(let value): source = value; rules = nil
        case .response(let value): source = config.interceptor; rules = value
        }

        let authenticated = same && enabled
        let selected: RequestInterceptorProtocol?
        if let bound = source as? SessionInterceptor {
            selected = bound.configured(rules: rules, authenticated: authenticated)
        } else if let rules {
            let handler = source as? CryoFailureHandling
            selected = DefaultInterceptor(responseConfig: rules, authenticationSession: authenticated
                ? (source as? AuthenticationSessionProviding)?.authenticationSession : nil) {
                handler?.handleFailure($0, request: $1)
            }
        } else {
            selected = source
        }
        response = selected
        var outbound = source
        if source is SessionInterceptor { outbound = selected }
        if !authenticated {
            // 不运行跨源继承的适配逻辑。显式指定第三方适配器可自行添加第三方请求头。
            switch mode {
            case .custom where enabled && !(source is SessionInterceptor): break
            default: outbound = nil
            }
        }
        let auth = authenticated ? (outbound as? AuthenticationSessionProviding)?.authenticationSession : nil
        let context = auth == nil ? nil : RequestAuthenticationContext()
        self.context = context
        adapter = outbound.map {
            InterceptorAdapter(interceptor: $0, tokenManager: authenticated ? config.tokenManager : DefaultTokenManager(),
                               authenticationSession: auth, authenticationContext: context,
                               expectedOrigin: HTTPOrigin(URL(string: model.fullURL(with: config.baseURL))))
        }
    }
}
