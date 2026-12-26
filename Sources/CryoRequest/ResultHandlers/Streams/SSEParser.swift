import Foundation

/// 一个由空行结束的 SSE 消息。data 保留原始文本，多行以 LF 连接。
public struct CryoSSEEvent: Equatable, Sendable {
    /// 最近一次有效 id，可能继承自之前的事件。空 id 会清除游标。
    public let id: String?
    /// 未指定事件类型时为 message。
    public let event: String
    /// 各 data 行用 LF 拼接后的内容，允许为空，不包含末尾分隔符。
    public let data: String
}

/// 每条连接使用新解析器，断线时丢弃未结束的行和事件。
struct SSEParser {
    /// 按接收顺序应用的解析结果，游标只在完整块结束时提交。
    enum Output: Equatable, Sendable {
        /// 服务端建议的基础延迟，单位为毫秒。
        case retry(UInt64)
        /// 更新续传位置，nil 清空游标。
        case cursor(String?)
        /// 需要交付给业务层的完整消息。
        case event(CryoSSEEvent)
        /// 缓冲超限，调用方必须终止本次订阅。
        case overflow
    }

    /// 当前连接的缓冲限制。
    private let configuration: CryoSSEConfiguration
    /// 当前事件已占用的字节预算。
    private var eventBytes = 0
    /// 未结束行的原始字节，避免分包截断多字节字符。
    private var line = [UInt8]()
    /// 仅首行移除 UTF-8 BOM。
    private var firstLine = true
    /// 上一字节为 CR 时跳过紧随其后的 LF。
    private var afterCR = false
    /// 当前事件积累的 data 字段。
    private var data = [String]()
    /// 当前事件的 event 字段。
    private var name = ""
    /// 尚未收到空行确认的 id。
    private var pendingID: String?
    /// 最近一次提交的事件 ID。
    private var lastID: String?

    /// 初始化单次连接解析器。
    /// - Parameters:
    ///   - lastID: 上次已交付的游标，默认无。
    ///   - configuration: 行和事件缓冲限制。
    init(lastID: String? = nil, configuration: CryoSSEConfiguration = .init()) {
        self.configuration = configuration
        self.lastID = lastID
    }

    /// 逐字节解析一批数据。遇到超限时保留此前的完整输出并停止。
    /// - Parameter bytes: 任意边界的网络数据。
    /// - Returns: 依次处理的控制字段和消息，可能为空。
    mutating func consume(_ bytes: Data) -> [Output] {
        var output = [Output]()
        for byte in bytes {
            let skipLF = afterCR && byte == 10
            afterCR = byte == 13
            if skipLF { continue }
            if byte == 10 || byte == 13 {
                if line.isEmpty {
                    eventBytes = 0
                } else if line.first != 58 {
                    guard line.count < configuration.maximumEventBytes - eventBytes else {
                        return output + [.overflow]
                    }
                    eventBytes += line.count + 1
                }
                processLine(&output)
                line.removeAll(keepingCapacity: true)
                firstLine = false
            } else {
                guard line.count < configuration.maximumLineBytes else { return output + [.overflow] }
                line.append(byte)
            }
        }
        return output
    }

    /// 解释完整行，忽略心跳、未知字段、无效 retry 及含 NUL 的 id。
    /// - Parameter output: 追加本行产生的控制字段或事件。
    private mutating func processLine(_ output: inout [Output]) {
        let start = firstLine && line.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        let bytes = line.dropFirst(start)
        if bytes.isEmpty {
            // 即使只有 id 也要提交，但半个事件不能推进续传位置。
            if let pendingID {
                lastID = pendingID.isEmpty ? nil : pendingID
                output.append(.cursor(lastID))
                self.pendingID = nil
            }
            if !data.isEmpty {
                output.append(.event(CryoSSEEvent(id: lastID, event: name.isEmpty ? "message" : name,
                                              data: data.joined(separator: "\n"))))
                data.removeAll(keepingCapacity: true)
            }
            name = ""
            return
        }
        guard bytes.first != 58 else { return } // 注释心跳
        let field = bytes.prefix { $0 != 58 }
        var value = bytes.dropFirst(field.count + 1)
        if value.first == 32 { value = value.dropFirst() }
        switch String(decoding: field, as: UTF8.self) {
        case "data": data.append(String(decoding: value, as: UTF8.self))
        case "event": name = String(decoding: value, as: UTF8.self)
        case "id" where !value.contains(0): pendingID = String(decoding: value, as: UTF8.self)
        case "retry":
            if value.allSatisfy({ (48...57).contains($0) }),
               let milliseconds = UInt64(String(decoding: value, as: UTF8.self)) {
                output.append(.retry(milliseconds))
            }
        default: break
        }
    }
}


/// 只从所属连接的串行响应队列调用。各连接独立持有解析器，取消时无需跨线程清空。
final class SSEDecoder: @unchecked Sendable {
    /// 当前连接独占的增量解析状态。
    private var parser: SSEParser

    /// 非 2xx 握手正文与事件缓冲隔离，最多保存 64 KiB。
    private(set) var errorBody = Data()

    /// 达到上限后结束读取，避免无限错误流占用连接。
    func collectError(_ bytes: Data) -> Bool {
        errorBody.append(bytes.prefix(65536 - errorBody.count))
        return errorBody.count == 65536
    }

    /// 保存连接初始状态。
    /// - Parameter parser: 含续传游标和缓冲限制的解析器。
    init(_ parser: SSEParser) { self.parser = parser }

    /// 解码单批网络数据。
    /// - Parameter bytes: 按到达顺序提供的数据块。
    /// - Returns: 可发送给主线程的有序结果。
    func decode(_ bytes: Data) -> [SSEParser.Output] { parser.consume(bytes) }
}
