import Foundation
import SwiftyJSON

// MARK: - 响应结构配置协议

/// `ResponseStructureConfig` 响应结构配置协议。
///
/// 用户可通过闭包或自定义类型，声明响应是否成功、如何提取业务数据、失败时如何提取业务失败原因。
///
/// - Note:
///   - 在 `DefaultInterceptor` 中，网络层错误（AFError/URLError）与 HTTP 非 2xx 会先返回失败，
///     仅在 HTTP 2xx 且可解析 JSON 时才进入 `isSuccess` 和 `extractData`。
///   - 使用 `useSession` 时，非 2xx 的 JSON 正文也会用于提取失败文案和业务码。
public protocol ResponseStructureConfig: Sendable {
    /// 判断响应是否成功
    ///
    /// - Note:
    ///   - 仅用于业务层成功判断，不负责网络层成功判断。
    func isSuccess(json: JSON) -> Bool

    /// 指定业务模型解析的起点。HTTP 与业务校验成功后调用，先于单次请求的 keyPath。
    ///
    /// 例如完整响应为 `{"code":200,"data":{"list":[]}}`，返回 data 对象编码后的
    /// `.success(bytes)` 时，bytes 表示 `{"list":[]}`，后续路径应写 `list`。
    /// - Parameters:
    ///   - json: 从完整响应体解析出的根 JSON，可访问 code 和 data 等同级字段。
    ///   - originalData: 完整响应体的原始字节，未经过字段选择或重新编码。
    /// - Returns: .success 输出供局部选择和解码的字节。默认返回原字节。
    ///   .failure 终止解析并进入失败处理。完整响应接口跳过此步骤。
    func extractData(from json: JSON, originalData: Data) -> Result<Data, Error>

    /// 业务失败时从响应中提取错误原因（可选）。
    ///
    /// - Note:
    ///   - 在业务判定失败时调用。绑定会话时也用于非 2xx 的 JSON 正文。
    func extractFailureReason(from json: JSON, originalData: Data) -> String?

    /// 失败时从响应中提取业务错误码（可选）。
    ///
    /// - Note:
    ///   - 在业务判定失败时调用。绑定会话时也用于非 2xx 的 JSON 正文。
    ///   - 该错误码会保存到 ``CryoFailure/businessCode``，便于全局处理登录失效等业务状态。
    func extractBusinessCode(from json: JSON, originalData: Data) -> Int?
}

// MARK: - 协议扩展：提供默认实现
public extension ResponseStructureConfig {
    /// 默认实现：业务层默认成功（网络层成功由 `DefaultInterceptor` 先行判断）
    func isSuccess(json: JSON) -> Bool {
        true
    }

    /// 默认实现：直接返回完整原始数据
    func extractData(from json: JSON, originalData: Data) -> Result<Data, Error> {
        .success(originalData)
    }

    /// 默认实现：自动提取常见业务失败字段，提取失败返回 `nil`。
    func extractFailureReason(from json: JSON, originalData: Data) -> String? {
        let commonKeys = ["message", "msg", "error", "reason", "detail"]
        for key in commonKeys {
            let value = json[key]
            if let text = value.string, !text.isEmpty {
                return text
            }
        }
        return nil
    }

    /// 默认实现：尝试读取常见的 `code` 字段。
    func extractBusinessCode(from json: JSON, originalData: Data) -> Int? {
        json["code"].int
    }
}
