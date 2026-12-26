import Alamofire
import Foundation

/// 仅在 DEBUG 构建输出，默认关闭。不会记录 URL 路径、查询串、原始错误或非 JSON 正文。
public struct CryoLogConfiguration: Sendable {
    /// metadata 只记录请求标识、主机、方法、状态码和耗时。debug 额外记录脱敏头和 JSON。
    public enum Level: Sendable { case off, metadata, debug }
    public var level: Level = .off
    /// 附加敏感字段，忽略大小写。内置字段始终隐藏。
    public var sensitiveKeys: Set<String> = []
    /// 每段正文最多显示的字符数，默认 1024，0 表示不显示。
    public var bodyLimit = 1024
    /// 日志接收器，可能在不同请求的回调队列上并发执行。
    public var output: @Sendable (String) -> Void = { print($0) }

    public init() {}

    func write(_ request: Request, started: TimeInterval, data: Data? = nil) {
        #if DEBUG
        guard level != .off else { return }
        let input = request.request
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        var line = "[CryoRequest \(request.id)] \(input?.httpMethod ?? "-") \(input?.url?.host ?? "-") HTTP \(request.response?.statusCode ?? 0) \(elapsed)ms"
        if level == .debug {
            let headers = input?.allHTTPHeaderFields ?? [:]
            line += " headers=\(redact(headers))"
            line += " body=\(preview(input?.httpBody)) response=\(preview(data))"
        }
        output(line)
        #endif
    }

    func preview(_ data: Data?) -> String {
        guard let data, bodyLimit > 0 else { return "-" }
        guard data.count <= 256 * 1024, let object = try? JSONSerialization.jsonObject(with: data),
              let bytes = try? JSONSerialization.data(withJSONObject: redact(object), options: .sortedKeys)
        else { return "[\(data.count) bytes]" }
        let text = String(decoding: bytes, as: UTF8.self)
        return String(text.prefix(bodyLimit)) + (text.count > bodyLimit ? "…" : "")
    }

    private func redact(_ object: Any) -> Any {
        if let array = object as? [Any] { return array.map(redact) }
        guard let fields = object as? [String: Any] else { return object }
        return fields.reduce(into: [String: Any]()) { result, pair in
            let key = pair.key.lowercased().filter { $0.isLetter || $0.isNumber }
            let hidden = ["authorization", "cookie", "token", "password", "passwd", "secret",
                          "apikey", "verificationcode", "captcha", "otp", "smscode", "lasteventid", "xauth", "passcode"]
            let sensitive = hidden.contains(where: key.contains) ||
                sensitiveKeys.contains { $0.caseInsensitiveCompare(pair.key) == .orderedSame }
            result[pair.key] = sensitive ? "***" : redact(pair.value)
        }
    }
}
