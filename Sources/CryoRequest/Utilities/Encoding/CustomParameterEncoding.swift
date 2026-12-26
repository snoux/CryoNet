import Foundation
import Alamofire


// MARK: - 自定义 ParameterEncoding

/// `CryoCustomParameterEncoding` 允许您定义和使用自定义的参数编码逻辑。
///
/// 此结构体遵循 Alamofire 的 `ParameterEncoding` 协议，使得您可以将任何自定义的参数编码行为
/// 集成到 Alamofire 的请求流程中。这对于处理非标准或特定于业务的请求体格式非常有用。
///
/// 一般请求请直接使用 ``CryoParameterEncoding``。
public struct CryoCustomParameterEncoding: ParameterEncoding {
    /// 编码闭包，定义了如何将 `URLRequestConvertible` 和 `Parameters` 转换为 `URLRequest`。
    private let encodingClosure: @Sendable (any URLRequestConvertible, Parameters?) throws -> URLRequest

    /// 初始化 `CryoCustomParameterEncoding` 实例。
    ///
    /// - Parameter encoding: 一个 `@Sendable` 闭包，它接收一个 `URLRequestConvertible` 和一个可选的 `Parameters` 字典，
    ///   并返回一个经过编码的 `URLRequest`。此闭包将定义实际的参数编码逻辑。
    ///
    /// ### 使用示例
    /// ```swift
    /// let myCustomEncoding = CryoCustomParameterEncoding { urlRequest, parameters in
    ///     // 实现您的自定义编码逻辑
    ///     var request = try urlRequest.asURLRequest()
    ///     // ... 对 request 和 parameters 进行处理 ...
    ///     return request
    /// }
    /// ```
    public init(encoding: @escaping @Sendable (any URLRequestConvertible, Parameters?) throws -> URLRequest) {
        self.encodingClosure = encoding
    }

    /// 执行参数编码。
    ///
    /// 此方法是 `ParameterEncoding` 协议的要求，它会调用内部存储的 `encodingClosure` 来执行实际的编码操作。
    ///
    /// - Parameters:
    ///   - urlRequest: 待编码的 `URLRequestConvertible` 实例。
    ///   - parameters: 可选的参数字典，包含要编码到请求中的数据。
    ///
    /// - Returns: 经过编码后的 `URLRequest` 实例。
    ///
    /// - Throws: 如果编码过程中发生错误，则抛出相应的 `Error`。
    ///
    /// ### 使用示例
    /// ```swift
    /// // 通常由 Alamofire 内部调用，无需手动调用。
    /// ```
    public func encode(_ urlRequest: any URLRequestConvertible, with parameters: Parameters?) throws -> URLRequest {
        return try encodingClosure(urlRequest, parameters)
    }
}
