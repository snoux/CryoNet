import Foundation
import SwiftyJSON
import Alamofire

// MARK: - SwiftyJSON 模型转换扩展（同步回调）

/// CryoResult + SwiftyJSON模型转换扩展
///
/// 提供基于 SwiftyJSON 的模型与模型数组的同步回调方式（支持可选 keyPath 与自定义解析）
///
/// ### 使用示例
/// ```swift
/// result.responseJSONModel(type: User.self) { user in
///     // 成功回调
/// }
/// ```
public extension CryoResult {

    /// 响应为 SwiftyJSON 对象，并直接转换为模型
    ///
    /// - Parameters:
    ///   - type: 模型类型，需实现 JSONParseable 协议
    ///   - keyPath: 可选，单个字面字段名（不拆分点号），若为 nil 则用整个 JSON
    ///   - success: 成功回调，返回模型
    ///   - failed: 失败回调，返回 CryoError
    /// - Returns: CryoResult
    @discardableResult
    func responseJSONModel<T: JSONParseable>(
        type: T.Type,
        keyPath: String? = nil,
        success: @escaping (T) -> Void,
        failed: @escaping (CryoError) -> Void = { _ in }
    ) -> CryoResult {
        responseJSON { json in
            if let model = json.toModel(type, keyPath: keyPath) {
                success(model)
            } else {
                let error = AFError.responseSerializationFailed(
                    reason: .decodingFailed(
                        error: NSError(
                            domain: "JSONModelError",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "SwiftyJSON转换模型失败"]
                        )
                    )
                )
                failed(error)
            }
        } failed: { error in
            failed(error)
        }
        return self
    }

    /// 响应为 SwiftyJSON 对象，并使用自定义闭包解析为模型
    ///
    /// - Parameters:
    ///   - parser: 自定义解析闭包
    ///   - success: 成功回调，返回模型
    ///   - failed: 失败回调，返回 CryoError
    /// - Returns: CryoResult
    @discardableResult
    func responseJSONModel<T>(
        parser: @escaping (JSON) -> T?,
        success: @escaping (T) -> Void,
        failed: @escaping (CryoError) -> Void = { _ in }
    ) -> CryoResult {
        responseJSON { json in
            if let model = json.toModel(parser: parser) {
                success(model)
            } else {
                let error = AFError.responseSerializationFailed(
                    reason: .decodingFailed(
                        error: NSError(
                            domain: "JSONModelError",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "SwiftyJSON自定义解析模型失败"]
                        )
                    )
                )
                failed(error)
            }
        } failed: { error in
            failed(error)
        }
        return self
    }

    /// 响应为 SwiftyJSON 对象，并直接转换为模型数组
    ///
    /// - Parameters:
    ///   - type: 模型类型，需实现 JSONParseable 协议
    ///   - keyPath: 可选，单个字面字段名（不拆分点号）
    ///   - success: 成功回调，返回模型数组
    ///   - failed: 失败回调
    /// - Returns: CryoResult
    @discardableResult
    func responseJSONModelArray<T: JSONParseable>(
        type: T.Type,
        keyPath: String? = nil,
        success: @escaping ([T]) -> Void,
        failed: @escaping (CryoError) -> Void = { _ in }
    ) -> CryoResult {
        responseJSON { json in
            let modelArray = json.toModelArray(type, keyPath: keyPath)
            success(modelArray)
        } failed: { error in
            failed(error)
        }
        return self
    }

    /// 响应为 SwiftyJSON 对象，并用自定义闭包解析为模型数组
    ///
    /// - Parameters:
    ///   - keyPath: 可选，单个字面字段名（不拆分点号）
    ///   - parser: 自定义解析闭包
    ///   - success: 成功回调
    ///   - failed: 失败回调
    /// - Returns: CryoResult
    @discardableResult
    func responseJSONModelArray<T>(
        keyPath: String? = nil,
        parser: @escaping (JSON) -> T?,
        success: @escaping ([T]) -> Void,
        failed: @escaping (CryoError) -> Void = { _ in }
    ) -> CryoResult {
        responseJSON { json in
            let modelArray = json.toModelArray(keyPath: keyPath, parser: parser)
            success(modelArray)
        } failed: { error in
            failed(error)
        }
        return self
    }
}

