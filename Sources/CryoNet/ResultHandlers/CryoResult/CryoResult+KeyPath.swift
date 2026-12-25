import Foundation
import SwiftyJSON

/// 从业务数据的根节点开始逐段访问对象或数组。不存在的字段和显式 null 分开处理。
enum BusinessPath {
    /// 返回选中节点的 JSON 编码，字符串保留引号。nil 路径直接返回提取后的原字节。
    static func select(_ data: Data, path: String?) throws -> Data {
        guard let path else { return data }
        var node = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        for part in path.components(separatedBy: ".") {
            if !part.isEmpty, let object = node as? [String: Any], let next = object[part] {
                node = next
            } else if let array = node as? [Any], let i = Int(part), String(i) == part, array.indices.contains(i) {
                node = array[i]
            } else {
                throw NSError(domain: "CryoNet.KeyPath", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "业务数据中找不到路径 \(path)"])
            }
        }
        return try JSONSerialization.data(withJSONObject: node, options: .fragmentsAllowed)
    }
}

public extension CryoResult {
    /// 校验业务成功后返回 extractData 的结果，或其中一个节点的 JSON 字节。
    /// - Parameters:
    ///   - keyPath: 相对提取结果的点分路径，如 list.0.name。nil 原样返回业务数据。
    ///   - success: 收到 Data。选中字符串时包含 JSON 引号。
    ///   - failure: HTTP、业务、路径或编码失败，缺失路径为 decoding。
    /// - Returns: 当前请求，可继续注册其他回调。
    @discardableResult
    func interceptData(keyPath: String? = nil, success: @escaping (Data) -> Void,
                       failure: @escaping (CryoFailure) -> Void = { _ in }) -> Self {
        selected(keyPath, transform: { $0 }, success: success, failure: failure)
    }

    /// 返回提取后的业务字节，指定路径时返回选中节点的 JSON 编码。
    /// - Parameter keyPath: 从 extractData 输出开始的点分路径，nil 保留原字节。
    /// - Throws: 请求、业务或路径失败抛出 CryoFailure，取消时抛出 CancellationError。
    func interceptDataAsync(keyPath: String? = nil) async throws -> Data {
        try await selectedAsync(keyPath) { $0 }
    }

    /// 从 extractData 的结果读取一个 JSON 节点。省略整个 keyPath 参数的旧重载返回完整响应。
    /// - Parameters:
    ///   - keyPath: 业务路径，如 list.0，显式 nil 表示整个提取结果。
    ///   - success: 选中的 JSON，支持对象、数组和标量。
    ///   - failure: 请求或解析失败时收到的统一错误。
    /// - Returns: 当前请求。
    @discardableResult
    func interceptJSON(keyPath: String?, success: @escaping (JSON) -> Void,
                       failure: @escaping (CryoFailure) -> Void = { _ in }) -> Self {
        selected(keyPath, transform: { try JSON(data: $0, options: .fragmentsAllowed) }, success: success, failure: failure)
    }

    /// 读取业务 JSON。无参数的旧重载返回完整响应。
    /// - Parameter keyPath: 从 extractData 输出开始的路径，显式 nil 表示整个业务结果。
    /// - Throws: 请求或解析失败抛出 CryoFailure，取消时抛出 CancellationError。
    func interceptJSONAsync(keyPath: String?) async throws -> JSON {
        try await selectedAsync(keyPath) { try JSON(data: $0, options: .fragmentsAllowed) }
    }

    /// 校验业务成功后，从 extractData 输出中选取节点并解码为单个值。
    /// - Parameters:
    ///   - type: 目标类型，需与选中节点的结构一致。
    ///   - keyPath: 点分路径，数组下标从 0 开始。nil 表示提取结果本身。
    ///   - success: 解码成功后收到的单个值。
    ///   - failure: 请求、路径缺失或类型不匹配时收到的统一错误。
    /// - Returns: 当前请求。
    @discardableResult
    func interceptModel<T: Decodable>(type: T.Type, keyPath: String?, success: @escaping (T) -> Void,
                       failure: @escaping (CryoFailure) -> Void = { _ in }) -> Self {
        selected(keyPath, transform: { try JSONDecoder().decode(T.self, from: $0) }, success: success, failure: failure)
    }

    /// 从业务数据中的指定节点解码单个值。路径缺失不会被当作空结果。
    /// - Parameters:
    ///   - type: 目标类型。
    ///   - keyPath: 相对 extractData 结果的点分路径，nil 使用整个业务结果。
    /// - Returns: 解码后的单个值。
    /// - Throws: 请求或解析失败抛出 CryoFailure，取消时抛出 CancellationError。
    func interceptModelAsync<T: Decodable>(_ type: T.Type, keyPath: String?) async throws -> T {
        try await selectedAsync(keyPath) { try JSONDecoder().decode(T.self, from: $0) }
    }

    /// 校验业务成功后，从 extractData 输出中选取节点并解码为数组。
    /// - Parameters:
    ///   - type: 数组元素类型，需与选中节点的元素结构一致。
    ///   - keyPath: 点分路径，数组下标从 0 开始。nil 表示提取结果本身。
    ///   - success: 解码成功后收到的数组。
    ///   - failure: 请求、路径缺失或类型不匹配时收到的统一错误。
    /// - Returns: 当前请求。
    @discardableResult
    func interceptModelArray<T: Decodable>(type: T.Type, keyPath: String?, success: @escaping ([T]) -> Void,
                       failure: @escaping (CryoFailure) -> Void = { _ in }) -> Self {
        selected(keyPath, transform: { try JSONDecoder().decode([T].self, from: $0) }, success: success, failure: failure)
    }

    /// 从业务数据中的指定节点解码数组。路径缺失不会被当作空结果。
    /// - Parameters:
    ///   - type: 数组元素类型。
    ///   - keyPath: 相对 extractData 结果的点分路径，nil 使用整个业务结果。
    /// - Returns: 解码后的数组。
    /// - Throws: 请求或解析失败抛出 CryoFailure，取消时抛出 CancellationError。
    func interceptModelArrayAsync<T: Decodable>(_ type: T.Type, keyPath: String?) async throws -> [T] {
        try await selectedAsync(keyPath) { try JSONDecoder().decode([T].self, from: $0) }
    }

    private func selected<T>(_ path: String?, transform: @escaping (Data) throws -> T,
                             success: @escaping (T) -> Void, failure: @escaping (CryoFailure) -> Void) -> Self {
        handleInterceptedResponse(completeData: false, transform: {
            try transform(BusinessPath.select($0, path: path))
        }, transformErrorMessage: { $0.localizedDescription }, success: success, failure: failure)
        return self
    }

    private func selectedAsync<T>(_ path: String?, transform: @escaping (Data) throws -> T) async throws -> T {
        try await awaitResponse { continuation in
            _ = selected(path, transform: transform, success: { continuation.yield($0) },
                         failure: { continuation.finish(throwing: $0) })
        }
    }
}
