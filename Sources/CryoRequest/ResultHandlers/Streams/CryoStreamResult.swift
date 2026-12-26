import Foundation
import Alamofire
import SwiftyJSON

// MARK: - 流式请求结果对象

/// CryoStreamResult
///
/// 封装 Alamofire DataStreamRequest，提供多种流式数据消费接口：
/// - 支持原始数据块、SwiftyJSON、Decodable、SSE、自动模型判定等异步流
/// - 支持自动内容类型判定、流式调试日志、流控制器
///
/// ### 使用示例
/// ```swift
/// let stream = CryoStreamResult(request: dataStreamRequest)
/// for try await data in stream.dataStream() { ... }
/// ```
public class CryoStreamResult {
    /// 底层 Alamofire DataStreamRequest
    public let request: DataStreamRequest

    private let session: Session
    private let consumers = RequestConsumers()
    private let logging: CryoLogConfiguration
    private let started = ProcessInfo.processInfo.systemUptime

    /// 创建单次流结果。
    /// - Parameters:
    ///   - request: 已创建的 Alamofire 流请求。
    ///   - session: 请求所属会话，保持至传输结束。
    ///   - logging: 调试日志设置，DEBUG 默认详细输出，Release 不输出。
    public init(request: DataStreamRequest, session: Session = .default, logging: CryoLogConfiguration = .init()) {
        self.request = request
        self.session = session
        self.logging = logging
        if logging.level != .off { observe(logging) }
    }

    /// 主动取消底层传输，影响当前请求的全部消费者。
    public func cancel() { request.cancel() }

    private func observe(_ config: CryoLogConfiguration) {
        #if DEBUG
        request.responseStream { [weak request, started] chunk in
            if case .complete = chunk.event, let request {
                config.write(request, started: started)
            }
        }
        #endif
    }

    /// 启用脱敏调试日志。仅 DEBUG 输出元数据，不记录原始数据块和 cURL。
    /// - Returns: 当前流式请求。
    @discardableResult
    public func enableDebugLogging() -> Self {
        if logging.level == .off {
            var config = logging
            config.level = .metadata
            observe(config)
        }
        return self
    }

