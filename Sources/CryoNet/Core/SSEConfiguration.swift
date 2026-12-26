import Foundation

/// SSE 的重连与内存限制。创建客户端时复制配置，时间单位均为秒。
public struct CryoSSEConfiguration: Sendable {
    /// 首次重连等待时间，默认 1 秒。有效的 retry 字段会覆盖此值。
    public let initialDelay: TimeInterval
    /// 指数退避下限，默认 0.5 秒，最小 0.1 秒。
    public let minimumDelay: TimeInterval
    /// 指数退避上限，默认 60 秒，不低于下限。服务器 Retry-After 可超过此值。
    public let maximumDelay: TimeInterval
    /// 额外随机等待比例，范围 0...1，默认 0。设置 0.2 表示最多增加 20%。
    public let jitter: Double
    /// 连续重连次数上限，默认 nil 表示不限，0 表示禁用。收到业务事件后重置。
    public let maximumRetries: Int?
    /// 单行最大字节数，不含换行符，默认 256 KiB。
    public let maximumLineBytes: Int
    /// 单个事件的非注释行总字节预算，默认 1 MiB。每行额外计入一个换行字节。
    public let maximumEventBytes: Int

    /// 创建订阅策略。非法时间回退到默认值，字节限制至少为 1。
    /// - Parameters:
    ///   - initialDelay: 首次等待秒数，限制在配置的上下限内。
    ///   - minimumDelay: 最短等待秒数，最多一天。
    ///   - maximumDelay: 最长退避秒数，最多一天。
    ///   - jitter: 随机增加的比例，最终退避不超过上限。
    ///   - maximumRetries: 连续重连预算，负数按 0 处理，不含 401 刷新。
    ///   - maximumLineBytes: 单行原始 UTF-8 字节上限。
    ///   - maximumEventBytes: 单个事件块的字节上限。
    public init(initialDelay: TimeInterval = 1, minimumDelay: TimeInterval = 0.5,
                maximumDelay: TimeInterval = 60, jitter: Double = 0, maximumRetries: Int? = nil,
                maximumLineBytes: Int = 256 * 1024, maximumEventBytes: Int = 1024 * 1024) {
        let low = min(86400, max(0.1, minimumDelay.isFinite ? minimumDelay : 0.5))
        let high = min(86400, max(low, maximumDelay.isFinite ? maximumDelay : 60))
        self.minimumDelay = low
        self.maximumDelay = high
        self.initialDelay = min(high, max(low, initialDelay.isFinite ? initialDelay : 1))
        self.jitter = jitter.isFinite ? min(1, max(0, jitter)) : 0
        self.maximumRetries = maximumRetries.map { max(0, $0) }
        self.maximumLineBytes = max(1, maximumLineBytes)
        self.maximumEventBytes = max(1, maximumEventBytes)
    }

    /// 读取 HTTP Retry-After 的秒数或 GMT 日期，防止恶意超长等待造成纳秒转换溢出。
    /// - Parameter response: 需要重连的 HTTP 响应。
    /// - Returns: 0 到 86400 秒，无有效值时返回 0。
    static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval {
        guard let value = response.value(forHTTPHeaderField: "Retry-After") else { return 0 }
        if let seconds = UInt64(value) { return min(86400, Double(seconds)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return min(86400, max(0, formatter.date(from: value)?.timeIntervalSinceNow ?? 0))
    }
}
