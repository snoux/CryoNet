import Foundation
import SwiftyJSON

/// 在完成编码和凭证注入后处理请求，每次重试都会重新执行。
public protocol CryoRequestAdapter: Sendable {
    /// 修改请求头、签名或参数。不得改变目标源。
    /// - Parameter request: 已编码的请求。关闭自动鉴权时仍会调用。
    /// - Returns: 最终要发送的请求。
    /// - Throws: 抛错会阻止发送。
    func adapt(_ request: URLRequest) async throws -> URLRequest
}

/// 不修改请求的适配器。用 .disabled 覆盖全局适配器。
public struct CryoDisabledAdapter: CryoRequestAdapter {
    /// 原样返回传入请求。
    public func adapt(_ request: URLRequest) async throws -> URLRequest { request }
}

public extension CryoRequestAdapter where Self == CryoDisabledAdapter {
    /// 跳过额外适配，保留凭证管理。
    static var disabled: Self { Self() }
}

/// 选择普通失败与登录失效的分发方式。局部回调和异步抛错始终保留。
public struct CryoFailureHandler: Sendable {
    /// 接口未设置错误处理器时沿用全局配置。
    public static let inherited = Self(inherit: true)
    private(set) var inherits = false
    private init(inherit: Bool) { self.init(); inherits = inherit }
    let statuses: Set<Int>
    let codes: Set<Int>
    let expired: (@MainActor @Sendable (CryoFailure) -> Void)?
    let ordinary: (@Sendable (CryoFailure, URLRequest?) -> Void)?
    private(set) var silent = false

    /// 设置当前客户端或接口的错误处理策略。
    /// - Parameters:
    ///   - expiredHTTPStatusCodes: 可使本次使用的会话失效的 HTTP 状态，默认仅 401。
    ///   - expiredBusinessCodes: 额外失效业务码。默认空集合。
    ///   - onSessionExpired: 当前凭证确认失效且清理成功后在主执行器通知一次。
    ///   - onFailure: 普通失败回调。未提供专属回调时也接收会话失效，线程不固定。
    public init(expiredHTTPStatusCodes: Set<Int> = [401], expiredBusinessCodes: Set<Int> = [],
                onSessionExpired: (@MainActor @Sendable (CryoFailure) -> Void)? = nil,
                onFailure: (@Sendable (CryoFailure) -> Void)? = nil) {
        statuses = expiredHTTPStatusCodes
        codes = expiredBusinessCodes
        expired = onSessionExpired
        if let onFailure { ordinary = { failure, _ in onFailure(failure) } } else { ordinary = nil }
    }

    /// 关闭两种全局通知，沿用已有失效规则及会话维护。
    public static var silent: Self {
        var handler = Self()
        handler.silent = true
        return handler
    }
}

public extension CryoResponseConfigurable where Self == CryoResponseConfiguration {
    /// 直接解析整个响应，不检查业务码。data() 可取二进制，json() 仍要求合法 JSON。
    static var raw: Self { Self.passthrough }

    /// 按顶层字段描述业务包装。例：{"code":200,"data":{"list":[]}} 的业务根为 {"list":[]}。
    /// - Parameters:
    ///   - codeKey: 整数业务码或整数字符串的字段名，缺失或格式不符判为业务失败。
    ///   - successCodes: 服务端约定的成功码，必须显式指定。
    ///   - messageKey: 业务失败时读取的提示字段。
    ///   - dataKey: 业务根字段名。缺失时报错，null 保留为 JSON null。传空字符串保留整包。
    /// - Returns: 可直接赋给客户端或接口的响应规则。
    static func standard(codeKey: String = "code", successCodes: Set<Int>,
                         messageKey: String = "message", dataKey: String = "data") -> Self {
        let code: @Sendable (JSON) -> Int? = { json in
            let value = json[codeKey]
            if let text = value.string { return Int(text) }
            guard value.type == .number, let number = value.number else { return nil }
            return Int(number.stringValue)
        }
        return Self(extractData: { json, original in
            if dataKey.isEmpty { return .success(original) }
            guard let value = json.dictionary?[dataKey] else {
                return .failure(NSError(domain: "DataError", code: -1,
                                         userInfo: [NSLocalizedDescriptionKey: "响应缺少字段 \(dataKey)"]))
            }
            return Result { try JSONSerialization.data(withJSONObject: value.object, options: .fragmentsAllowed) }
        }, isSuccess: { code($0).map(successCodes.contains) ?? false },
           extractFailureReason: { json, _ in json[messageKey].string },
           extractBusinessCode: { json, _ in code(json) })
    }
}

/// 接口默认占位配置。省略参数时自动采用客户端设置。
public struct CryoInheritedConfiguration: CryoRequestAdapter, CryoResponseConfigurable {
    /// 表示继承客户端配置，通常直接省略参数。
    public static let shared = Self()
    /// 占位配置自身不修改请求。
    public func adapt(_ request: URLRequest) async throws -> URLRequest { request }
}
