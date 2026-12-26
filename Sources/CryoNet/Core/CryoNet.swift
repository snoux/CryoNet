import Foundation
import Alamofire
import SwiftUI
import SwiftyJSON

// MARK: - 配置对象

/// 客户端默认配置。单个接口可分别覆盖凭证、请求适配、响应规则和错误处理。
public struct CryoNetConfiguration: Sendable {
    /// 普通请求、单次流与 SSE 共用的会话。
    public var session: Session
    /// 默认关闭。仅 DEBUG 构建会输出经过脱敏的请求日志。
    public var logging = CryoLogConfiguration()
    /// 基础 URL
    public var baseURL: String
    /// 仅同源请求继承。会话接管鉴权或关闭 sendToken 时忽略其中的 Authorization。
    public var defaultHeaders: [HTTPHeader]
    /// 登录会话。仅存在可用凭证时才会携带 Token。
    public var authSession: CryoSession?
    /// 自动携带凭证的全局默认值，关闭时仍会执行请求适配。
    public var sendToken = true
    /// 同源请求在自动鉴权后执行的额外适配器。
    public var requestAdapter: CryoRequestAdapter = .disabled
    /// 客户端业务规则。默认读取完整响应。
    public var responseConfig: CryoResponseConfigurable = .raw
    /// 普通错误和登录失效分发规则。
    public var failureHandler: CryoFailureHandler = .init()
    /// 默认超时时间（秒）
    public var defaultTimeout: TimeInterval
    /// 未配置 authSession 时的备用凭证来源。仅管理 Token，不处理登录状态。
    public var tokenManager: CryoTokenManaging

    /// 创建配置，默认超时 30 秒，未设置业务包装时直接读取原文。
    public init(
        baseURL: String = "",
        defaultHeaders: [HTTPHeader] = [HTTPHeader(name: "Content-Type", value: "application/json")],
        defaultTimeout: TimeInterval = 30,
        tokenManager: CryoTokenManaging = CryoDefaultTokenManager(),
        session: Session = .default
    ) {
        self.session = session
        self.baseURL = baseURL
        self.defaultHeaders = defaultHeaders
        self.defaultTimeout = defaultTimeout
        self.tokenManager = tokenManager
    }
}


/// HTTP 和事件流客户端。初始化后配置固定，登录状态由会话实时维护。
public class CryoNet {
    /// 内部持有的 ``CryoNetConfiguration`` 实例，所有网络操作都将基于此配置。
    private let configurationActor: CryoNetConfiguration

    /// 使用指定的配置初始化 `CryoNet` 实例。
    ///
    /// - Parameter configuration: 用于初始化 `CryoNet` 的配置对象。默认为 ``CryoNetConfiguration``() 的默认实例。
    ///
    /// ### 使用示例
    /// ```swift
    /// let customConfig = CryoNetConfiguration(baseURL: "https://api.example.com")
    /// let cryoNet = CryoNet(configuration: customConfig)
    /// ```
    ///
    /// - SeeAlso: ``CryoNetConfiguration``
    public init(configuration: CryoNetConfiguration = CryoNetConfiguration()) {
        self.configurationActor = configuration
    }

    /// 使用闭包进行便捷初始化和配置 `CryoNet` 实例。
    ///
    /// 此初始化器允许您在创建 `CryoNet` 实例时，通过一个闭包直接修改默认的 ``CryoNetConfiguration``。
    ///
    /// - Parameter configurator: 一个闭包，接收一个 `inout CryoNetConfiguration` 参数，允许您在其中修改配置。
    ///
    /// ### 使用示例
    /// ```swift
    /// let cryoNet = CryoNet { config in
    ///     config.baseURL = "https://api.my-app.com"
    ///     config.defaultTimeout = 45
    /// }
    /// ```
    ///
    /// - SeeAlso: ``CryoNetConfiguration``
    public convenience init(
        configurator: (inout CryoNetConfiguration) -> Void
    ) {
        var configuration = CryoNetConfiguration()
        configurator(&configuration)
        self.init(configuration: configuration)
    }

    // MARK: - 配置管理 API
    /// 获取当前 `CryoNet` 实例所使用的配置。
    ///
    /// - Returns: 当前 ``CryoNetConfiguration`` 实例。
    ///
    /// ### 使用示例
    /// ```swift
    /// let currentConfig = cryoNet.getConfiguration()
    /// print("当前基础URL: \(currentConfig.baseURL)")
    /// ```
    public func getConfiguration() -> CryoNetConfiguration {
        self.configurationActor
    }
    
}

// MARK: - 内部辅助方法

