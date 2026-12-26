# Changelog

## CryoRequest 2.0.0 预发布

本次为破坏性更新。最低版本为 iOS 17、macOS 14、tvOS 17 和 watchOS 10，使用 Swift 5.10 或更高版本。

- Debug 默认打印脱敏网络日志，支持错误详情、单行摘要和关闭选项。区分 HTTP、业务、登录失效与模型解码错误，支持字段路径定位。Release 不输出网络日志。
- SwiftPM 包、产品、模块和客户端统一为 `CryoRequest`，配置类型为 `CryoRequestConfiguration`。
- `CryoParameterEncoding` 支持 automatic、query、json、form 和 custom。GET、HEAD、DELETE 默认追加到 URL，其他方法默认发送 JSON。普通请求、单次流和 SSE 支持字典或 Encodable 模型。
- 提供媒体类型、语言和缓存枚举。按请求体自动设置 Content-Type，显式请求头优先。默认优先接收 JSON，也接受其他格式。
- 公开类型统一采用 Cryo 前缀。使用 `CryoEndpoint` 定义接口，按需覆盖 `authSession`、`requestAdapter`、`responseConfig` 和 `failureHandler`。
- `sendToken` 仅控制自动凭证处理。支持独立会话、钥匙串恢复、401 刷新和失效去重。跨源默认隔离主会话凭证、默认请求头和适配器。
- `CryoResponseConfiguration.standard` 支持自定义业务字段。新增统一的 `data`、`json`、`model`、`models` 回调与异步方法，支持在业务数据中按路径读取节点。
- `CryoSSEClient` 支持事件解析、退避重连和 Last-Event-ID 续传。提供单次流、批量上传及下载。

### 升级迁移

