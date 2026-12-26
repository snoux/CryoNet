import Alamofire
import Foundation

/// 仅 DEBUG 构建输出网络日志。每条日志组装完成后只调用一次 output。
public struct CryoLogConfiguration: Sendable {
    /// 普通请求在业务判断和解码后记录结果。
    public enum Level: Sendable {
        /// 关闭网络日志。
        case off
        /// 仅输出失败详情，不记录主动取消。
        case error
        /// 输出一行摘要，不含请求头、参数和正文。
        case info
        /// 输出完整调试信息。SSE 正文仍需单独开启。
        case debug
        /// 保留原有的仅元数据模式，不显示路径、参数或错误详情。
        case metadata
    }

    #if DEBUG
    /// Debug 默认详细输出。
    public var level: Level = .debug
    #else
    /// Release 即使显式设置为 debug 也不会输出。
    public var level: Level = .off
    #endif
    /// 详细日志中显示脱敏后的请求头。
    public var showHeaders = true
    /// 详细日志中显示查询参数和请求体。
    public var showParameters = true
    /// 详细日志中显示 JSON 响应或其他格式的字节数。
    public var showResponse = true
    /// 仅在 debug 级别显示 SSE 事件的脱敏 JSON，非 JSON 只显示长度。
    public var showSSEData = false
    /// 额外隐藏的字段名，不区分大小写。内置敏感字段始终隐藏。
    public var sensitiveKeys: Set<String> = []
    /// 每段正文最多显示的字符数。0 禁止显示正文。
    public var bodyLimit = 10_000
    /// 完整日志的接收器，可能由不同请求并发调用。
    public var output: @Sendable (String) -> Void = { print($0) }

    /// 使用当前构建模式的默认配置。
    public init() {}

    private var label = ""
    private var encoding = ""
    private var embeddedKeys: Set<String> = []

    /// 为单个接口保存静态说明，避免记录写在路径里的原始查询值。
    func scoped(to endpoint: CryoEndpoint) -> Self {
        var copy = self
        #if DEBUG
        copy.label = clean(endpoint.description)
        let items = URLComponents(string: endpoint.path)?.queryItems ?? []
        copy.embeddedKeys = Set(items.map(\.name))
        switch endpoint.encoding {
        case .automatic: copy.encoding = [.get, .head, .delete].contains(endpoint.method) ? "Query" : "JSON"
        case .query: copy.encoding = "Query"
        case .json: copy.encoding = "JSON"
        case .form: copy.encoding = "Form"
        case .custom: copy.encoding = "Custom"
        }
        #endif
        return copy
    }

