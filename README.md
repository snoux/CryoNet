# CryoRequest

**2.0.0 预发布** · Swift 网络请求库，基于 Alamofire 和 SwiftyJSON。2.0 系列由开发者借助 AI 迭代升级。

用 `CryoEndpoint` 定义接口，用 `API.request(...)` 发送请求，最后用 `.model(...)` 或 `.models(...)` 读取结果。`API` 是示例中的客户端变量名。

[安装](#安装) · [GET 每日简报](#get-每日简报) · [传参](#传参) · [POST 提交模型](#post-提交模型) · [读取响应](#读取响应) · [配置与覆盖](#配置与覆盖) · [调试日志](#调试日志)

## 安装

Swift 5.10+，iOS 17+、macOS 14+、tvOS 17+、watchOS 10+。

在 Xcode 选择 **File → Add Package Dependencies**，输入 `https://github.com/snoux/CryoRequest.git`，选择 **Exact Version 2.0.0**，把 **CryoRequest** 加到 App target。

使用 Package.swift 时，在 dependencies 中添加这一行，并将 `CryoRequest` 加入 target 的 dependencies。

```swift
.package(url: "https://github.com/snoux/CryoRequest.git", exact: "2.0.0")
```

## GET 每日简报

把下面代码复制到新 SwiftUI 工程的 `ContentView.swift`。运行后会从 60s 公共服务获取今天的日期和微语，无需登录。

```swift
import SwiftUI
import CryoRequest

// 1. 创建一次客户端，多个接口共用。
@MainActor
let API = CryoRequest { config in
    config.baseURL = "https://60s.viki.moe/v3"
}

// 2. 声明接口。最终地址是 https://60s.viki.moe/v3/60s。
enum NewsAPI {
    static let dailyBrief = CryoEndpoint(path: "/60s", method: .get)
}

// 3. 只声明页面要用的字段。
struct DailyBrief: Decodable, Sendable {
    let date: String
    let tip: String
}

struct ContentView: View {
    @State private var text = "加载中…"

    var body: some View {
        Text(text).padding().task {
            do {
                // 4. request 发出请求，model 把 JSON 解码为 DailyBrief。
                let brief = try await API.request(NewsAPI.dailyBrief)
                    .model(DailyBrief.self)
                text = brief.date + "\n" + brief.tip
            } catch is CancellationError {
                return
            } catch let failure as CryoFailure {
                text = failure.message
            } catch {
                text = error.localizedDescription
            }
        }
    }
}
```

## 传参

普通接口只需要传 `parameters`。GET、HEAD、DELETE 默认把参数追加到 URL，其他方法默认发送 JSON。字典和 `Encodable` 模型都可以使用。

```swift
@MainActor
func loadWeather() async throws {
    let weather = CryoEndpoint(path: "/weather", method: .get)
    // 中文直接传入。SDK 会处理 URL 编码。
    let json = try await API.request(weather, parameters: [
        "location": "北京",
        "days": 2
    ]).json()
    print(json)
}
```

| 接口约定 | CryoEndpoint 的写法 |
| --- | --- |
| 自动选择 | 省略 encoding，默认 `.automatic` |
| POST 也要把参数放入 URL | `encoding: .query` |
| JSON 请求体 | `encoding: .json` |
| URL 编码的表单 | `encoding: .form` |
| 自定义编码 | `encoding: .custom { request, fields in ... }` |

查询、表单和自定义编码需要带字段名的对象。JSON 请求体也可以直接传模型数组。单次流 `streamRequest` 使用相同规则，`sseClient(path:parameters:)` 使用 GET 查询参数。

## POST 提交模型

下面假设自己的后端返回 `{"code":0,"message":"ok","data":{"id":7,"name":"小林"}}`。请替换域名、路径和成功码。

```swift
// 写入请求体的字段。
struct CreateMember: Encodable {
    let name: String
}

// 从响应中读取的字段。
struct Member: Decodable, Sendable {
    let id: Int
    let name: String
}

@MainActor
let memberAPI = CryoRequest { config in
    config.baseURL = "https://api.example.com"
    // code 为 0 表示成功，取出 data 交给模型，失败时读取 message。
    config.responseConfig = .standard(successCodes: [0])
}

@MainActor
func createMember() async throws -> Member {
    // 默认 POST，自动发送 JSON 请求体 {"name":"小林"}。
    let create = CryoEndpoint(path: "/members")
    return try await memberAPI.request(create, parameters: CreateMember(name: "小林"))
        .model(Member.self)
}
```

## 读取响应

如果列表接口返回 `{"code":0,"data":{"total":1,"list":[{"id":7,"name":"小林"}]}}`，可以从同一个请求读取列表和总数。

```swift
@MainActor
func loadMembers() async throws {
    let endpoint = CryoEndpoint(path: "/members", method: .get)
    let result = memberAPI.request(endpoint) // 只发送一次 GET

    // 全局配置已经取出 data，因此从 list 和 total 开始写路径。
    let members = try await result.models(Member.self, keyPath: "list")
    let total = try await result.model(Int.self, keyPath: "total")
    print(members, total)
}
```

| 想得到什么 | 使用方法 |
| --- | --- |
| 业务数据的字节或 JSON | `data()`、`json()` |
| 单个模型或数组 | `model(Member.self)`、`models(Member.self)` |
| 第一个成员的名字 | `model(String.self, keyPath: "list.0.name")` |
| 校验业务成功后读取完整包装 | `fullJSON()`、`fullModel(...)` |
| 跳过业务解析和普通失败通知，保留 HTTP 校验 | `rawData()`、`rawJSON()` |

自定义响应规则的 `extractData` 接收完整 JSON 和原始响应字节 `originalData`。返回 `.success(bytes)` 后，`keyPath` 从这些字节表示的内容开始查找。返回 `.failure(error)` 会停止解析。若已取出数组，直接调用 `models(Member.self)`。

## 配置与覆盖

客户端设置全局默认值。单个接口只需传入要改的那一项，其他设置继续继承。

```swift
@MainActor
func makeClient(session: CryoSession) -> CryoRequest {
    CryoRequest { config in
        config.baseURL = "https://api.example.com"
        config.authSession = session  // 有凭证时自动携带，游客也能发请求
        config.defaultHeaders.append(.acceptLanguage(.simplifiedChinese))
        config.failureHandler = .init(
            onSessionExpired: { print("会话已失效", $0.message) },
            onFailure: { print("请求失败", $0.message) }
        )
    }
}

// 登录接口不带已有凭证，保留响应规则和错误处理。
let login = CryoEndpoint(path: "/login", sendToken: false)

// 只有此接口直接读取原文，关闭全局通知后仍能用 catch 处理错误。
let file = CryoEndpoint(path: "/file", method: .get,
                        responseConfig: .raw, failureHandler: .silent)
```

- **请求头** 默认优先接收 JSON，也接受其他格式。单次请求可传 `headers: [.accept(.png), .cacheControl(.noCache)]`。显式 Content-Type 优先，实际参数格式由 encoding 决定。
- **请求拦截** 将实现 `CryoRequestAdapter` 的实例赋给 `config.requestAdapter`。单个接口用 `requestAdapter: .disabled` 跳过额外适配。
- **登录会话** 登录成功后调用 `try session.login(token: token)`，退出时调用 `try session.logout()`。页面读取同一个会话的 `isLoggedIn`。公共示例接口无需配置凭证。

## 调试日志

Debug 默认显示详细日志，不用给每条请求写 print。Release 构建不输出 SDK 网络日志。只想看失败时，在创建客户端时设置 `config.logging.level = .error`。

| 等级 | Xcode 控制台显示什么 |
| --- | --- |
| `.debug` | 成功和失败详情，包括耗时、接口描述、脱敏请求头、参数和 JSON 响应 |
| `.info` | 一行结果摘要，含方法、地址、HTTP 状态和耗时，不含参数、请求头或正文 |
| `.error` | 只显示失败详情，主动取消的普通请求不打印 |
| `.off` | 关闭网络日志 |
| `.metadata` | 仅保留请求标识、主机、方法、状态码和耗时，隐藏路径 |

```swift
@MainActor
func makeDebugClient() -> CryoRequest {
    CryoRequest { config in
        config.baseURL = "https://api.example.com"
        config.logging.level = .debug
        config.logging.showHeaders = false       // 隐藏请求头
        config.logging.showParameters = true     // 显示查询参数和请求体
        config.logging.showResponse = true       // 显示响应
        config.logging.bodyLimit = 2_000         // 每段最多 2000 个字符，默认 10000
        config.logging.sensitiveKeys = ["address", "realName"] // 额外隐藏的字段
        config.logging.showSSEData = false       // 默认不打印事件正文
    }
}
```

- 普通请求按每次读取的结果记录。一次请求先读 `json()` 再读 `model(...)` 会有两条日志。HTTP 200 仍可能是业务失败或解码失败。模型不匹配时可查看目标类型和字段路径，例如 `list[0].id`。
- 只有确认当前凭证失效且已退出时才显示登录失效。游客请求收到 401 仍显示 HTTP 错误。
- 非 JSON 正文、二进制文件和超过 256 KiB 的正文只显示字节数。SSE 开启事件正文后也只预览 JSON。单次流不打印原始数据块。
- SDK 会隐藏常见的密码、Token、Cookie 等字段，但无法识别任意路径、自由文本或自定义字段中的隐私。调试敏感接口请使用 `.metadata` 或 `.off`，分享日志前请先检查内容。