extension CryoNet {

    /// 将任意 Swift 类型的值转换为 `Data` 类型。
    ///
    /// 此方法支持 `Int`、`Double`、`String`、`[String: Any]` 和 `[Any]` 类型的转换。
    /// 对于字典和数组，它会尝试将其序列化为 JSON `Data`。
    ///
    /// - Parameter value: 需要转换的任意类型值。
    ///
    /// - Returns: 转换后的 `Data` 对象，如果转换失败则返回 `nil`。
    ///
    /// ### 使用示例
    /// ```swift
    /// let intData = anyToData(123) // Optional(Data("123".utf8))
    /// let stringData = anyToData("hello") // Optional(Data("hello".utf8))
    /// let dictData = anyToData(["key": "value"]) // Optional(Data(JSON representation))
    /// let invalidData = anyToData(Date()) // nil
    /// ```
    private func anyToData(_ value: Any) -> Data? {
        switch value {
        case let int as Int:
            return "\(int)".data(using: .utf8)
        case let double as Double:
            return "\(double)".data(using: .utf8)
        case let string as String:
            return string.data(using: .utf8)
        case let dict as [String: Any]:
            let json = JSON(dict)
            return try? json.rawData()
        case let array as [Any]:
            let json = JSON(array)
            return try? json.rawData()
        default:
            return nil
        }
    }
}


// MARK: - 公共接口方法

public extension CryoNet {

    /// 发起请求，返回支持回调和 async/await 的结果对象。
    /// - Parameters:
    ///   - model: 接口定义，未指定的模块沿用客户端配置。
    ///   - parameters: 按接口指定方式编码的请求参数。
    ///   - headers: 本次请求头，显式传入的敏感信息由调用方负责。
    func request(
        _ model: CryoEndpoint,
        parameters: [String: Any]? = nil,
        headers: [HTTPHeader] = []
    ) -> CryoResult {
        let config = self.getConfiguration()
        let fullURL = model.fullURL(with: config.baseURL)
        let policy = RequestPolicy(model, config: config, headers: headers)
        let timeout = model.timeout > 0 ? model.timeout : config.defaultTimeout
        let request = config.session.request(
            fullURL,
            method: model.method,
            parameters: parameters,
            encoding: model.encoding.getEncoding(),
            headers: policy.headers,
            interceptor: policy.adapter
        ) { $0.timeoutInterval = timeout }
        .redirect(using: OriginRedirect(upstream: config.session.redirectHandler))
        .validate()
        
        if !config.session.startRequestsImmediately { request.resume() }
        return CryoResult(
            request: request,
            session: config.session, logging: config.logging,
            interceptor: policy.response,
            authenticationContext: policy.context
        )
    }
}


// MARK: - 流式请求扩展

public extension CryoNet {
    /// 发起流式请求，并返回封装的 `CryoStreamResult`
    /// - Parameters:
    /// - model: 请求模型
    /// - parameters: 请求参数（可选）
    /// - headers: 请求头（可选）
    /// - Returns: ``CryoStreamResult``，包含 `Alamofire` 的 `DataStreamRequest`
    func streamRequest(
        _ model: CryoEndpoint,
        parameters: [String: Any]? = nil,
        headers: [HTTPHeader] = []
    ) -> CryoStreamResult {
        let config = getConfiguration()
        let fullURL = model.fullURL(with: config.baseURL)
        let policy = RequestPolicy(model, config: config, headers: headers)
        let timeout = model.timeout > 0 ? model.timeout : config.defaultTimeout
        let requestURL: String = {
            guard model.method == .get, let parameters, !parameters.isEmpty,
                  var components = URLComponents(string: fullURL) else {
                return fullURL
            }
            let queryItems = parameters.map { URLQueryItem(name: $0.key, value: "\($0.value)") }
            components.queryItems = (components.queryItems ?? []) + queryItems
            return components.url?.absoluteString ?? fullURL
        }()

        // 构造流式请求
        let request = config.session.streamRequest(
            requestURL,
            method: model.method,
            headers: policy.headers,
            automaticallyCancelOnStreamError: false,
            interceptor: policy.adapter
        ) { request in
            request.timeoutInterval = timeout
            guard model.method != .get, let parameters else { return }
            if let body = self.anyToData(parameters) {
                request.httpBody = body
            }
        }
        
        
        request.redirect(using: OriginRedirect(upstream: config.session.redirectHandler))
        request.validate(statusCode: 200..<300)
        if !config.session.startRequestsImmediately { request.resume() }
        return CryoStreamResult(request: request, session: config.session, logging: config.logging)
    }
}
