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

    /// 只传递原始响应给统一脱敏器，避免在解析失败时打印错误中的敏感值。
    func debugRequestLog(_ data: Data?) {
        logging.write(request, started: started, data: data)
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
        handleResponse { response in
            switch response.result {
            case .success(let data):
                success(data)
            case .failure(let error):
                failed(error)
            }
        }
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
        handleResponse { response in
            switch response.result {
            case .success(let data):
                do {
                    let json = try JSON(data: data)
                    success(json)
                } catch {
                    let jsonError = GenericCryoError(error)
                    failed(jsonError)
                }
            case .failure(let error):
                failed(error)
            }
        }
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
        handleResponse { response in
            switch response.result {
            case .success(let data):
                do {
                    let model = try JSONDecoder().decode(T.self, from: data)
                    success(model)
                } catch let error as DecodingError {
                    failed(error)
                } catch {
                    let genericError = GenericCryoError(error)
                    failed(genericError)
                }
            case .failure(let error):
                failed(error)
            }
        }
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
        handleResponse { response in
            switch response.result {
            case .success(let data):
                do {
                    let modelArray = try JSONDecoder().decode([T].self, from: data)
                    success(modelArray)
                } catch let error as DecodingError {
                    failed(error)
                } catch {
                    let genericError = GenericCryoError(error)
                    failed(genericError)
                }
            case .failure(let error):
                failed(error)
            }
        }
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
    ///   - localFailure: 当前请求的可选局部失败回调。
    func emitFailure(
        _ failure: CryoFailure,
        request: URLRequest?,
        localFailure: @escaping (CryoFailure) -> Void
    ) {
        let enrichedFailure = failure.attachingAuthenticationRevision(
            authenticationContext?.revision
        )
        (interceptor as? CryoFailureHandling)?.handleFailure(enrichedFailure, request: request)
        localFailure(enrichedFailure)
    }

    /// 复用适配器已解析的最终 HTTP 失败，避免重复执行错误提取闭包。
    func emitRecordedHTTPFailure(_ response: AFDataResponse<Data?>, localFailure: (CryoFailure) -> Void) -> Bool {
        guard let recorded = authenticationContext?.recordedHTTPFailure(status: response.response?.statusCode),
              response.error?.isExplicitlyCancelledError != true else { return false }
        if !recorded.consumed {
            (interceptor as? CryoFailureHandling)?.handleFailure(recorded.failure, request: response.request)
        }
        localFailure(recorded.failure)
        return true
    }

    /// 统一执行拦截器响应、数据转换和失败分发。
    /// - Parameters:
    ///   - completeData: 是否使用拦截器的完整响应体处理方式。
    ///   - transform: 将拦截器返回的 `Data` 转换为目标类型。
    ///   - transformErrorMessage: 为转换错误生成对外文案。
    ///   - success: 转换成功回调。
    ///   - failure: 当前请求的可选局部失败回调。
    func handleInterceptedResponse<T>(
        completeData: Bool,
        transform: @escaping (Data) throws -> T,
        transformErrorMessage: @escaping (Error) -> String,
        success: @escaping (T) -> Void,
        failure: @escaping (CryoFailure) -> Void
    ) {
        consumers.retainCallback()
        request.response { response in
            self.debugRequestLog(response.data)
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
                self.emitFailure(missingFailure, request: urlRequest, localFailure: failure)
                return
            }

            let result = completeData
                ? interceptor.interceptResponseWithCompleteData(response)
                : interceptor.interceptResponse(response)

            switch result {
            case .success(let data):
                do {
                    let value = try transform(data)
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
                    self.emitFailure(decodingFailure, request: urlRequest, localFailure: failure)
                }
            case .failure(let error):
                let standardizedFailure = CryoFailure.wrapping(
                    error,
                    response: response.response,
                    responseData: originalData
                )
                self.emitFailure(standardizedFailure, request: urlRequest, localFailure: failure)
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
    /// 处理响应回调，封装 responseData
    /// - Parameter completion: 回调闭包
    private func handleResponse(
        completion: @escaping (AFDataResponse<Data>) -> Void
    ) {
        consumers.retainCallback()
        request.responseData { response in
            self.debugRequestLog(response.data)
            completion(response)
        }
    }
}

// MARK: - 直接处理数据 Async 扩展

extension CryoResult {
    /// 异步获取原始 Data 数据
    /// - Returns: Data
    public func rawData() async throws -> Data {
        return try await awaitResponse { continuation in
            rawData { data in
                continuation.yield(data)
            } failed: { error in
                continuation.finish(throwing: error)
            }
        }
    }

    /// 异步获取 SwiftyJSON 对象
    /// - Returns: JSON
    public func rawJSON() async throws -> JSON {
        let data = try await rawData()
        do {
            return try JSON(data: data)
        } catch {
            throw GenericCryoError(error)
        }
    }

    /// 异步解码模型
    /// - Parameter type: 模型类型
    /// - Returns: 解码后的模型
    public func rawModel<T: Decodable>(_ type: T.Type) async throws -> T {
        let data = try await rawData()
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch let decodingError as DecodingError {
            throw decodingError
        } catch {
            throw GenericCryoError(error)
        }
    }

    /// 异步解码模型数组
    /// - Parameter type: 模型类型
    /// - Returns: 解码后的模型数组
    public func rawModels<T: Decodable>(_ type: T.Type) async throws -> [T] {
        let data = try await rawData()
        do {
            return try JSONDecoder().decode([T].self, from: data)
        } catch let decodingError as DecodingError {
            throw decodingError
        } catch {
            throw GenericCryoError(error)
        }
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
