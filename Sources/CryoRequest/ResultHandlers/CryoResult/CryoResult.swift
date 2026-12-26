import Foundation
import SwiftyJSON
import Alamofire

// MARK: - CryoResult 核心功能

/// `CryoResult` 封装了 Alamofire 的数据请求处理功能，支持同步与异步响应回调、模型解码、拦截器集成等能力。
///
/// 常用于链式响应处理，支持 JSON、模型、模型数组等多种格式，便于统一管理请求响应逻辑。
///
/// ### 使用示例
/// ```swift
/// cryoRequest.request(model)
///     .rawJSON { json in ... }
///     .rawModel(User.self) { user in ... }
///     .model(User.self) { user in ... }
/// ```
public struct CryoResult: Sendable {
    /// Alamofire 请求对象
    public let request: DataRequest
    let consumers = RequestConsumers()
    private let session: Session
    private let logging: CryoLogConfiguration
    private let started = ProcessInfo.processInfo.systemUptime
    /// 请求拦截器 (可选)
    let interceptor: CryoRequestIntercepting?
    /// 请求首次适配时的认证会话上下文。
    let authenticationContext: RequestAuthenticationContext?

    /// 初始化
    /// - Parameters:
    ///   - request: 数据请求对象
    ///   - interceptor: 拦截器
    ///   - authenticationContext: 可选认证会话上下文。
    init(
        request: DataRequest,
        session: Session = .default, logging: CryoLogConfiguration = .init(),
        interceptor: CryoRequestIntercepting? = nil,
        authenticationContext: RequestAuthenticationContext? = nil
    ){
        self.request = request
        self.session = session
        self.logging = logging
        self.interceptor = interceptor
        self.authenticationContext = authenticationContext
    }

    /// 每个读取操作以最终解析结果记一条日志。展示原始响应，避免丢失包装层中的字段名。
    func logResult(_ failure: CryoFailure? = nil, model: Any.Type? = nil, path: String? = nil) {
        #if DEBUG
        guard logging.level != .off else { return }
        let bound = interceptor as? SessionInterceptor
        logging.write(request, started: started, data: request.data, failure: failure,
                      model: model.map { String(describing: $0) }, path: path,
                      expired: bound?.didInvalidate == true && failure.map { bound?.matches($0) == true } == true,
                      refreshed: authenticationContext?.didRefresh == true)
        #endif
    }
}

// MARK: - 上传进度

extension CryoResult {
    /// 上传进度回调
    /// - Parameter progress: 进度闭包（0~1）
    /// - Returns: self
    @discardableResult
    public func progress(_ progress: @escaping (Double) -> Void) -> Self {
        request.uploadProgress { uploadProgress in
            progress(uploadProgress.fractionCompleted)
        }
        return self
    }
}

// MARK: - 错误统一处理协议

/// `CryoError` 统一错误协议，所有网络相关错误均实现该协议，便于统一处理
public protocol CryoError: Error {
    var localizedDescription: String { get }
}

extension AFError: CryoError {}
extension DecodingError: CryoError {}

/// 通用错误包装器，适配任意 Error
struct GenericCryoError: CryoError {
    let underlyingError: Error
    var localizedDescription: String { underlyingError.localizedDescription }
    init(_ error: Error) { self.underlyingError = error }
}

// MARK: - 直接获取处理(完整数据,不走拦截器)

extension CryoResult {
    /// 响应为原始 Data
    /// - Parameters:
    ///   - success: 成功回调（Data）
    ///   - failed: 失败回调（CryoError）
    /// - Returns: self
    @discardableResult
    public func rawData(
        success: @escaping (Data) -> Void,
        failed: @escaping (CryoError) -> Void = { _ in }
    ) -> Self {
        readRaw({ $0 }, success: success, failed: failed)
        return self
    }

    /// 响应为 SwiftyJSON
    /// - Parameters:
    ///   - success: 成功回调
    ///   - failed: 失败回调
    /// - Returns: self
    @discardableResult
    public func rawJSON(
        success: @escaping (JSON) -> Void,
        failed: @escaping (CryoError) -> Void = { _ in }
    ) -> Self {
        readRaw({ try JSON(data: $0) }, success: success, failed: failed)
        return self
    }

    /// 响应为单模型解码
    /// - Parameters:
    ///   - type: 模型类型
    ///   - success: 成功回调
    ///   - failed: 失败回调
    /// - Returns: self
    @discardableResult
    public func rawModel<T: Decodable>(
        _ type: T.Type,
        success: @escaping (T) -> Void,
        failed: @escaping (CryoError) -> Void = { _ in }
    ) -> Self {
        readRaw({ try JSONDecoder().decode(T.self, from: $0) }, success: success, failed: failed)
        return self
    }