    func write(_ request: Request, started: TimeInterval, data: Data? = nil,
               failure: CryoFailure? = nil, model: String? = nil, path: String? = nil,
               expired: Bool = false, refreshed: Bool = false) {
        #if DEBUG
        guard level != .off, !request.isCancelled, failure?.kind != .cancelled,
              request.error?.isExplicitlyCancelledError != true else { return }
        let input = request.request
        let status = request.response?.statusCode
        let badHTTP = status.map { !(200..<300).contains($0) } ?? false
        let failed = badHTTP || failure != nil || request.error != nil
        guard level != .error || failed else { return }
        let elapsed = max(0, Int((ProcessInfo.processInfo.systemUptime - started) * 1000))
        let method = input?.httpMethod ?? "-"
        let code = status.map(String.init) ?? "-"
        let host = input?.url?.host ?? "-"
        if level == .metadata {
            output("[CryoRequest \(request.id)] \(method) \(host) HTTP \(code) \(elapsed)ms")
            return
        }
        let address = safeURL(input?.url)
        let title: String
        if expired { title = "🔐 登录失效" }
        else if badHTTP { title = "🔴 HTTP 错误" }
        else if failure?.kind == .business { title = "🟠 业务失败" }
        else if failure?.kind == .decoding { title = "🟣 解析失败" }
        else if failure?.kind == .network || request.error?.isSessionTaskError == true { title = "🔴 网络异常" }
        else { title = failed ? "🔴 请求失败" : "🟢 请求成功" }
        let summary = "\(title) \(label) \(method) \(address) HTTP \(code) \(elapsed)ms"
        var details: [String] = []
        if let failure {
            details.append("错误类型 \(failure.kind.rawValue)")
            if let business = failure.businessCode { details.append("业务码 \(business)") }
            if let decoding = failure.underlyingError as? DecodingError {
                details.append(decodeDetail(decoding, path: path, data: failure.responseData))
            } else if failure.kind == .decoding, let path {
                details.append("解析路径 \(clean(path))")
            }
            if let error = failure.underlyingError as NSError?, let urlError = networkError(error) {
                details.append("系统错误码 \(urlError.code)")
                if urlError.code == NSURLErrorTimedOut {
                    details.append("请求超时 \(input?.timeoutInterval ?? 0) 秒")
                }
            }
        }
        if let model, failure?.kind == .decoding { details.append("目标模型 \(model)") }
        if let failure, level != .info, showResponse, bodyLimit > 0,
           [.business, .authenticationExpired, .http].contains(failure.kind),
           let data, data.count <= 262144,
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           ["msg", "message", "reason", "detail"].contains(where: {
               !sensitive($0) && object[$0] as? String == failure.message
           }) {
            details.append("错误描述 " + clean(String(failure.message.prefix(bodyLimit))))
        }
        if expired { details.append("会话状态 已退出登录") }
        if refreshed { details.append("首次响应 HTTP 401 · 凭证刷新成功或已更新") }
        if request.retryCount > 0 { details.append("重试次数 \(request.retryCount)") }
        if level == .info {
            output("[CryoRequest] " + ([summary] + details).joined(separator: " · "))
            return
        }
        let time = Date().formatted(.iso8601.time(includingFractionalSeconds: true))
        var lines = ["━━━━━━━━ CryoRequest ━━━━━━━━", summary, "完成时间 \(time) · ID \(request.id)"]
        if !encoding.isEmpty { lines.append("参数编码 \(encoding)") }
        lines += details
        if showParameters, bodyLimit > 0 {
            if let url = input?.url, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
               !items.isEmpty { lines.append("📤 查询参数\n" + fields(items)) }
            if let body = input?.httpBody {
                let type = input?.value(forHTTPHeaderField: "Content-Type") ?? ""
                if type.hasPrefix("application/x-www-form-urlencoded"), body.count <= 262144,
                   let value = String(data: body, encoding: .utf8), let items = URLComponents(string: "?" + value)?.queryItems {
                    lines.append("📤 表单参数\n" + fields(items))
                } else { lines.append("📤 请求体\n" + preview(body)) }
            }
        }
        if showHeaders, let headers = input?.allHTTPHeaderFields, !headers.isEmpty {
            lines.append("📋 请求头\n" + pretty(headers))
        }
        if showResponse, bodyLimit > 0, let data {
            lines.append("📥 响应数据 \(request.response?.mimeType ?? "")\n" + preview(data))
        }
        lines.append("━━━━━━━━━━━━━━━━━━━━━━━━━━")
        output(lines.joined(separator: "\n"))
        #endif
    }

    func sse(_ message: @autoclosure () -> String, failure: CryoFailure? = nil, event: CryoSSEEvent? = nil) {
        #if DEBUG
        guard level != .off, level != .metadata, failure?.kind != .cancelled,
              level != .error || failure != nil else { return }
        var line = "[CryoRequest.SSE] " + message()
        if let failure { line += " \(failure.kind.rawValue) HTTP \(failure.statusCode.map(String.init) ?? "-")" }
        if let event {
            guard level == .debug else { return }
            line += " \(clean(event.event))"
            if let id = event.id, UInt64(id) != nil { line += " · ID \(id)" }
            if showSSEData, bodyLimit > 0 { line += "\n" + preview(Data(event.data.utf8)) }
        }
        output(line)
        #endif
    }

    private func networkError(_ error: NSError) -> NSError? {
        var current = error
        for _ in 0..<6 {
            if current.domain == NSURLErrorDomain || current.domain == "URLError" { return current }
            guard let nested = current.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            current = nested
        }
        return nil
    }

    private func clean(_ value: String) -> String {
        containsCredential(value) ? "***" : String(value.components(separatedBy: .newlines).joined(separator: " ").prefix(256))
    }