不提供旧 API 别名。此前使用同名预发布标签的工程需核对 Package.resolved 的 revision。[查看入门示例](https://github.com/snoux/CryoRequest/blob/2.0.0/README.md)。

## 2.0.0-beta.1（预发布）

### 请求、传输与实时订阅

- 新增 `SSEClient`、`SSEEvent` 和 `SSEConfiguration`，支持后台解析、主线程回调、游标续传、退避、Retry-After 和缓冲上限。
- 统一注入 Alamofire Session。相同凭证存储与会话合并并发刷新，单个请求的 401 最多重试一次。
- 普通异步请求和流式订阅传播取消，多个消费者独立结束。单次流按 SSE、完整 JSON 或逐行 JSON 分帧。
- 修复上传下载暂停恢复、取消和删除时的并发名额管理，隔离过期回调。下载改用文件 URL 和临时文件，避免错误响应覆盖目标文件。
- 网络日志默认关闭，DEBUG 下支持元数据或脱敏预览及自定义接收器。

### 破坏性变更

- 移除 `intercept***` 的 8 个字符串失败回调重载。使用 `failure` 接收 `CryoFailure`，通过 `failure.message` 获取文案。省略局部回调时仍执行已配置的全局处理。`response***` 的 `failed(CryoError)` 保持不变。
- 移除 `DefaultInterceptor` 的两个废弃初始化器，改用闭包配置业务成功条件、数据提取和错误文案。
- 移除 `TokenManagerProtocol.clearToken()` 的空字符串默认实现。自定义实现需自行清除凭证。

### 接入注意事项

- SwiftPM 试用时指定精确版本 `2.0.0-beta.1`。生产项目可继续使用 `1.0.4`。
- SSE 断线补发依赖服务端支持 `Last-Event-ID`。

## 1.0.4

### 拦截器便捷配置

- `DefaultInterceptor` 初始化器新增 `handleFailure` 闭包，简单应用无需创建子类即可配置全局失败处理。
- `DefaultInterceptor(responseConfig:authenticationSession:handleFailure:)` 同样支持闭包式全局失败处理。
- `TokenManagerProtocol` 与 `DefaultTokenManager` 新增 `clearToken()`；默认拦截器忽略空字符串 Token，避免注入空 `Authorization`。
- `DefaultAuthenticationSessionManager` 新增 `isAuthenticated:` 同步初始化方式，避免全局配置时必须使用 `await restore(using:)`。
- `AuthenticationSessionManaging` 新增 `beginLogoutIfCurrent(for:)` 便捷方法，可直接基于 `CryoFailure.authenticationRevision` 做会话校验。
- 文档补充 `extractFailureReason` 的调用时机：仅在 HTTP 2xx 且业务判定失败时用于提取业务失败原因。

### 统一失败模型

- 新增 `CryoFailure`，统一表示 HTTP、业务、网络、解析、取消和未配置拦截器等失败。
- `CryoFailure.Kind` 新增 `authenticationExpired`、`http`、`business`、`network`、`decoding`、`cancelled`、`interceptorMissing` 和 `unknown`。
- `CryoFailure` 保留错误文案、HTTP 状态码、业务错误码、原始响应体和底层错误。
- HTTP 401 默认归类为 `authenticationExpired`，其他 HTTP 非 `2xx` 归类为 `http`。

### 拦截器的单一全局失败入口

`DefaultInterceptor` 新增可重写方法：

```swift
open func handleFailure(
    _ failure: CryoFailure,
    request: URLRequest?
)
```

- 使用支持 `CryoFailureHandling` 的拦截器处理 `intercept***` 响应时，HTTP、业务、网络和解析错误统一经过该入口。
- 该拦截器的全局处理始终先于当前请求的可选局部失败回调执行。
- 即使调用方未传入局部失败回调，已配置拦截器的 `handleFailure` 仍会执行。
- 同步回调与 async/await 拦截调用都遵循相同规则；直接 `response***` API 不在此入口的触发范围内。
- 普通拦截请求、SwiftyJSON 拦截请求、上传和下载失败均接入统一处理。
- 方法不保证在主线程执行，UI 动作需切换到 `MainActor`。

### 局部结构化失败回调

以下核心 API 新增 `failure: (CryoFailure) -> Void` 重载：

- `interceptModel`
- `interceptModelCompleteData`
- `interceptJSON`
- `interceptModelArray`
- `interceptJSONModel`
- `interceptJSONModelArray`

`interceptJSONModelAsync` 和 `interceptJSONModelArrayAsync` 现在直接抛出 `CryoFailure`，
不再将 HTTP、业务或解析错误降级为只包含文案的 `InterceptorError`。

原有 `failed: (String) -> Void` 保持兼容，无需修改现有调用代码。

### 业务错误码

- `ResponseStructureConfig` 新增 `extractBusinessCode(from:originalData:)`。
- `ResponseConfig` 和 `DefaultInterceptor` 便捷初始化方法新增 `extractBusinessCode` 闭包。
- 默认尝试读取 JSON 中的 `code` 字段。
- 提取结果保存到 `CryoFailure.businessCode`，可与 HTTP 状态码在同一 `handleFailure` 中处理。

### HTTP 响应判断

- 默认响应拦截器优先根据 `HTTPURLResponse.statusCode` 判断 HTTP 成败。
- HTTP `2xx` 继续执行 JSON 解析、`isSuccess` 业务判断和数据提取。
- HTTP 非 `2xx` 保留真实状态码和错误响应体，不再被 `.validate()` 生成的 `ValidationError(-1003)` 遮蔽。
- 保留 `.validate()`、401 Token 刷新和 Alamofire 自动重试机制。

### 验证

- 新增 HTTP 404 分类和错误响应体保留测试。
- 新增业务错误码提取测试。
- 新增全局失败处理先于局部回调执行的测试。
- `swift test` 全部通过。

### 认证状态与会话 revision

- 新增 `AuthenticationSessionManaging`，用户可注入自己的认证状态与持久化实现。
- 新增 Actor 实现 `DefaultAuthenticationSessionManager`，原子维护 `authenticated`、`loggingOut` 和 `unauthenticated` 状态。
- 会话 revision 使用 UUID，只进行相等性比较，不依赖大小顺序。
- 请求首次适配时捕获 revision，并保存到 `CryoFailure.authenticationRevision`。
- 登录、退出或切换账号后生成新的 UUID，可阻止旧会话延迟失败响应退出当前新会话。
- 多个 `CryoRequest` 实例可共享同一个认证状态管理器。
- 框架不强制 Token 持久化方案；用户可使用自己的 Keychain、UserDefaults、数据库或账号系统。