// MARK: - SwiftyJSON 拦截器模型转换扩展（同步回调）

/// CryoResult + SwiftyJSON拦截器模型转换扩展
///
/// 支持结合拦截器方式下的 SwiftyJSON 转模型（含 keyPath 或自定义闭包）
///
/// ### 使用示例
/// ```swift
/// result.interceptJSONModel(type: User.self) { user in }
/// ```
public extension CryoResult {

    /// 从拦截器获取 SwiftyJSON 对象并转换为模型，失败时返回统一失败信息。
    ///
    /// - Parameters:
    ///   - type: 模型类型，需实现 `JSONParseable` 和 `Sendable`。
    ///   - keyPath: 在 extractData 输出中读取单个字面字段名。nil 使用业务根节点。多层路径请使用 interceptJSON(keyPath:)。
    ///   - success: 模型解析成功回调。
    ///   - failure: 当前请求的统一失败回调；全局 `handleFailure` 会先执行。
    /// - Returns: 当前 `CryoResult`，可继续链式调用。
    @discardableResult
    func interceptJSONModel<T: JSONParseable & Sendable>(
        type: T.Type,
        keyPath: String? = nil,
        success: @escaping (T) -> Void,
        failure: @escaping (CryoFailure) -> Void = { _ in }
    ) -> CryoResult {
        interceptJSONValue(
            transform: { json in
                guard let model = json.toModel(type, keyPath: keyPath) else {
                    throw NSError(
                        domain: "JSONModelError",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "SwiftyJSON转换模型失败，keyPath: \(keyPath ?? "nil")"]
                    )
                }
                return model
            },
            success: success,
            failure: failure
        )
    }

    /// 从拦截器获取 SwiftyJSON 对象，使用自定义闭包转换为模型并返回统一失败信息。
    ///
    /// - Parameters:
    ///   - parser: 将 JSON 转换为模型的自定义闭包。
    ///   - success: 模型解析成功回调。
    ///   - failure: 当前请求的统一失败回调；全局 `handleFailure` 会先执行。
    /// - Returns: 当前 `CryoResult`，可继续链式调用。
    @discardableResult
    func interceptJSONModel<T>(
        parser: @escaping (JSON) -> T?,
        success: @escaping (T) -> Void,
        failure: @escaping (CryoFailure) -> Void = { _ in }
    ) -> CryoResult {
        interceptJSONValue(
            transform: { json in
                guard let model = json.toModel(parser: parser) else {
                    throw NSError(
                        domain: "JSONModelError",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "SwiftyJSON自定义解析模型失败"]
                    )
                }
                return model
            },
            success: success,
            failure: failure
        )
    }

    /// 从拦截器获取 SwiftyJSON 对象并转换为模型数组，失败时返回统一失败信息。
    ///
    /// - Parameters:
    ///   - type: 数组元素类型，需实现 `JSONParseable` 和 `Sendable`。
    ///   - keyPath: 在 extractData 输出中读取单个字面字段名。nil 使用业务根节点。多层路径请使用 interceptJSON(keyPath:)。
    ///   - success: 模型数组解析成功回调。
    ///   - failure: 当前请求的统一失败回调；全局 `handleFailure` 会先执行。
    /// - Returns: 当前 `CryoResult`，可继续链式调用。
    @discardableResult
    func interceptJSONModelArray<T: JSONParseable & Sendable>(
        type: T.Type,
        keyPath: String? = nil,
        success: @escaping ([T]) -> Void,
        failure: @escaping (CryoFailure) -> Void = { _ in }
    ) -> CryoResult {
        interceptJSONValue(
            transform: { $0.toModelArray(type, keyPath: keyPath) },
            success: success,
            failure: failure
        )
    }

    /// 从拦截器获取 SwiftyJSON 对象，使用自定义闭包转换为数组并返回统一失败信息。
    ///
    /// - Parameters:
    ///   - keyPath: 在 extractData 输出中读取单个字面字段名。nil 使用业务根节点。多层路径请使用 interceptJSON(keyPath:)。
    ///   - parser: 将单个 JSON 元素转换为模型的自定义闭包。
    ///   - success: 模型数组解析成功回调。
    ///   - failure: 当前请求的统一失败回调；全局 `handleFailure` 会先执行。
    /// - Returns: 当前 `CryoResult`，可继续链式调用。
    @discardableResult
    func interceptJSONModelArray<T>(
        keyPath: String? = nil,
        parser: @escaping (JSON) -> T?,
        success: @escaping ([T]) -> Void,
        failure: @escaping (CryoFailure) -> Void = { _ in }
    ) -> CryoResult {
        interceptJSONValue(
            transform: { $0.toModelArray(keyPath: keyPath, parser: parser) },
            success: success,
            failure: failure
        )
    }

    /// 执行拦截后的 SwiftyJSON 转换，并将所有失败统一为 `CryoFailure`。
    private func interceptJSONValue<T>(
        transform: @escaping (JSON) throws -> T,
        success: @escaping (T) -> Void,
        failure: @escaping (CryoFailure) -> Void
    ) -> CryoResult {
        consumers.retainCallback()
        request.response { response in
            self.debugRequestLog(response.data)
            if self.emitRecordedHTTPFailure(response, localFailure: failure) { return }
            let originalData = response.data

            guard let interceptor = self.interceptor else {
                let missingFailure = CryoFailure(
                    kind: .interceptorMissing,
                    message: self.interceptorRequiredMessage,
                    responseData: originalData
                )
                self.emitFailure(missingFailure, request: response.request, localFailure: failure)
                return
            }

            switch interceptor.interceptResponse(response) {
            case .success(let data):
                do {
                    let value = try transform(JSON(data: data))
                    success(value)
                } catch {
                    let standardizedFailure = CryoFailure.wrapping(
                        error,
                        response: response.response,
                        responseData: data,
                        preferredKind: .decoding
                    )
                    self.emitFailure(standardizedFailure, request: response.request, localFailure: failure)
                }
            case .failure(let error):
                let standardizedFailure = CryoFailure.wrapping(
                    error,
                    response: response.response,
                    responseData: originalData
                )
                self.emitFailure(standardizedFailure, request: response.request, localFailure: failure)
            }
        }
        return self
    }
}