    /// 不输出用户信息、片段和原始查询串。路径中的长标识及敏感字段值也会隐藏。
    func safeURL(_ url: URL?) -> String {
        guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "-" }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        var mask = false
        parts.path = parts.path.components(separatedBy: "/").map { segment in
            defer { mask = sensitive(segment) }
            return mask || segment.count > 32 || segment.contains("@") ? "***" : segment
        }.joined(separator: "/")
        return parts.string ?? "-"
    }

    private func fields(_ items: [URLQueryItem]) -> String {
        var values: [String: [String]] = [:]
        for item in items {
            values[item.name, default: []].append(embeddedKeys.contains(item.name) ? "***" : item.value ?? "")
        }
        return pretty(values.mapValues { $0.count == 1 ? $0[0] as Any : $0 as Any })
    }

    func preview(_ data: Data?) -> String {
        guard let data, bodyLimit > 0 else { return "-" }
        guard data.count <= 256 * 1024, let object = try? JSONSerialization.jsonObject(with: data) else {
            return "[\(data.count) bytes]"
        }
        return pretty(object)
    }

    private func pretty(_ object: Any) -> String {
        guard bodyLimit > 0, let bytes = try? JSONSerialization.data(withJSONObject: redact(object),
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "-" }
        let text = String(decoding: bytes, as: UTF8.self)
        return String(text.prefix(bodyLimit)) + (text.count > bodyLimit ? "…" : "")
    }

    private func sensitive(_ field: String) -> Bool {
        let key = field.lowercased().filter { $0.isLetter || $0.isNumber }
        let hidden = ["authorization", "cookie", "token", "password", "passwd", "secret",
                      "apikey", "verificationcode", "captcha", "otp", "smscode", "lasteventid",
                      "xauth", "passcode", "mobile", "phone", "email", "idcard", "signature",
                      "accesskey", "idempotencykey", "sessionid", "credential", "referer"]
        return key == "auth" || key == "key" || key == "pin" || hidden.contains(where: key.contains) ||
            sensitiveKeys.contains { $0.caseInsensitiveCompare(field) == .orderedSame }
    }

    private func containsCredential(_ value: String) -> Bool {
        value.range(of: #"(?i)\b(bearer|basic)\s+\S+"#, options: .regularExpression) != nil
    }

    private func redact(_ object: Any) -> Any {
        if let string = object as? String, containsCredential(string) { return "***" }
        if let array = object as? [Any] { return array.map(redact) }
        guard let fields = object as? [String: Any] else { return object }
        return fields.reduce(into: [String: Any]()) { result, pair in
            result[pair.key] = sensitive(pair.key) ? "***" : redact(pair.value)
        }
    }

    private func decodeDetail(_ error: DecodingError, path: String?, data: Data?) -> String {
        let context: DecodingError.Context
        var reason: String
        var missing: String?
        switch error {
        case let .keyNotFound(key, info): context = info; reason = "缺少必要字段"; missing = key.stringValue
        case let .typeMismatch(type, info): context = info; reason = "类型不匹配，预期 \(type)"
        case let .valueNotFound(type, info): context = info; reason = "空值，预期 \(type)"
        case let .dataCorrupted(info): context = info; reason = "数据格式错误"
        @unknown default: return "解码失败"
        }
        var location = path ?? ""
        var node: Any?
        if let data, data.count <= 262144 {
            node = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        }
        func step(_ key: String) {
            if let array = node as? [Any], let index = Int(key), array.indices.contains(index) {
                node = array[index]
            } else { node = (node as? [String: Any])?[key] }
        }
        path?.components(separatedBy: ".").forEach(step)
        for key in context.codingPath {
            if let index = key.intValue { location += "[\(index)]"; step(String(index)) }
            else { location += (location.isEmpty ? "" : ".") + key.stringValue; step(key.stringValue) }
        }
        if let missing { location += (location.isEmpty ? "" : ".") + missing }
        else if let node {
            let actual: String
            switch node {
            case is String: actual = "String"
            case is NSNull: actual = "null"
            case is [Any]: actual = "Array"
            case is [String: Any]: actual = "Object"
            case let number as NSNumber: actual = CFGetTypeID(number) == CFBooleanGetTypeID() ? "Bool" : "Number"
            default: actual = "未知"
            }
            reason += "，实际 " + actual
        }
        return reason + " · 解析路径 " + (location.isEmpty ? "$" : clean(location))
    }
}
