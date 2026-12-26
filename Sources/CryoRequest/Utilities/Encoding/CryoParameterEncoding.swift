import Alamofire
import Foundation

/// 决定 parameters 写到哪里。普通请求和单次流共享这些规则。
public enum CryoParameterEncoding: Sendable {
    /// GET、HEAD、DELETE 追加到 URL，其他方法使用 JSON 请求体。
    case automatic
    /// 强制追加到 URL，保留路径里已有的查询参数。
    case query
    /// 把参数编码为 JSON 请求体。模型使用 JSONEncoder，支持数组和自定义 CodingKeys。
    case json
    /// 写入 application/x-www-form-urlencoded 表单，适合普通键值对。
    case form
    /// 自行编码请求。模型先转换为字段字典。闭包可抛错中止发送，不得改变目标源。
    case custom(@Sendable (any URLRequestConvertible, Parameters?) throws -> URLRequest)

    private func resolved(for method: HTTPMethod) -> Self {
        guard case .automatic = self else { return self }
        return [.get, .head, .delete].contains(method) ? .query : .json
    }

    /// 由编码器在实际写入请求体时补充 Content-Type，保留显式请求头。
    func encode(_ request: URLRequest, method: HTTPMethod, parameters: RequestParameters) throws -> URLRequest {
        let encoding = resolved(for: method)
        if case .json = encoding, case let .model(data) = parameters {
            var result = request
            result.httpBody = try data.get()
            if result.value(forHTTPHeaderField: "Content-Type") == nil {
                result.headers.update(.contentType(.json))
            }
            return result
        }
        let fields = try parameters.fields()
        switch encoding {
        case .query: return try URLEncoding.queryString.encode(request, with: fields)
        case .form: return try URLEncoding.httpBody.encode(request, with: fields)
        case .custom(let encode): return try encode(request, fields)
        case .automatic, .json: return try JSONEncoding.default.encode(request, with: fields)
        }
    }
}

/// 模型在调用处编码，避免将非 Sendable 的业务对象传入网络队列。
enum RequestParameters {
    case dictionary(Parameters?)
    case model(Result<Data, Error>)

    init<T: Encodable>(_ model: T) {
        self = .model(Result { try JSONEncoder().encode(model) })
    }

    /// URL 和表单需要字段名，顶层数组或标量无法推断字段名。
    func fields() throws -> Parameters? {
        switch self {
        case .dictionary(let fields): return fields
        case .model(let data):
            let object = try JSONSerialization.jsonObject(with: data.get(), options: .fragmentsAllowed)
            guard let fields = object as? Parameters else {
                throw EncodingError.invalidValue(object, .init(codingPath: [],
                    debugDescription: "查询、表单和自定义编码需要顶层为对象的参数模型"))
            }
            return fields
        }
    }
}

/// 只编码一次。编码失败交给 Alamofire 的正常失败路径，禁止发送缺失参数的请求。
struct PreparedRequest: URLRequestConvertible {
    private let result: Result<URLRequest, Error>

    init(_ endpoint: CryoEndpoint, config: CryoRequestConfiguration,
         headers: HTTPHeaders, parameters: RequestParameters) {
        result = Result {
            var request = try URLRequest(url: endpoint.fullURL(with: config.baseURL),
                                         method: endpoint.method, headers: headers)
            request.timeoutInterval = endpoint.timeout > 0 ? endpoint.timeout : config.defaultTimeout
            let encoded = try endpoint.encoding.encode(request, method: endpoint.method, parameters: parameters)
            guard HTTPOrigin(encoded.url) == HTTPOrigin(request.url) else { throw URLError(.badURL) }
            return encoded
        }
    }

    func asURLRequest() throws -> URLRequest { try result.get() }
}