// MARK: - SwiftyJSON 模型转换扩展（Async）

/// CryoResult + SwiftyJSON模型转换异步扩展
///
/// 提供 await/async 风格的 SwiftyJSON 转模型（含 keyPath、自定义闭包、拦截器）
///
/// ### 使用示例
/// ```swift
/// let user = try await result.responseJSONModelAsync(User.self)
/// let users = try await result.interceptJSONModelArrayAsync(User.self)
/// ```
public extension CryoResult {

    /// await 方式，SwiftyJSON -> 单模型
    ///
    /// - Parameters:
    ///   - type: 模型类型
    ///   - keyPath: 可选，单个字面字段名（不拆分点号）
    /// - Throws: 转换失败时抛出异常
    /// - Returns: 解码后的模型
    func responseJSONModelAsync<T: JSONParseable>(_ type: T.Type, keyPath: String? = nil) async throws -> T {
        let json = try await responseJSONAsync()
        guard let model = json.toModel(type, keyPath: keyPath) else {
            throw AFError.responseSerializationFailed(
                reason: .decodingFailed(
                    error: NSError(
                        domain: "JSONModelError",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "SwiftyJSON转换模型失败"]
                    )
                )
            )
        }
        return model
    }

    /// await 方式，SwiftyJSON -> 单模型，支持自定义闭包
    ///
    /// - Parameters:
    ///   - parser: 自定义解析闭包
    /// - Throws: 转换失败时抛出异常
    /// - Returns: 解码后的模型
    func responseJSONModelAsync<T>(parser: @escaping (JSON) -> T?) async throws -> T {
        let json = try await responseJSONAsync()
        guard let model = json.toModel(parser: parser) else {
            throw AFError.responseSerializationFailed(
                reason: .decodingFailed(
                    error: NSError(
                        domain: "JSONModelError",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "SwiftyJSON自定义解析模型失败"]
                    )
                )
            )
        }
        return model
    }

    /// await 方式，SwiftyJSON -> 模型数组
    ///
    /// - Parameters:
    ///   - type: 模型类型
    ///   - keyPath: 可选，单个字面字段名（不拆分点号）
    /// - Returns: 模型数组
    func responseJSONModelArrayAsync<T: JSONParseable>(_ type: T.Type, keyPath: String? = nil) async throws -> [T] {
        let json = try await responseJSONAsync()
        return json.toModelArray(type, keyPath: keyPath)
    }

    /// await 方式，SwiftyJSON -> 模型数组，支持自定义闭包
    ///
    /// - Parameters:
    ///   - keyPath: 可选，单个字面字段名（不拆分点号）
    ///   - parser: 自定义解析闭包
    /// - Returns: 模型数组
    func responseJSONModelArrayAsync<T>(keyPath: String? = nil, parser: @escaping (JSON) -> T?) async throws -> [T] {
        let json = try await responseJSONAsync()
        return json.toModelArray(keyPath: keyPath, parser: parser)
    }

    /// await 方式，拦截器+SwiftyJSON -> 单模型
    ///
    /// - Parameters:
    ///   - type: 模型类型
    ///   - keyPath: 可选，单个字面字段名（不拆分点号）
    /// - Throws: `CryoFailure`，包含 HTTP、业务、网络或解析失败的结构化信息。
    /// - Returns: 模型
    func interceptJSONModelAsync<T: JSONParseable>(_ type: T.Type, keyPath: String? = nil) async throws -> T {
        try await awaitResponse { continuation in
            interceptJSONModel(type: type, keyPath: keyPath) { model in
                continuation.yield(model)
            } failure: { failure in
                continuation.finish(throwing: failure)
            }
        }
    }

    /// await 方式，拦截器+SwiftyJSON+自定义闭包 -> 单模型
    ///
    /// - Parameters:
    ///   - parser: 自定义解析闭包
    /// - Throws: `CryoFailure`，包含 HTTP、业务、网络或解析失败的结构化信息。
    /// - Returns: 模型
    func interceptJSONModelAsync<T>(parser: @escaping (JSON) -> T?) async throws -> T {
        try await awaitResponse { continuation in
            interceptJSONModel(parser: parser) { model in
                continuation.yield(model)
            } failure: { failure in
                continuation.finish(throwing: failure)
            }
        }
    }

    /// await 方式，拦截器+SwiftyJSON -> 模型数组
    ///
    /// - Parameters:
    ///   - type: 模型类型
    ///   - keyPath: 可选，单个字面字段名（不拆分点号）
    /// - Throws: `CryoFailure`，包含 HTTP、业务、网络或解析失败的结构化信息。
    /// - Returns: 模型数组
    func interceptJSONModelArrayAsync<T: JSONParseable>(_ type: T.Type, keyPath: String? = nil) async throws -> [T] {
        try await awaitResponse { continuation in
            interceptJSONModelArray(type: type, keyPath: keyPath) { arr in
                continuation.yield(arr)
            } failure: { failure in
                continuation.finish(throwing: failure)
            }
        }
    }

    /// await 方式，拦截器+SwiftyJSON+自定义闭包 -> 模型数组
    ///
    /// - Parameters:
    ///   - keyPath: 可选，单个字面字段名（不拆分点号）
    ///   - parser: 自定义解析闭包
    /// - Throws: `CryoFailure`，包含 HTTP、业务、网络或解析失败的结构化信息。
    /// - Returns: 模型数组
    func interceptJSONModelArrayAsync<T>(keyPath: String? = nil, parser: @escaping (JSON) -> T?) async throws -> [T] {
        try await awaitResponse { continuation in
            interceptJSONModelArray(keyPath: keyPath, parser: parser) { arr in
                continuation.yield(arr)
            } failure: { failure in
                continuation.finish(throwing: failure)
            }
        }
    }
}