    /// 响应为模型数组解码
    /// - Parameters:
    ///   - type: 模型类型
    ///   - success: 成功回调
    ///   - failed: 失败回调
    /// - Returns: self
    @discardableResult
    public func rawModels<T: Decodable>(
        _ type: T.Type,
        success: @escaping ([T]) -> Void,
        failed: @escaping (CryoError) -> Void = { _ in }
    ) -> Self {
        readRaw({ try JSONDecoder().decode([T].self, from: $0) }, success: success, failed: failed)
        return self
    }
}

// MARK: - 从拦截器获取数据

extension CryoResult {
    var interceptorRequiredMessage: String {
        "未配置响应处理器，请使用 rawData() 读取原始数据"
    }

    /// 统一分发最终失败。
    ///
    /// 先分发给错误处理器，再调用局部回调。主执行器上的会话失效通知可能稍后到达。
    /// - Parameters:
    ///   - failure: 已标准化的统一失败信息。
    ///   - request: 发生失败的 URL 请求。
    ///   - model: 解码目标类型。
    ///   - path: 从业务数据选择节点的路径。
    ///   - localFailure: 当前请求的可选局部失败回调。
    func emitFailure(
        _ failure: CryoFailure,
        request: URLRequest?,
        model: Any.Type? = nil, path: String? = nil,
        localFailure: @escaping (CryoFailure) -> Void
    ) {
        let enrichedFailure = failure.attachingAuthenticationRevision(
            authenticationContext?.revision
        )
        if let bound = interceptor as? SessionInterceptor, enrichedFailure.kind == .business {
            bound.handleFailure(enrichedFailure, request: request) { self.logResult(enrichedFailure) }
        } else {
            (interceptor as? CryoFailureHandling)?.handleFailure(enrichedFailure, request: request)
            logResult(enrichedFailure, model: model, path: path)
        }
        localFailure(enrichedFailure)
    }

    /// 复用适配器已解析的最终 HTTP 失败，避免重复执行错误提取闭包。
    func emitRecordedHTTPFailure(_ response: AFDataResponse<Data?>, localFailure: (CryoFailure) -> Void) -> Bool {
        guard let recorded = authenticationContext?.recordedHTTPFailure(status: response.response?.statusCode),
              response.error?.isExplicitlyCancelledError != true else { return false }
        if !recorded.consumed {
            (interceptor as? CryoFailureHandling)?.handleFailure(recorded.failure, request: response.request)
        }
        logResult(recorded.failure)
        localFailure(recorded.failure)
        return true
    }

    /// 统一执行拦截器响应、数据转换和失败分发。
    /// - Parameters:
    ///   - path: 解码路径，便于定位数组中的错误字段。
    ///   - completeData: 是否使用拦截器的完整响应体处理方式。
    ///   - transform: 将拦截器返回的 `Data` 转换为目标类型。
    ///   - transformErrorMessage: 为转换错误生成对外文案。
    ///   - success: 转换成功回调。
    ///   - failure: 当前请求的可选局部失败回调。
    func handleInterceptedResponse<T>(
        completeData: Bool,
        path: String? = nil,
        transform: @escaping (Data) throws -> T,
        transformErrorMessage: @escaping (Error) -> String,
        success: @escaping (T) -> Void,
        failure: @escaping (CryoFailure) -> Void
    ) {
        consumers.retainCallback()
        request.response { response in
            if self.emitRecordedHTTPFailure(response, localFailure: failure) { return }
            let originalData = response.data
            let urlRequest = response.request ?? self.request.request

            guard let interceptor = self.interceptor else {
                let missingFailure = CryoFailure(
                    kind: .interceptorMissing,
                    message: self.interceptorRequiredMessage,
                    statusCode: response.response?.statusCode,
                    responseData: originalData
                )
                self.emitFailure(missingFailure, request: urlRequest, model: T.self, path: path, localFailure: failure)
                return
            }

            let result = completeData
                ? interceptor.interceptResponseWithCompleteData(response)
                : interceptor.interceptResponse(response)

            switch result {
            case .success(let data):
                do {
                    let value = try transform(data)
                    self.logResult()
                    success(value)
                } catch {
                    let errorMessage = transformErrorMessage(error)
                    let decodingFailure = CryoFailure(
                        kind: .decoding,
                        message: errorMessage,
                        statusCode: response.response?.statusCode,
                        responseData: data,
                        underlyingError: error
                    )
                    self.emitFailure(decodingFailure, request: urlRequest, model: T.self, path: path, localFailure: failure)
                }
            case .failure(let error):
                let standardizedFailure = CryoFailure.wrapping(
                    error,
                    response: response.response,
                    responseData: originalData
                )
                self.emitFailure(standardizedFailure, request: urlRequest, model: T.self, path: path, localFailure: failure)
            }
        }
    }

