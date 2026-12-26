# CryoRequest

**2.0.0 预发布** · Swift 网络请求库，基于 Alamofire 和 SwiftyJSON。2.0 系列由开发者借助 AI 迭代升级。

用 `CryoEndpoint` 定义接口，用 `API.request(...)` 发送请求，最后用 `.model(...)` 或 `.models(...)` 读取结果。`API` 是示例中的客户端变量名。

[安装](#安装) · [GET 每日简报](#get-每日简报) · [传参](#传参) · [POST 提交模型](#post-提交模型) · [按层级读取响应](#按层级读取响应) · [配置与覆盖](#配置与覆盖) · [调试日志](#调试日志) · [打印示例](#控制台打印示例)

## 安装

Swift 5.10+，iOS 17+、macOS 14+、tvOS 17+、watchOS 10+。

在 Xcode 选择 **File → Add Package Dependencies**，输入 `https://github.com/snoux/CryoRequest.git`，选择 **Exact Version 2.0.0**，把 **CryoRequest** 加到 App target。

使用 Package.swift 时，在 dependencies 中添加这一行，并将 `CryoRequest` 加入 target 的 dependencies。

```swift
.package(url: "https://github.com/snoux/CryoRequest.git", exact: "2.0.0")
```

## GET 每日简报

把下面代码复制到新 SwiftUI 工程的 `ContentView.swift`。运行后会从 60s 公共服务获取今天的日期和微语，无需登录。

假设接口返回下面的 JSON。这里用示例日期和内容，只列出三个字段。

```json
{
  "date": "2026-01-01",
  "news": ["第一条新闻"],
  "tip": "今天也要好好吃饭"
}
```

页面只需要 `date` 和 `tip`。它们就在最外层，所以 `DailyBrief` 只声明这两个属性即可，解码时会忽略 `news`。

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

用上面的示例数据，页面显示两行文字。

```text
2026-01-01
今天也要好好吃饭
```

如果字段藏在多层对象或数组里，可以用 [keyPath 选择层级](#按层级读取响应)。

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

下面用示例后端创建成员。请换成自己的域名、路径和成功码。发送给 `POST /members` 的请求体只有姓名。

```json
{ "name": "小林" }
```

假设服务器分配了编号 7，返回完整 JSON 如下。

```json
{
  "code": 0,
  "message": "ok",
  "data": { "id": 7, "name": "小林" }
}
```

`.standard(successCodes: [0])` 先检查 `code`，成功时取出 `{"id":7,"name":"小林"}`。`model(Member.self)` 把它解码成 `Member(id: 7, name: "小林")`。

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

### 提交订单时携带幂等标识

如果后端支持 `Idempotency-Key`，在确认订单时为本次操作创建一个标识，保存在订单草稿或页面模型中。超时后重试相同订单时复用它，新订单使用新标识。

```swift
@MainActor
func submitOrder(orderKey: String, productID: Int) async throws {
    let endpoint = CryoEndpoint(path: "/orders", method: .post)
    // 沿用上面的 memberAPI。仅本次请求携带标识，其他默认请求头继续生效。
    _ = try await memberAPI.request(
        endpoint,
        parameters: ["productId": productID],
        headers: [.idempotencyKey(orderKey)]
    ).json()
}
```

传入 `"order-123"` 时，请求头为 `Idempotency-Key: order-123`。SDK 原样传值，不自动加引号、生成或保存标识。服务端负责识别重复请求并保证同一笔订单只创建一次。

## 按层级读取响应

想取第二位成员的城市？先看原始 JSON 中这个值在哪里，再看客户端已经取出了哪一层。

### 第一步　看完整响应

假设 `GET /members` 返回以下完整 JSON。接下来所有读取示例都使用这份数据。

```json
{
  "code": 0,
  "message": "ok",
  "data": {
    "team": { "id": 3, "name": "设计组" },
    "page": {
      "total": 2,
      "list": [
        { "id": 7, "name": "小林", "profile": { "city": "杭州" } },
        { "id": 8, "name": "小周", "profile": { "city": "成都" } }
      ]
    }
  }
}
```

想取的值是 `"成都"`。从原始 JSON 最外层往里走，经过这些位置。

```text
根对象
└── data
    └── page
        └── list
            ├── 0  小林
            └── 1  小周
                └── profile
                    └── city  →  "成都"
```

数组从 0 开始编号。第二项写 `1`。CryoRequest 的 `keyPath` 用点号分隔字段名和数组下标，例如 `list.1.profile.city`。

### 第二步　确定 keyPath 从哪一层开始

上文的 `memberAPI` 设置了 `.standard(successCodes: [0])`。它先检查 `code` 是否为 0，再取出 `data`。因此 `result.json()` 返回的是下面这一层。

```json
{
  "team": { "id": 3, "name": "设计组" },
  "page": {
    "total": 2,
    "list": [
      { "id": 7, "name": "小林", "profile": { "city": "杭州" } },
      { "id": 8, "name": "小周", "profile": { "city": "成都" } }
    ]
  }
}
```

**把 `result.json()` 返回的内容当成路径起点。** 现在最外层只有 `team` 和 `page`，所以要取成都，第一段写 `page`。再写一遍 `data` 会找不到字段。

```swift
@MainActor
func readCity() async throws -> String {
    let endpoint = CryoEndpoint(path: "/members", method: .get)
    let result = memberAPI.request(endpoint)

    // page → list → 第二项 → profile → city
    return try await result.model(String.self, keyPath: "page.list.1.profile.city")
    // 返回 "成都"
}
```

同一份服务端响应，换一个提取规则，路径也要跟着变。

| 响应规则 | 读取起点 | 取第二位成员城市时填写的 keyPath |
| --- | --- | --- |
| 默认 `.raw` | 完整对象，包含 code、message、data | `data.page.list.1.profile.city` |
| `.standard(successCodes: [0])` | data 对象 | `page.list.1.profile.city` |
| 自定义提取 data.page | page 对象 | `list.1.profile.city` |
| 自定义提取 data.page.list | list 数组 | `1.profile.city` |

### 第三步　取出需要的对象、数组或字段

下列示例沿用 `memberAPI` 和上文的 `Member` 模型。把这一段放进项目后，可以在异步函数中调用 `try await readMembers()`。示例域名需要换成返回上述 JSON 的服务。

```swift
struct Team: Decodable {
    let id: Int
    let name: String
}

@MainActor
func readMembers() async throws {
    let endpoint = CryoEndpoint(path: "/members", method: .get)
    let result = memberAPI.request(endpoint) // 只发一次请求

    // ① 取整个对象，用 model。
    let team = try await result.model(Team.self, keyPath: "team")
    print(team.name) // 设计组

    // ② 取数组，用 models，传入数组元素的类型。
    let members = try await result.models(Member.self, keyPath: "page.list")
    print(members.map(\.name)) // ["小林", "小周"]

    // ③ 取数组中的一个对象，用 model。下标 0 代表第一位成员。
    let first = try await result.model(Member.self, keyPath: "page.list.0")
    print(first.id, first.name) // 7 小林

    // ④ 只取一个数字或字符串，直接传 Int.self 或 String.self。
    let total = try await result.model(Int.self, keyPath: "page.total")
    let city = try await result.model(String.self, keyPath: "page.list.1.profile.city")
    print(total, city) // 2 成都

    // ⑤ 暂时不定义模型，先看某个节点的 JSON。
    let profile = try await result.json(keyPath: "page.list.1.profile")
    print(profile["city"].stringValue) // 成都
}
```

调用 `try await readMembers()` 后，自己写的五条 `print` 依次输出以下内容。Debug 模式下还会穿插 [SDK 自动日志](#调试日志)。

```text
设计组
["小林", "小周"]
7 小林
2 成都
成都
```

**取数组和只保留部分字段是两个步骤。** `keyPath: "page.list"` 先选中这个完整数组，里面仍有 `profile`。

```json
[
  { "id": 7, "name": "小林", "profile": { "city": "杭州" } },
  { "id": 8, "name": "小周", "profile": { "city": "成都" } }
]
```

`Member` 只声明了 `id`、`name`。解码后的 Swift 数组中只有这两个属性。

```text
[Member(id: 7, name: "小林"), Member(id: 8, name: "小周")]
```

如果需要保留 `profile`，就在模型中声明它。假设页面要显示所有成员所在的城市，可以这样做。

```swift
struct MemberLocation: Decodable {
    struct Profile: Decodable {
        let city: String
    }
    let profile: Profile
}

@MainActor
func readAllCities() async throws -> [String] {
    let endpoint = CryoEndpoint(path: "/members", method: .get)
    let rows = try await memberAPI.request(endpoint)
        .models(MemberLocation.self, keyPath: "page.list")
    return rows.map { $0.profile.city } // ["杭州", "成都"]
}
```

### 第四步　给特殊接口单独指定提取规则

如果这个页面只关心成员列表，可以让 `extractData` 一次取出 `data.page.list`。下面只给本次请求设置规则，其他接口仍沿用 `memberAPI` 的全局配置。

```swift
@MainActor
func readListDirectly() async throws -> [Member] {
    let listRule = CryoResponseConfiguration(
        extractData: { json, _ in
            // json 是第一步的完整响应。这里只把 list 数组转成 JSON 字节。
            Result { try json["data"]["page"]["list"].rawData() }
        },
        isSuccess: { json in
            // 先判断业务是否成功，并确认列表存在。空数组也有效。
            json["code"].int == 0 && json["data"]["page"]["list"].array != nil
        },
        extractFailureReason: { json, _ in
            json["code"].int == 0 ? "响应缺少成员列表" : json["message"].string
        }
    )
    let endpoint = CryoEndpoint(path: "/members", method: .get, responseConfig: listRule)
    let result = memberAPI.request(endpoint)

    // 提取后根节点已经是数组。读第二位成员，从下标 1 开始。
    let city = try await result.model(String.self, keyPath: "1.profile.city")
    print(city) // 成都

    // 读取整个数组，无需再传 keyPath。
    return try await result.models(Member.self)
}
```

`extractData` 的两个输入来自同一份 HTTP 响应。

- `json` 是解析后的完整 JSON，可以按字段名逐层读取。
- `originalData` 是原始响应体的字节。示例没用到它，所以第二个参数写成 `_`。需要保留整包时返回 `.success(originalData)`。
- 返回类型 `Result<Data, Error>` 表示提取成功或失败。`.success(bytes)` 把这些字节交给后续的 `keyPath` 和模型解码。`.failure(error)` 会停止解析。示例中的 `Result { try ... }` 会自动把抛出的错误转成失败结果。

### 哪个方法能读到完整响应

以下结果仍以第一步的 JSON 和全局 `.standard(successCodes: [0])` 为例。

| 调用 | 实际读到的内容 | 检查业务成功 |
| --- | --- | --- |
| `try await result.fullJSON()` | 完整的 code、message 和 data | 是 |
| `try await result.json()` | data 内的 team 和 page | 是 |
| `try await result.json(keyPath: "page.list.1.profile")` | `{"city":"成都"}` | 是 |
| `try await result.data(keyPath: "page.list.1.profile.city")` | 表示 `"成都"` 的 JSON 字节，含双引号 | 是 |
| `try await result.model(String.self, keyPath: "page.list.1.profile.city")` | Swift 字符串 成都 | 是 |
| `try await result.rawJSON()` | 完整 JSON，包括业务失败时的响应 | 否 |
| `try await result.rawData()` | 完整响应体字节，也可以是图片 | 否 |

`fullModel` 适用于整包模型，仍会校验业务结果。`rawModel` 和 `rawModels` 直接解码整包，跳过业务判断、提取和普通失败通知。所有这些方法都保留 HTTP 校验。

### 取不到数据时怎么排查

1. 用 `fullJSON()` 看完整结构，再用 `json()` 看路径起点。若业务判断已经失败，可在 HTTP 成功的前提下用 `rawJSON()` 检查原文。
2. 检查下标和类型。上例只有两位成员，`page.list.2` 越界。`page.total` 是数字，使用 `Int.self`。缺少字段、下标越界和类型不符都会产生 `.decoding` 错误。
3. `page.list.0.name` 只取第一位成员。路径不支持 `*` 通配符。需要所有名字时，先读取数组，再调用 `members.map(\.name)`。
4. `keyPath` 按点号分段。如果字段名本身含点，先用 `json()` 取出父对象，再使用 `json["a.b"]` 这样的下标读取。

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

### 控制台打印示例

沿用上面的 `CreateMember` 和 `Member`。下面只为对比日志级别创建客户端，实际项目在已有客户端设置一次即可。

```swift
@MainActor
func printMember(level: CryoLogConfiguration.Level) async throws {
    let api = CryoRequest { config in
        config.baseURL = "https://api.example.com"
        config.responseConfig = .standard(successCodes: [0])
        config.logging.level = level
        config.logging.showHeaders = false // 让输出更简短
    }
    let create = CryoEndpoint(path: "/members", description: "创建成员")
    let member = try await api.request(create, parameters: CreateMember(name: "小林"))
        .model(Member.self)
    print("新成员", member.id, member.name) // 这一行由业务代码打印
}
```

在异步函数中调用 `try await printMember(level: .debug)`。下面是本地模拟接口的实测输出，地址替换成了示例域名。时间、请求 ID 和耗时每次都会变化。

**`.debug` 显示请求和原始响应。** 这里关闭了请求头显示。可以看到，虽然模型只取了 `id` 和 `name`，SDK 仍会打印完整响应中的 `code` 和 `message`。分隔线后的最后一行来自自己的 `print`。

```text
━━━━━━━━ CryoRequest ━━━━━━━━
🟢 请求成功 创建成员 POST https://api.example.com/members HTTP 200 1ms
完成时间 13:04:38.319 · ID D223C2AB-B045-40A7-A03C-157ED6C37174
参数编码 JSON
📤 请求体
{
  "name" : "小林"
}
📥 响应数据 application/json
{
  "code" : 0,
  "data" : {
    "id" : 7,
    "name" : "小林"
  },
  "message" : "ok"
}
━━━━━━━━━━━━━━━━━━━━━━━━━━
新成员 7 小林
```

**`.info` 只显示一行摘要。** 将调用改成 `try await printMember(level: .info)`。

```text
[CryoRequest] 🟢 请求成功 创建成员 POST https://api.example.com/members HTTP 200 3ms
新成员 7 小林
```

**`.metadata` 隐藏接口路径和正文。** 请求 ID 可以用来区分并发请求。

```text
[CryoRequest 256A8D20-2A53-4A0D-BBF1-F24AC51A6F98] POST api.example.com HTTP 200 3ms
新成员 7 小林
```

**`.error` 在成功时不输出 SDK 日志，`.off` 在失败时也不输出。** 这两种级别下，成功时都只看到下面这一行。Release 也会执行你自己写的 `print`。如果只想在调试时打印业务数据，把这行代码放进 `#if DEBUG` 和 `#endif` 之间。

```text
新成员 7 小林
```

### HTTP 200 为什么还会打印失败

调用 `try await printMember(level: .error)` 时，如果后端返回下面的 JSON，`code` 为 1001，不满足成功码为 0 的规则。SDK 会记录业务失败，`model` 抛出错误，后面的 `print("新成员", ...)` 不会执行。

```json
{ "code": 1001, "message": "姓名已存在", "data": null }
```

```text
━━━━━━━━ CryoRequest ━━━━━━━━
🟠 业务失败 创建成员 POST https://api.example.com/members HTTP 200 4ms
完成时间 13:04:38.352 · ID 43F89FC7-87F5-4917-B115-D6F66F21113C
参数编码 JSON
错误类型 business
业务码 1001
错误描述 姓名已存在
📤 请求体
{
  "name" : "小林"
}
📥 响应数据 application/json
{
  "code" : 1001,
  "data" : null,
  "message" : "姓名已存在"
}
━━━━━━━━━━━━━━━━━━━━━━━━━━
```

如果 `code` 为 0，但 `id` 返回字符串 `"seven"`，就会通过业务检查，在解码 `Member.id` 时失败。

```json
{ "code": 0, "data": { "id": "seven", "name": "小林" } }
```

下面是日志中的关键几行。解析路径只有 `id`，因为 `.standard` 已经取出了 `data`。

```text
🟣 解析失败 创建成员 POST https://api.example.com/members HTTP 200 5ms
完成时间 13:04:38.359 · ID E5916528-CBCE-407A-8BF2-C62A812F8AA2
参数编码 JSON
错误类型 decoding
类型不匹配，预期 Int，实际 String · 解析路径 id
目标模型 Member
```

### 日志范围与隐私

- 普通请求按每次读取的结果记录。一次请求先读 `json()` 再读 `model(...)` 会有两条日志。HTTP 200 仍可能是业务失败或解码失败。模型不匹配时可查看目标类型和字段路径，例如 `list[0].id`。
- 只有确认当前凭证失效且已退出时才显示登录失效。游客请求收到 401 仍显示 HTTP 错误。
- 非 JSON 正文、二进制文件和超过 256 KiB 的正文只显示字节数。SSE 开启事件正文后也只预览 JSON。单次流不打印原始数据块。
- SDK 会隐藏常见的密码、Token、Cookie 等字段，但无法识别任意路径、自由文本或自定义字段中的隐私。调试敏感接口请使用 `.metadata` 或 `.off`，分享日志前请先检查内容。
