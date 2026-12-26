import Alamofire

/// 常用媒体类型。用于 Accept（希望收到的格式）和 Content-Type（实际发送的格式）。
public enum CryoMediaType: String, Sendable, CaseIterable {
    /// JSON 数据。
    case json = "application/json"
    /// XML 文档。
    case xml = "application/xml"
    /// HTML 网页。
    case html = "text/html"
    /// 纯文本。
    case text = "text/plain"
    /// Markdown 文本。
    case markdown = "text/markdown"
    /// URL 编码的表单，不含上传文件。
    case form = "application/x-www-form-urlencoded"
    /// PDF 文档。
    case pdf = "application/pdf"
    /// JPEG 图片。
    case jpeg = "image/jpeg"
    /// PNG 图片。
    case png = "image/png"
    /// GIF 图片。
    case gif = "image/gif"
    /// WebP 图片。
    case webp = "image/webp"
    /// SSE 事件流。
    case eventStream = "text/event-stream"
    /// 通用二进制数据。
    case binary = "application/octet-stream"
    /// 接受任意响应格式，仅用于 Accept。
    case any = "*/*"
}

/// Accept-Language 的常用语言标签。其他语言和权重可直接使用字符串。
public enum CryoLanguage: String, Sendable, CaseIterable {
    /// 简体中文。
    case simplifiedChinese = "zh-Hans"
    /// 繁体中文。
    case traditionalChinese = "zh-Hant"
    /// 英语。
    case english = "en"
}

/// 请求发给缓存和服务端的指令。URLSession 的本地缓存策略仍需单独配置。
public enum CryoCacheControl: Sendable, Equatable {
    /// 复用缓存前必须重新验证。
    case noCache
    /// 要求缓存不存储这次请求或响应。
    case noStore
    /// 接受缓存的最长年龄，单位为秒。
    case maxAge(UInt)
}

public extension HTTPHeader {
    /// 默认优先请求 JSON，同时允许服务器返回文本、图片等其他格式。
    static var cryoDefaultAccept: Self { .accept("application/json, */*;q=0.1") }

    /// 指定期望收到的媒体类型。普通请求会按 Accept 校验响应格式。
    static func accept(_ type: CryoMediaType) -> Self { .accept(type.rawValue) }

    /// 声明请求体的媒体类型，不改变参数编码。上传文件的 boundary 由上传模块生成。
    static func contentType(_ type: CryoMediaType) -> Self { .contentType(type.rawValue) }

    /// 指定期望收到的语言，不修改系统语言。
    static func acceptLanguage(_ language: CryoLanguage) -> Self { .acceptLanguage(language.rawValue) }

    /// 为本次请求设置 Idempotency-Key，供支持幂等处理的服务端识别重复提交。
    ///
    /// - Parameter key: 业务层按接口约定提供的完整字段值，原样发送，不自动添加引号。
    ///   重试同一次操作时复用原值，新操作使用新值。
    /// - Returns: 可传给单次请求 `headers` 的请求头。
    static func idempotencyKey(_ key: String) -> Self { Self(name: "Idempotency-Key", value: key) }

    /// 设置本次请求的 Cache-Control 指令。
    static func cacheControl(_ directive: CryoCacheControl) -> Self {
        switch directive {
        case .noCache: return .cacheControl("no-cache")
        case .noStore: return .cacheControl("no-store")
        case .maxAge(let seconds): return .cacheControl("max-age=\(seconds)")
        }
    }

    /// 直接传入其他缓存指令或组合多个指令。
    static func cacheControl(_ value: String) -> Self { Self(name: "Cache-Control", value: value) }
}