    /// 拦截器响应完整数据并解码模型，失败时返回统一失败信息。
    /// - Parameters:
    ///   - type: 完整响应体对应的目标模型类型。
    ///   - success: 模型解码成功回调。
    ///   - failure: 当前请求的可选统一失败回调。静默模式也会收到。
    @discardableResult
    public func fullModel<T: Decodable>(
        _ type: T.Type,
        success: @escaping (T) -> Void,
        failure: @escaping (CryoFailure) -> Void = { _ in }
    ) -> Self {
        handleInterceptedResponse(
            completeData: true,
            transform: { try JSONDecoder().decode(T.self, from: $0) },
            transformErrorMessage: { "DataToModel失败: \($0.localizedDescription)" },
            success: success,
            failure: failure
        )
        return self
    }

    /// 拦截器响应完整数据并解析 SwiftyJSON，失败时返回统一失败信息。
    /// - Parameters:
    ///   - success: JSON 解析成功回调。
    ///   - failure: 当前请求的可选统一失败回调。静默模式也会收到。
    @discardableResult
    public func fullJSON(
        success: @escaping (JSON) -> Void,
        failure: @escaping (CryoFailure) -> Void = { _ in }
    ) -> Self {
        handleInterceptedResponse(
            completeData: true,
            transform: { try JSON(data: $0) },
            transformErrorMessage: { "JSON解析失败: \($0.localizedDescription)" },
            success: success,
            failure: failure
        )
        return self
    }

}

// MARK: - 辅助功能

extension CryoResult {
    /// HTTP 校验完成后执行原文转换。转换失败只走原文错误回调。
    func readRaw<T>(_ transform: @escaping (Data) throws -> T, success: @escaping (T) -> Void,
                    failed: @escaping (CryoError) -> Void) {
        consumers.retainCallback()
        request.responseData { response in
            do {
                let value = try transform(response.result.get())
                self.logResult()
                success(value)
            } catch {
                let failure = CryoFailure.wrapping(error, response: response.response, responseData: response.data,
                                                  preferredKind: response.error == nil ? .decoding : nil)
                self.logResult(failure, model: T.self)
                failed((error as? CryoError) ?? GenericCryoError(error))
            }
        }
    }

    /// 复用回调版的转换逻辑和日志时机。
    func readRawAsync<T>(_ transform: @escaping (Data) throws -> T) async throws -> T {
        try await awaitResponse { continuation in
            readRaw(transform, success: { continuation.yield($0) }, failed: { continuation.finish(throwing: $0) })
        }
    }
}

extension CryoResult {
    /// 读取完整响应体，跳过业务判断和提取。HTTP 或解码失败时抛错。
    public func rawData() async throws -> Data {
        try await readRawAsync { $0 }
    }

    /// 读取完整响应体，跳过业务判断和提取。HTTP 或解码失败时抛错。
    public func rawJSON() async throws -> JSON {
        try await readRawAsync { try JSON(data: $0) }
    }

    /// 读取完整响应体，跳过业务判断和提取。HTTP 或解码失败时抛错。
    public func rawModel<T: Decodable>(_ type: T.Type) async throws -> T {
        try await readRawAsync { try JSONDecoder().decode(T.self, from: $0) }
    }

    /// 读取完整响应体，跳过业务判断和提取。HTTP 或解码失败时抛错。
    public func rawModels<T: Decodable>(_ type: T.Type) async throws -> [T] {
        try await readRawAsync { try JSONDecoder().decode([T].self, from: $0) }
    }
}

// MARK: - 拦截器处理 Async 扩展

extension CryoResult {
    /// 异步拦截器获取完整数据模型
    /// - Parameter type: 模型类型(Decodable)
    /// - Returns: 解码后的模型
    public func fullModel<T: Decodable>(_ type: T.Type) async throws -> T {
        return try await awaitResponse { continuation in
            fullModel(type, success: { model in
                continuation.yield(model)
            }, failure: { failure in
                continuation.finish(throwing: failure)
            })
        }
    }

    /// 异步拦截器获取完整 SwiftyJSON
    /// 
    /// - Returns: JSON
    public func fullJSON() async throws -> JSON {
        return try await awaitResponse { continuation in
            fullJSON(success: { json in
                continuation.yield(json)
            }, failure: { failure in
                continuation.finish(throwing: failure)
            })
        }
    }

}