    /// 每个订阅独立分帧。最后一位消费者提前终止才取消共享请求。
    private func stream<T>(_ format: StreamFrames.Format,
                           transform: @escaping (Data, StreamFrames.Format) throws -> T) -> AsyncThrowingStream<T, Error> {
        let frames = StreamFrames(format)
        let queue = DispatchQueue(label: "CryoRequest.stream.decoder")
        return AsyncThrowingStream { [request, consumers, session] continuation in
            consumers.acquire()
            continuation.onTermination = { [weak request] reason in
                guard let request else { return }
                switch reason {
                case .finished(nil): consumers.release(request, cancelled: false)
                default: consumers.release(request, cancelled: true)
                }
            }
            request.responseStream(on: queue) { [weak request, session] chunk in
                _ = session
                guard let request, !frames.finished else { return }
                do {
                    if let status = request.response?.statusCode, !(200..<300).contains(status),
                       case .stream = chunk.event { return }
                    let data: Data?
                    switch chunk.event {
                    case .stream(.success(let bytes)): data = bytes
                    case .complete(let completion):
                        if let error = completion.error { throw error }
                        data = nil
                    }
                    try frames.consume(data, mime: request.response?.mimeType) { bytes, mode in
                        continuation.yield(try transform(bytes, mode))
                    }
                    if data == nil {
                        frames.finished = true
                        continuation.finish()
                    }
                } catch {
                    frames.finished = true
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    /// 返回原始网络块，无消息边界保证。
    public func dataStream() -> AsyncThrowingStream<Data, Error> {
        stream(.raw) { bytes, _ in bytes }
    }

    /// 根据 Content-Type 解码 SSE、完整 JSON 或逐行 JSON。
    public func jsonStream() -> AsyncThrowingStream<JSON, Error> {
        stream(.auto) { bytes, _ in try JSON(data: bytes) }
    }

    /// 按响应格式分帧，并转换为指定的 CryoJSONParseable 类型。
    public func modelStream<T: CryoJSONParseable>(_ type: T.Type) -> AsyncThrowingStream<T, Error> {
        stream(.auto) { bytes, _ in try Self.model(type, bytes) }
    }

    private static func model<T: CryoJSONParseable>(_ type: T.Type, _ data: Data) throws -> T {
        guard let model = try JSON(data: data).toModel(type) else {
            throw CryoFailure(kind: .decoding, message: "流式消息无法转换为模型")
        }
        return model
    }

    /// 解码 SSE、完整 JSON 或逐行 JSON。未知类型按逐行 JSON 处理。
    public func decodableStream<T: Decodable>(_ type: T.Type, decoder: JSONDecoder = JSONDecoder()) -> AsyncThrowingStream<T, Error> {
        stream(.auto) { bytes, _ in try decoder.decode(type, from: bytes) }
    }

    /// 强制按 LF 或 CRLF 分隔 JSON，正常结束时解析末尾无换行的记录。
    public func lineDelimitedDecodableStream<T: Decodable>(_ type: T.Type, decoder: JSONDecoder = JSONDecoder()) -> AsyncThrowingStream<T, Error> {
        stream(.lines) { bytes, _ in try decoder.decode(type, from: bytes) }
    }

    /// 消费单次 SSE 响应。忽略心跳，合并多行 data，丢弃未结束的事件块。
    /// - Returns: 按服务器顺序交付的消息文本流。超限或网络失败时抛出错误。
    /// - Note: 需要事件类型、游标与自动重连时使用 ``CryoSSEClient``。
    public func sseStream() -> AsyncThrowingStream<String, Error> {
        stream(.sse) { bytes, _ in String(decoding: bytes, as: UTF8.self) }
    }

    /// 将每个完整 SSE 事件的 data 转换为模型。
    /// - Parameter type: 目标模型类型。
    /// - Returns: 单次订阅的模型流，转换失败时终止。
    public func sseModelStream<T: CryoJSONParseable>(_ type: T.Type) -> AsyncThrowingStream<T, Error> {
        stream(.sse) { bytes, _ in try Self.model(type, bytes) }
    }

    /// 使用 JSONDecoder 解析每条完整 SSE 消息。
    /// - Parameters:
    ///   - type: 目标模型类型。
    ///   - decoder: 解码器，默认使用新的 JSONDecoder。
    /// - Returns: 单次订阅的模型流，解码失败时终止。
    public func sseDecodableStream<T: Decodable>(_ type: T.Type, decoder: JSONDecoder = JSONDecoder()) -> AsyncThrowingStream<T, Error> {
        stream(.sse) { bytes, _ in try decoder.decode(type, from: bytes) }
    }

    /// 收到数据后根据实际 MIME 类型选择分帧方式。
    public func autoDecodableStream<T: Decodable>(_ type: T.Type, decoder: JSONDecoder = JSONDecoder()) -> AsyncThrowingStream<T, Error> {
        decodableStream(type, decoder: decoder)
    }

    /// 收到数据后根据实际 MIME 类型选择分帧方式。
    public func autoModelStream<T: CryoJSONParseable>(_ type: T.Type) -> AsyncThrowingStream<T, Error> {
        modelStream(type)
    }

    /// 返回完整 SSE 文本、JSON 记录或未识别格式的原始数据块。
    public func asStreamDataItems() -> AsyncThrowingStream<CryoStreamDataItem, Error> {
        stream(.items) { data, format in
            switch format {
            case .sse: return .sseEvent(String(decoding: data, as: UTF8.self))
            case .raw: return .data(data)
            default: return .json(try JSON(data: data))
            }
        }
    }
}

/// 仅由单个订阅的串行队列访问。JSON 文档与 NDJSON 行的缓冲上限为 16 MiB。
private final class StreamFrames: @unchecked Sendable {
    enum Format { case raw, auto, items, sse, lines, document }
    private var mode: Format
    private var parser = SSEParser()
    private var buffer = Data()
    var finished = false

    init(_ mode: Format) { self.mode = mode }

    func consume(_ bytes: Data?, mime: String?, emit: (Data, Format) throws -> Void) throws {
        if mode == .auto || mode == .items {
            let type = mime?.lowercased() ?? ""
            if type == "text/event-stream" { mode = .sse }
            else if type == "application/json" || type.hasSuffix("+json") { mode = .document }
            else if type.contains("ndjson") || type.contains("jsonl") || mode == .auto { mode = .lines }
            else { mode = .raw }
        }
        switch mode {
        case .sse:
            guard let bytes else { return }
            for item in parser.consume(bytes) {
                switch item {
                case .event(let message): try emit(Data(message.data.utf8), mode)
                case .overflow: throw CryoFailure(kind: .decoding, message: "SSE 行或事件超过字节上限")
                default: break
                }
            }
        case .lines, .document:
            guard let bytes else { return try flush(emit) }
            for byte in bytes {
                if mode == .lines && byte == 10 { try flush(emit) }
                else {
                    guard buffer.count < 16 * 1024 * 1024 else {
                        throw CryoFailure(kind: .decoding, message: "JSON 记录超过 16 MiB")
                    }
                    buffer.append(byte)
                }
            }
        case .raw: if let bytes { try emit(bytes, mode) }
        default: break
        }
    }

    private func flush(_ emit: (Data, Format) throws -> Void) throws {
        defer { buffer.removeAll(keepingCapacity: true) }
        if buffer.contains(where: { ![9, 10, 13, 32].contains($0) }) { try emit(buffer, mode) }
    }
}

// MARK: - 通用流式数据项

/// CryoStreamDataItem
///
/// 封装流式数据块：支持原始Data、SwiftyJSON、模型、SSE事件、错误等类型的统一包装
public enum CryoStreamDataItem {
    case data(Data)
    case json(JSON)
    case model(any CryoJSONParseable)
    case decodable(any Decodable)
    /// 单个完整 SSE 消息的 data 文本，多行用 LF 连接。
    case sseEvent(String)
    case error(Error)

    /// 获取 Data 值
    public var dataValue: Data? {
        if case .data(let data) = self { return data }
        return nil
    }
    /// 获取 JSON 值
    public var jsonValue: JSON? {
        if case .json(let json) = self { return json }
        return nil
    }
    /// 获取模型值
    public var modelValue: (any CryoJSONParseable)? {
        if case .model(let model) = self { return model }
        return nil
    }
    /// 获取 Decodable 值
    public var decodableValue: (any Decodable)? {
        if case .decodable(let model) = self { return model }
        return nil
    }
    /// 获取 SSE 字符串
    public var sseValue: String? {
        if case .sseEvent(let event) = self { return event }
        return nil
    }
    /// 获取错误
    public var errorValue: Error? {
        if case .error(let error) = self { return error }
        return nil
    }
}

// MARK: - 控制管理

/// CryoStreamController
///
/// 用于管理和控制流式请求的控制器，支持随时启动、停止流消费任务。
/// 提供多种流回调启动方式：Data、JSON、Decodable、SSE 事件
public final class CryoStreamController {
    /// 关联的 CryoStreamResult
    public let streamResult: CryoStreamResult
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var generation = UUID()

    /// 当前是否有消费任务。并发调用启动方法只保留第一个订阅。
    public var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return task != nil
    }

    /// 初始化控制器。
    /// - Parameter streamResult: 控制器消费的单次请求。
    public init(streamResult: CryoStreamResult) { self.streamResult = streamResult }

    deinit { task?.cancel() }

    /// 启动原始数据消费，回调返回 false 时停止消费。
    public func startDataStream(onData: @escaping (Data) -> Bool) {
        start({ $0.dataStream() }, receive: onData)
    }

    /// 启动 JSON 消费，回调返回 false 时停止消费。
    public func startJSONStream(onJSON: @escaping (JSON) -> Bool) {
        start({ $0.jsonStream() }, receive: onJSON)
    }

    /// 启动模型消费，回调返回 false 时停止消费。
    public func startDecodableStream<T: Decodable>(_ type: T.Type, onModel: @escaping (T) -> Bool) {
        start({ $0.decodableStream(type) }, receive: onModel)
    }

    /// 启动单次 SSE 消费，没有自动重连。
    /// - Parameter onEvent: 每次接收一个完整事件的 data，返回 false 停止消费。
    public func startSSEStream(onEvent: @escaping (String) -> Bool) {
        start({ $0.sseStream() }, receive: onEvent)
    }

    private func start<T>(_ makeStream: (CryoStreamResult) -> AsyncThrowingStream<T, Error>,
                          receive: @escaping (T) -> Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard task == nil else { return }
        let id = UUID()
        generation = id
        let stream = makeStream(streamResult)
        task = Task { [weak self] in
            defer { self?.finished(id) }
            do {
                for try await item in stream {
                    if Task.isCancelled || !receive(item) { break }
                }
            } catch {
                // 需要处理传输或解码错误时使用对应的 AsyncThrowingStream。
            }
        }
    }

    private func finished(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if id == generation { task = nil }
    }

    /// 停止当前订阅，最后一位消费者离开时取消网络请求。
    public func stop() {
        lock.lock()
        let current = task
        task = nil
        lock.unlock()
        current?.cancel()
    }
}
