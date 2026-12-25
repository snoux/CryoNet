# CryoNet

基于 Alamofire + SwiftyJSON 的 Swift 网络层封装，适用于 iOS/macOS/tvOS/watchOS。

**2.0.0 预发布** · [变更记录](CHANGELOG.md) · [升级迁移](#升级迁移) · [1.0.4 正式版](https://github.com/snoux/CryoNet/releases/tag/1.0.4)

本版包含不兼容的 API 调整。试用时请在 Swift Package Manager 中选择 Exact Version，或在 `Package.swift` 的依赖列表中指定精确版本。

```swift
.package(url: "https://github.com/snoux/CryoNet.git", exact: "2.0.0")
```

## 系统要求

Swift 5.10+，iOS 17+、macOS 14+、tvOS 17+ 或 watchOS 10+。

## 从安装到显示第一条数据

在 Xcode 选择 File → Add Package Dependencies，输入 `https://github.com/snoux/CryoNet.git`，选择 Exact Version 2.0.0，将 CryoNet 产品添加到 App target。Swift Package 项目也可以使用上方的依赖声明。

下面的例子可以在 iOS 17 模拟器运行。先在 Mac 终端启动只监听本机的示例接口，测试结束按 Control-C 停止。

```sh
demo=$(mktemp -d)
printf '%s' '{"code":200,"data":{"total":100,"list":[{"id":1,"name":"第一场直播"}]}}' > "$demo/lives.json"
python3 -m http.server 8765 --bind 127.0.0.1 --directory "$demo"
```

把下面代码放入新 SwiftUI 工程的 ContentView.swift，保留工程自动生成的 App 入口。真机的 127.0.0.1 指向手机自身，接入实际服务时请换成对应 HTTPS 地址与路径。

```swift
import SwiftUI
import CryoNet

struct LiveModel: Codable, Identifiable, Sendable {
    let id: Int
    let name: String
}

@MainActor
struct ContentView: View {
    @State private var lives: [LiveModel] = []
    @State private var errorText: String?

    private static let api = CryoNet { config in
        config.baseURL = "http://127.0.0.1:8765"
        config.interceptor = DefaultInterceptor(
            extractData: { json, _ in Result { try json["data"].rawData() } },
            isSuccess: { json in json["code"].int == 200 }
        )
    }

    var body: some View {
        List {
            if let errorText { Text(errorText) }
            ForEach(lives) { live in Text(live.name) }
        }
        .task {
            let endpoint = RequestModel(path: "/lives.json", method: .get)
            do {
                lives = try await Self.api.request(endpoint)
                    .interceptModelArrayAsync(LiveModel.self, keyPath: "list")
            } catch is CancellationError {
                return
            } catch let failure as CryoFailure {
                errorText = failure.message
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}
```

运行后列表显示「第一场直播」。这里显式指定了 GET，`RequestModel` 的默认方法是 POST。把 keyPath 从 `"list"` 改为 `"missing"` 可以看到解析错误。使用 `responseModelAsync` 等直接读取原文的方法时，无需配置拦截器。

## extractData 到底返回什么

以这个分页响应为例，HTTP 状态来自响应头，JSON 里的 code 是服务端自己定义的业务码。

```json
{"code":200,"data":{"total":100,"list":[]}}
```

1. HTTP 校验通过后，`isSuccess` 收到完整 JSON。这里约定 code 为 200 代表业务成功。失败时直接进入错误处理，不调用 extractData。
2. `extractData` 的第一个参数 `json` 是可按字段访问的完整 JSON，第二个参数 `originalData` 是这段响应体的原始字节。两个参数对应同一份内容。Swift 的 `Data` 表示字节，服务端名为 `data` 的字段可以叫 result、payload 或其他名字。
3. 返回值 `Result<Data, Error>` 有两种情况。`.success(bytes)` 把这些字节交给后续解析，`.failure(error)` 停止解析并报告失败。示例中的 `Result { try json["data"].rawData() }` 将 data 对象重新编码为表示 `{"total":100,"list":[]}` 的字节，抛错时自动得到 failure。没有包装层时省略 extractData 或返回 `.success(originalData)`。
4. 局部 `keyPath: "list"` 在上一步的对象里选出 `[]`，此时写 `"data.list"` 会重复进入 data。最后 `LiveModel.self` 指定数组元素类型，返回值是 `[LiveModel]`。取总数可用 `interceptModelAsync(Int.self, keyPath: "total")`。同一服务端的接口可共用提取规则，分别选择列表、总数或整个分页对象。

### 按返回内容选择方法

下表中回调方法加上 Async 即为异步方法，例如 `interceptDataAsync(keyPath: "list")`。每次调用 `api.request` 会新建请求，同一结果可注册多个解析回调。

| 回调方法 | 业务校验 | 成功时读取的内容 |
| --- | --- | --- |
| `responseData`、`responseJSON`、`responseModel`、`responseModelArray` | 跳过 | 完整响应体，仍执行请求适配和 HTTP 校验 |
| `interceptModelCompleteData`、不带 keyPath 的 `interceptJSON` | 执行 | 完整包装，跳过 extractData |
| `interceptData`、`interceptModel`、`interceptModelArray` | 执行 | extractData 结果，可用 keyPath 选取局部 |
| `interceptJSON(keyPath:)` | 执行 | 显式传 nil 取整个业务结果，传路径取节点 |
| 旧 `interceptJSONModel`、`interceptJSONModelArray` | 执行 | 业务结果，JSONParseable 或 parser 转换。原 keyPath 按单个字面字段名读取，数组方法对非数组仍返回空数组 |
| 旧 `responseJSONModel`、`responseJSONModelArray` | 跳过 | 在完整响应上使用旧版 SwiftyJSON 字段选择 |

新路径按点分段，`list.0.name` 表示第一项的 name。字段缺失、下标越界、类型不符均通过 `CryoFailure.kind == .decoding` 报告。空数组有效，JSON null 可用 JSON 或可选类型读取。选中的字符串编码为含引号的 JSON 字节。字面字段名包含点时，请先读取 JSON 再用下标访问。若业务根节点本身是字符串或数字，提取时可用 `JSONSerialization.data(withJSONObject: json["data"].object, options: .fragmentsAllowed)` 保留合法 JSON 编码。

## 同一客户端访问不同接口

以下配置分别定义四个请求，不会改变其他请求的规则。

```swift
import CryoNet

let login = RequestModel(path: "/login", tokenPolicy: .disabled)
let raw = RequestModel(path: "/health", method: .get, interception: .disabled)
let rules = ResponseConfig(
    extractData: { json, _ in Result { try json["result"].rawData() } },
    isSuccess: { $0["ok"].bool == true }
)
let special = RequestModel(path: "/special", method: .get, interception: .response(rules))
let external = RequestModel(
    path: "https://other.example.org/items", applyBasicURL: false, method: .get,
    interception: .custom(DefaultInterceptor(responseConfig: rules))
)
```

- 默认 `.inherit` 使用客户端拦截器。在 request 或 streamRequest 显式传入非空的 interceptor 参数时优先于模型策略，传 nil 仍按模型配置。请求级选择不改变凭证隔离规则。
- 登录接口的 `tokenPolicy: .disabled` 跳过自动请求适配、刷新和会话失效处理，保留响应校验与普通失败回调。`interception: .disabled` 同时关闭响应拦截，改用 response 系列。此时调用 intercept 系列会报告 interceptorMissing。
- `.response(rules)` 只覆盖成功判断、提取和错误字段规则。同源时保留 useSession 的凭证、失效码、专属通知与全局失败回调。`.custom` 替换整个拦截器，不自动合并全局错误回调。同源且未禁用鉴权时，自定义适配器能访问客户端 Token。
- `applyBasicURL: false` 仅表示使用完整 URL。协议、主机、有效端口必须全部一致才算同源。跨源或 baseURL 为空时不继承 basicHeaders、业务 Token 或自动会话失效。显式第三方适配器只得到空的 Token 管理器。第三方 401 不会触发原会话刷新或退出。普通请求、单次流和 SSE 拒绝跨源重定向。同源重定向可通过 Session 的 redirectHandler 配置。请求已安装重定向处理器，请勿再次调用底层 request.redirect(using:)。
- 同源时单次 headers 覆盖同名 basicHeaders，之后自动鉴权可能改写 Authorization。禁用鉴权会移除基础 Authorization，其他同源基础头仍会保留。显式传入的 headers、参数、自定义代码及底层 Session 的 Cookie、默认头和拦截器由调用者管理。不同认证环境请使用隔离的 Session，避免在这些位置写入全局密钥。上传下载管理器独立配置，不读取 RequestModel。

## 主要功能

- [登录会话](#登录会话)（共享与独立实例、钥匙串、SwiftUI、UIKit、异步观察）

- 统一请求配置（`baseURL`、默认 `headers`、超时、token、拦截器）
- 统一响应处理（`Data` / `JSON` / `Decodable` / `JSONParseable`）
- 提供独立的批量上传与下载管理器（并发、队列、状态回调）
- 支持单次流式响应与前台 SSE 实时订阅（自动重连、鉴权刷新、事件续传）

## 登录会话

`CryoSession` 在主执行器上维护登录状态。只需创建一份会话，页面和网络客户端使用同一实例。未调用 `useSession` 时继续使用原有网络配置。

### 快速使用共享会话

```swift
import CryoNet

@MainActor
func makeClient() -> CryoNet {
    CryoNet {
        $0.baseURL = "https://api.example.com"
        $0.useSession(.shared)
    }
}

@MainActor
func didLogin(token: String) throws {
    try CryoSession.shared.login(token: token)
}

@MainActor
func signOut() throws {
    try CryoSession.shared.logout()
}
```

`CryoSession.shared` 只保存在内存中，没有默认刷新器。纯 Swift 代码可在主执行器直接读 `isLoggedIn`，用 `await session.getToken()` 读取原始凭证。需要持久化、刷新或账号隔离时，改为创建独立实例。

### SwiftUI 与全局 AppViewModel

已有全局模型时，直接从模型读取会话的计算属性。此示例不使用共享会话，也不额外保存登录布尔值。

```swift
import CryoNet
import SwiftUI

@MainActor @Observable
final class AppViewModel {
    static let shared = AppViewModel()
    let session: CryoSession
    let api: CryoNet
    var isLoggedIn: Bool { session.isLoggedIn }

    private init() {
        let store = KeychainTokenStore(service: "com.example.app.production")
        let session = CryoSession(store: store)
        self.session = session
        api = CryoNet {
            $0.baseURL = "https://api.example.com"
            $0.useSession(session)
        }
    }
}

@MainActor
struct RootView: View {
    private let app = AppViewModel.shared

    var body: some View {
        Text(app.isLoggedIn ? "已登录" : "请登录")
    }
}
```

登录后调用 `try AppViewModel.shared.session.login(token: token)`，退出时调用 `try AppViewModel.shared.session.logout()`。SwiftUI 会跟踪视图读取的状态。也可用 `.environment(app.session)` 注入同一个实例，在子视图用 `@Environment(CryoSession.self)` 读取。

### UIKit 与纯 Swift 回调

```swift
import CryoNet
import UIKit

@MainActor
final class AccountViewController: UIViewController {
    private var observation: CryoSessionObservation?

    override func viewDidLoad() {
        super.viewDidLoad()
        observation = CryoSession.shared.observeLoginState { [weak self] loggedIn in
            self?.title = loggedIn ? "账户" : "登录"
        }
    }
}
```

每个监听者保留自己的订阅。订阅默认同步返回当前状态，传入 `deliverCurrent: false` 可跳过首次回调。调用 `observation?.cancel()` 或释放订阅停止监听。切换账号也发送 true，刷新同一凭证不通知。已有的单一 `onLoginChange` 回调仍可使用，设置时不回放。

### 异步监听

```swift
@MainActor
func monitor(_ session: CryoSession) -> Task<Void, Never> {
    Task {
        for await loggedIn in session.loginStates {
            print(loggedIn)
        }
    }
}
```

保存返回的任务，需要停止时调用 `cancel()`。每个流独立缓存最新状态，慢消费者可能跳过中间变化。需要逐次处理时使用回调订阅。

### 钥匙串、刷新与失效

- `KeychainTokenStore` 保存一个原始 Bearer Token，按 service 和 account（默认 `session-token`）区分账号和环境。也可实现 `SessionTokenStoring` 提供自定义存储。
- 创建会话时同步恢复。恢复只表示本地有凭证。读取失败可检查 `storageError`，解锁后调用 `try session.restore()`。写入、删除失败时会抛错并保留上次成功的会话。
- 需要刷新时，把上例的初始化替换为 `CryoSession(store: store) { old in try await authAPI.refresh(old) }`。其中 `authAPI` 是自有的独立刷新客户端。返回新 Token 会更新存储。临时失败请抛错以保留登录，明确失效时返回 nil。
- 主动调用 `refreshToken()` 失败时返回 nil。自动检测依赖请求响应，不定时轮询服务端。

### 按 HTTP 状态或业务码处理登录失效

以下业务码、成功条件与文案仅作示例。仅当服务端明确约定 409 表示登录冲突时，才将其加入失效集合。

```swift
import CryoNet

@MainActor
func makeAPI(session: CryoSession,
             showExpiry: @escaping @MainActor @Sendable (String) -> Void) -> CryoNet {
    let rules = ResponseConfig(
        isSuccess: { $0["code"].int == 0 },
        extractFailureReason: { json, _ in json["message"].string },
        extractBusinessCode: { json, _ in json["code"].int }
    )
    return CryoNet {
        $0.baseURL = "https://api.example.com"
        $0.useSession(
            session,
            responseConfig: rules,
            expiredBusinessCodes: [10001, 10002],
            expiredHTTPStatusCodes: [401, 409],
            onSessionExpired: { failure in
                switch failure.businessCode {
                case 10001: showExpiry("账号已在另一台设备登录")
                case 10002: showExpiry("账号暂时不可用")
                default: showExpiry(failure.message)
                }
            },
            handleFailure: { failure, _ in
                // 普通失败仍在这里统一处理。更新界面前请切到主执行器。
            }
        )
    }
}
```

判定顺序如下。

1. HTTP 401 优先合并刷新，成功后最多重试一次。刷新抛错或新凭证写入失败时保留登录，即使业务码命中也不自动退出。其他状态码不会触发刷新。
2. 最终非 2xx 响应保留 HTTP 错误类别和状态。使用 `responseConfig` 从 JSON 提取文案和业务码，不执行 `isSuccess`。正文缺失、解析失败或文案为空时使用安全的默认提示，不展示原始正文。状态码或业务码任一命中即可进入失效检查。两者同时命中也只处理一次。
3. HTTP 2xx 仅在 `intercept***` 或上传响应判定业务失败时匹配业务码。普通成功响应不会退出。默认状态集合是 `[401]`，默认业务码集合为空。传空状态集合仅关闭状态码匹配，仍可按业务码失效。默认 403 和 409 不会单独导致退出。
4. SDK 核对请求会话版本与被拒的 Bearer 凭证，成功清理后才在主执行器调用一次 `onSessionExpired`。主动退出、游客请求、过期会话、凭证已变更或删除失败均不发送通知。删除失败可检查 `session.storageError`。

专属回调提供 `message`、`businessCode`、`statusCode`、`responseData` 和请求原有的 `authenticationRevision`。可直接使用服务器约定可展示的 `message`，或优先按业务码、再按 HTTP 状态码区分原因。SDK 不展示界面。已由专属回调处理的失效不会再走 `handleFailure`，局部失败回调、异步抛错和 SSE 的 `.failed` 仍保留。未设置专属回调时沿用原来的全局处理方式。

SSE 握手失败和下载错误最多读取 64 KiB 正文。单次 `streamRequest` 不汇总错误正文，仅能按 HTTP 状态判断。SSE 事件内容本身不执行业务失效规则。上传下载管理器需复用相同的拦截器和凭证管理器。

### 从 1.x 迁移登录态

1. 将部署版本调整到上方系统要求。旧系统可继续使用 [1.0.4 文档](https://github.com/snoux/CryoNet/blob/1.0.4/README.md)。
2. 选择共享或独立会话。已有钥匙串条目使用相同 service、account 和原始 Token 格式时可复用。其他存储可实现上述协议，或读出旧 Token 后用 `try session.login(token: token)` 导入，成功后再清理旧值。
3. 用 `useSession` 替换原来的 tokenManager 和 interceptor 配置。迁移自定义响应规则及失败回调。若需保留专用拦截器，可继续使用原协议，避免再调用 `useSession` 覆盖它。
4. 将页面登录判断改为读取同一会话的 `isLoggedIn`，移除重复维护的布尔值和重复退出逻辑。已有自定义异步失效处理可通过 `failure.authenticationRevision` 调用 `try session.invalidate(ifCurrent: revision)`。

## 统一失败模型与全局处理入口

拦截请求将 HTTP、业务、网络和解析失败统一为 `CryoFailure`，默认由拦截器的 `handleFailure` 统一处理，已由 `onSessionExpired` 处理的登录失效除外。

主要变化：

- 收到 HTTP 响应时，以 `HTTPURLResponse.statusCode` 作为 HTTP 成败的最终依据。
- HTTP `2xx` 继续执行 JSON 解析、业务成功判断和模型转换。
- HTTP 非 `2xx` 直接返标准化 HTTP 错误，不再统一降级为 `ValidationError(-1003)`。
- `CryoFailure` 保留 `kind`、`statusCode`、`businessCode`、`responseData` 和底层错误。
- 新增 `handleFailure(_ failure:request:)`：使用支持 `CryoFailureHandling` 的拦截器处理 `intercept***` 响应时，最终失败会先经过该方法。
- 新增 `failure: (CryoFailure) -> Void` 局部回调，仅在当前请求需要额外处理时传入。
- 新增 `extractBusinessCode`，用于提取服务端业务错误码。
- 新增可选 `AuthenticationSessionManaging` 与默认 Actor 实现，使用 UUID revision 防止并发重复退出及旧请求影响新会话。
- 普通请求保留 `.validate()`，上传和下载校验 HTTP 2xx。每个请求最多因 401 重试一次。

失败流转顺序：

```text
收到响应
├─ HTTP 非 2xx
│  ├─ 401 先检查会话，共用凭证刷新并最多重试一次
│  └─ 不再重试或重试后仍失败
│     → CryoFailure(.http / .authenticationExpired)
├─ HTTP 2xx
│  → 处理底层错误
│  → 解析 JSON
│  → isSuccess
│  ├─ 业务成功 → extractData / 完整响应体 → success
│  └─ 业务失败 → CryoFailure(.business)
└─ 未收到 HTTP 响应
   → CryoFailure(.network / .cancelled)

使用支持 CryoFailureHandling 的拦截器处理 intercept*** 响应时
→ 已配置且完成失效退出时通知 onSessionExpired，否则走 handleFailure
→ failure（当前请求，可选）
```

### 升级迁移

登录状态与凭证迁移详见[登录会话](#登录会话)。

- `intercept***` 的字符串回调已移除。将 `failed: { message in print(message) }` 改为 `failure: { failure in print(failure.message) }`。只处理成功时可省略 `failure`。直接调用 `response***` 仍使用 `failed: (CryoError) -> Void`。
- 使用 `successCode`、`successDataKey` 或自定义字段名的旧版 `DefaultInterceptor` 初始化器已移除。请用 `isSuccess`、`extractData` 和 `extractFailureReason` 闭包指定业务规则。
- 直接实现 `TokenManagerProtocol` 时必须提供 `clearToken()`，清除内存和持久化凭证。`DefaultTokenManager` 已提供内存清除实现。
- 原有 `success` 回调、业务数据提取和模型解析方式不变。
- `handleFailure` 只属于当前请求使用的拦截器；未配置拦截器，或自定义拦截器未实现 `CryoFailureHandling` 时，不会调用。
- `DefaultInterceptor.handleFailure` 默认为空实现，不重写时不会产生额外动作。
- 全局 `handleFailure` 不会吞掉当前请求的局部失败回调。
- 详细变更记录见 [CHANGELOG.md](CHANGELOG.md)。

## 进阶示例

### 1) 初始化

```swift
import Foundation
import CryoNet
import SwiftyJSON

/// App 的通用响应规则。将多行闭包提取为方法，便于阅读、复用和单元测试。
private enum AppResponsePolicy {
    static func extractData(_ json: JSON, originalData: Data) -> Result<Data, Error> {
        JSON.extractDataFromJSON(json["data"], originalData: originalData)
    }

    static func isSuccess(_ json: JSON) -> Bool {
        json["code"].intValue == 0
    }

    static func extractFailureReason(_ json: JSON, originalData: Data) -> String? {
        json["msg"].string
    }

    static func handleFailure(_ failure: CryoFailure, request: URLRequest?) {
        // 本方法不保证在主线程执行，UI 操作需切换到 MainActor。
        print(failure.message, request?.url?.absoluteString ?? "")
    }
}

let cryoNet = CryoNet { config in
    config.baseURL = "https://api.example.com"
    config.defaultTimeout = 30
    config.basicHeaders = [
        .init(name: "Content-Type", value: "application/json")
    ]
    config.tokenManager = DefaultTokenManager()
    config.interceptor = DefaultInterceptor(
        extractData: AppResponsePolicy.extractData,
        isSuccess: AppResponsePolicy.isSuccess,
        extractFailureReason: AppResponsePolicy.extractFailureReason,
        handleFailure: AppResponsePolicy.handleFailure
    )
}
```

只有一行且不需要复用的规则可以直接保留在初始化闭包中；多行解析、全局失败动作和需要单元测试的规则，建议像上例一样提取为具名方法。

你也可以在初始化 `CryoNet` 时不配置全局拦截器。
这种情况下：
- 普通 `response***` 系列仍可正常使用。
- 如果要使用 `intercept***` 系列，请在 `request(..., interceptor:)` 为该请求显式传入拦截器。
- 未配置拦截器却调用 `intercept***` 时会直接失败（错误信息：`未配置拦截器，请使用response***获取响应数据`）。

### 2) 定义请求

```swift
import Alamofire

struct API {
    static let newsList = RequestModel(
        path: "/news/list",
        method: .get,
        encoding: .urlDefault,
        explain: "新闻列表"
    )
}
```

### 3) 发起请求

```swift
cryoNet.request(API.newsList, parameters: ["page": 1])
    .responseJSON { json in
        print(json)
    } failed: { error in
        print(error.localizedDescription)
    }
```

## 响应处理

`request(...)` 返回 `CryoResult`，可按需选择解析方式。

### 直接解析完整响应

```swift
cryoNet.request(API.newsList)
    .responseData { data in }
    .responseJSON { json in }
    .responseModel(type: MyDecodable.self) { model in }
    .responseModelArray(type: MyDecodable.self) { list in }
```

### 使用 SwiftyJSON 模型解析

```swift
struct NewsItem: JSONParseable, Codable, Sendable {
    let title: String
    init?(json: JSON) {
        self.title = json["title"] ?? ""
    }
}

cryoNet.request(API.newsList)
    .responseJSONModelArray(type: NewsItem.self) { list in
        print(list.count)
    }
```

### 使用拦截器后的业务数据

```swift
cryoNet.request(API.newsList)
    .interceptJSONModelArray(type: NewsItem.self) { list in
        // list 来自初始化CryoNet配置的拦截器或发送请求时配置的拦截器提取后的数据
    } failure: { failure in
        print(failure.message)
    }

// 注意：如果未配置拦截器，intercept*** 会直接失败，
// 错误信息为：未配置拦截器，请使用response***获取响应数据
```

`interceptModelArray` 使用 `JSONDecoder`，因此模型必须实现 `Codable`；
`interceptJSONModelArray` 使用 SwiftyJSON，模型必须实现 `JSONParseable`。
模型协议与 API 不匹配时，Xcode 可能不会补全或高亮对应方法。

Async 写法使用 `do/catch` 捕获失败：

```swift
Task {
    do {
        let list = try await cryoNet
            .request(API.newsList)
            .interceptJSONModelArrayAsync(NewsItem.self)

        await MainActor.run {
            self.newsList = list
        }
    } catch {
        guard let failure = error as? CryoFailure else {
            print(error.localizedDescription)
            return
        }

        switch failure.kind {
        case .authenticationExpired:
            print("登录状态已失效")

        case .http:
            print("HTTP 错误：\(failure.statusCode ?? -1)")

        case .business:
            print("业务错误：\(failure.businessCode ?? -1)")

        default:
            print(failure.message)
        }
    }
}
```

### 为什么推荐配置响应拦截器

一般情况下,业务接口返回结构都比较统一，例如：

```json
{
  "code": 0,
  "msg": "ok",
  "data": {
    "title": "CryoNet"
  }
}
```

如果不使用响应拦截器，每个请求都需要重复写：
- 判断 `code` 是否成功
- 读取失败文案 `msg`
- 从包裹结构中手动取 `data`
- 再把 `data` 转成模型

配置一次 `DefaultInterceptor` 后，这些通用逻辑就会沉到网络层：
- `isSuccess` 统一判断业务成功条件
- `extractFailureReason` 统一提取 HTTP 2xx 下的业务错误信息
- `extractData` 统一提取真正业务数据

业务层拿到的就是“可直接使用的数据”：

```swift
cryoNet.request(API.newsList)
    .interceptModel(type: NewsItem.self) { model in
        // 这里通常已经是 data 对应的模型，不再关心 code/msg
        print(model)
    } failure: { failure in
        print(failure.message)
    }
```

这样做的好处：
- 减少重复解析代码，接口越多收益越明显
- 统一错误处理口径，避免不同页面提示不一致
- 业务层更专注“功能逻辑”，而不是“响应结构细节”
- 后端字段调整时，通常只需改一处拦截配置

#### 和“每次请求后手动调用通用方法”有什么区别

这是一个很常见的疑惑：
- "我已经有 `parseResponse(data)`，是不是就不需要拦截器了？"
- "只要团队约定好都调用这个方法，不也一样吗？"

结论是：思路类似，但落地效果通常不一样。

手动通用方法更像“约定”；响应拦截器更像“机制”。
- 执行时机不同：拦截器在网络层统一生效；手动方法依赖每个调用点自觉调用，容易漏。
- 约束力度不同：`intercept***` 链路天然只暴露业务数据；手动方法无法强约束所有人都走同一入口。
- 错误口径不同：拦截器可统一网络错误/HTTP错误/业务错误的优先级与文案；手动方法常出现页面各自处理。
- 维护成本不同：后端结构变化时，拦截器一般改一处；手动方法模式下常要排查多个调用点。

可以简单理解为：
- 个人项目或接口很少：手动方法可用。
- 团队协作、接口多、迭代快：拦截器更稳，更不容易出现“某个页面忘记处理 code/msg”的问题。

## 拦截器与 Token

### 默认行为说明（重要）

- HTTP 响应优先：收到 HTTP 响应时，非 `2xx` 直接失败，不进入业务 `isSuccess` 判断。
- 网络层错误：HTTP `2xx` 或未收到 HTTP 响应时，再处理超时、断网、DNS/TLS、请求取消等错误。
- 业务层最后：仅在 HTTP `2xx` 且 JSON 可解析时，才会执行 `isSuccess`。
- `isSuccess` 默认值：未配置时默认返回 `true`（即业务层默认成功）。
- `extractFailureReason` 调用时机：HTTP 2xx 且 `isSuccess == false` 时调用。配置 `useSession` 后也会用于非 2xx 的 JSON 正文。
- `extractFailureReason` 默认逻辑：尝试 `message/msg/error/reason/detail`，取不到使用兜底文案。
- 拦截器优先级：`request(..., interceptor:)` 传入的请求级拦截器优先；未传时按 RequestModel.interception 选择，默认继承客户端。
- 未配置拦截器时：所有 `intercept***` 系列接口直接失败，提示使用 `response***` 系列接口。

### 默认 HTTP 错误映射

| HTTP 状态码 | `NSError.domain` | `NSError.code` | 默认文案 |
| --- | --- | ---: | --- |
| 400 | `ClientError` | 400 | 请求参数错误 |
| 401 | `AuthError` | 401 | 身份验证失败 |
| 403 | `AuthError` | 403 | 访问被拒绝 |
| 404 | `ClientError` | 404 | 资源未找到 |
| 405 | `ClientError` | 405 | 方法不被允许 |
| 500...599 | `ServerError` | 原始状态码 | 服务器错误 |
| 其他非 2xx | `HTTPError` | 原始状态码 | 未知HTTP错误 |

HTTP 错误的 `userInfo` 会尽可能包含：

```swift
let nsError = error as NSError
let statusCode = nsError.userInfo["statusCode"] as? Int
let responseCode = nsError.userInfo["responseCode"] as? Int
let responseData = nsError.userInfo["responseData"] as? Data
let originalData = nsError.userInfo["originalData"] as? Data
let underlyingError = nsError.userInfo[NSUnderlyingErrorKey] as? Error
```

### 便捷配置（推荐）

```swift
let interceptor = DefaultInterceptor(
    extractData: { json, originalData in
        JSON.extractDataFromJSON(json["result"], originalData: originalData)
    },
    isSuccess: { json in
        // 告诉拦截器，响应的数据结构中 code 字段为 200 时表示请求成功
        json["code"].intValue == 200
    },
    extractFailureReason: { json, _ in
        json["message"].string
    }
)
```

### 统一失败模型

`CryoFailure` 为全局处理和当前请求提供相同的结构化信息：

| 属性 | 说明 |
| --- | --- |
| `kind` | 失败类别，包含认证失效、HTTP、业务、网络、解析、取消等 |
| `message` | 用于日志或用户提示的错误文案 |
| `statusCode` | HTTP 状态码，无 HTTP 响应时为 `nil` |
| `businessCode` | 服务端业务错误码 |
| `authenticationRevision` | 请求首次适配时捕获的认证会话 UUID revision |
| `responseData` | 服务端原始响应体 |
| `underlyingError` | Alamofire、URLSession 或解析器的底层错误 |

`CryoFailure.Kind` 包含：

- `.authenticationExpired`：HTTP 401 等认证失效。
- `.http`：其他 HTTP 非 `2xx`。
- `.business`：HTTP 成功，但业务成功判断未通过。
- `.network`：超时、断网、DNS、TLS 等网络失败。
- `.decoding`：JSON 或模型转换失败。
- `.cancelled`：请求被取消。
- `.interceptorMissing`：未配置拦截器却调用 `intercept***`。
- `.unknown`：其他未归类错误。

未传 keyPath 时，以下四个接口的适用场景如下。

| API | 成功时解析的数据 | 典型用途 |
| --- | --- | --- |
| `interceptModel` | `extractData` 提取后的业务数据 | 单个业务模型 |
| `interceptModelArray` | `extractData` 提取后的业务数组 | 业务列表 |
| `interceptModelCompleteData` | 服务端完整 JSON 响应体 | 需要 `code/message/data` 包装层的模型 |
| `interceptJSON` | 服务端完整 JSON 响应体 | 需要手动读取完整 JSON |

`完整响应体` 指 HTTP `2xx` 且业务成功时的服务端完整 JSON。底层对应 `interceptResponseWithCompleteData`；业务方通常使用 `interceptModelCompleteData` 或 `interceptJSON`。

### 拦截器的单一全局失败入口

简单应用可以直接在 `DefaultInterceptor` 初始化时传入 `handleFailure`，无需为全局失败处理单独创建子类：

```swift
let interceptor = DefaultInterceptor(
    extractData: AppResponsePolicy.extractData,
    isSuccess: AppResponsePolicy.isSuccess,
    extractFailureReason: AppResponsePolicy.extractFailureReason,
    handleFailure: AppResponsePolicy.handleFailure
)
```

需要复杂依赖、内部状态或扩展其他拦截行为时，再继承 `DefaultInterceptor` 并重写 `handleFailure`。两种方式都会统一处理使用该拦截器的 `intercept***` 请求产生的 HTTP、业务、网络和解析失败。同步回调与 async/await 调用的规则相同。

`response***` 系列是不经过业务响应拦截的直接响应 API，不属于这个全局入口的触发范围。

```swift
import CryoNet
import Foundation

/// App 全局会话与提示协调器。
/// 实际项目中可以替换为路由器、Toast 管理器或依赖注入服务。
@MainActor
final class AppSessionCoordinator {
    static let shared = AppSessionCoordinator()

    func requireLogin() {
        // 清理本地会话并跳转登录页
    }

    func showMessage(_ message: String) {
        // 展示 Toast / Alert
    }
}

/// 全局业务拦截器。
final class AppInterceptor: DefaultInterceptor, @unchecked Sendable {
    override func handleFailure(_ failure: CryoFailure, request: URLRequest?) {
        // 响应回调不保证在主线程，UI 动作需要切换到 MainActor。
        Task { @MainActor in
            if failure.statusCode == 401 || failure.businessCode == 10001 {
                AppSessionCoordinator.shared.requireLogin()
                return
            }

            switch failure.kind {
            case .http where failure.statusCode == 403:
                AppSessionCoordinator.shared.showMessage("没有访问权限")
            case .http where (500...599).contains(failure.statusCode ?? 0):
                AppSessionCoordinator.shared.showMessage("服务器异常，请稍后再试")
            case .business:
                AppSessionCoordinator.shared.showMessage(failure.message)
            default:
                break
            }
        }
    }
}
```

`handleFailure` 可能从非主线程调用，UI 操作需要显式切换到 `MainActor`。多个并发请求可能同时返回登录失效，建议会话管理器对退出登录动作做幂等保护。

#### 并发安全注意事项

`CryoFailure` 是每次失败独立创建的不可变值，`businessCode` 不是全局变量，多个请求或多个 `CryoNet` 实例之间不会相互覆盖。但 `handleFailure` 可能被多个并发请求同时调用，因此需要对以下共享动作自行保证幂等与线程安全：

- 清理登录信息与跳转登录页。
- 展示 Toast 或 Alert。
- 写入共享状态或数据库。
- 上报错误日志与监控事件。

登录态有两种接入方式，优先选择简单的。

##### 方式一：使用自己的登录态管理

如果 App 已经有 `AppSession`、`AuthManager`、`UserManager` 等登录态管理，并且它们已经能保证退出登录幂等，可以不配置 `authenticationSession`：

```swift
let cryoNet = CryoNet { config in
    config.interceptor = DefaultInterceptor(
        extractData: AppResponsePolicy.extractData,
        isSuccess: AppResponsePolicy.isSuccess,
        extractFailureReason: AppResponsePolicy.extractFailureReason,
        extractBusinessCode: AppResponsePolicy.extractBusinessCode,
        handleFailure: { failure, _ in
            let needLogout =
                failure.statusCode == 401 ||
                failure.businessCode == 10001

            guard needLogout else { return }

            Task { @MainActor in
                AppSession.shared.logoutIfNeeded()
            }
        }
    )
}
```

这种方式最轻量，框架只负责把失败标准化为 `CryoFailure`，登录态并发保护由你的业务层负责。

##### 方式二：使用框架登录态保护

框架提供可选的 `DefaultAuthenticationSessionManager` Actor，用于原子维护登录状态和 UUID 会话 revision。revision 仅用于相等性比较：登录、退出或切换账号后生成新的 UUID；请求首次适配时会捕获当时的 revision，并保存到 `CryoFailure.authenticationRevision`。

这种方式适合希望框架帮助处理以下问题的场景：

- 多个请求同时返回登录失效时，只执行一次退出登录。
- 旧请求延迟返回登录失效时，不踢掉用户后来重新登录的新会话。
- 不想在拦截器里维护 `isLoggingOut` 等可变状态。

推荐使用同步初始化，不需要 `await`。注意这里读取的是 App 启动时的初始 Token，用于初始化运行期登录态；后续登录、退出或切换账号时，需要显式调用 `markAuthenticated()` / `markLoggedOut()` 同步状态：

```swift
let initialToken = AppSession.shared.token
let tokenManager = DefaultTokenManager(token: initialToken)

let authenticationSession = DefaultAuthenticationSessionManager(
    isAuthenticated: initialToken != nil
)

let cryoNet = CryoNet { config in
    config.tokenManager = tokenManager
    config.interceptor = DefaultInterceptor(
        extractData: AppResponsePolicy.extractData,
        isSuccess: AppResponsePolicy.isSuccess,
        extractFailureReason: AppResponsePolicy.extractFailureReason,
        extractBusinessCode: AppResponsePolicy.extractBusinessCode,
        authenticationSession: authenticationSession,
        handleFailure: { failure, _ in
            let needLogout =
                failure.statusCode == 401 ||
                failure.businessCode == 10001

            guard needLogout else { return }

            Task {
                // 自动使用 failure.authenticationRevision 做会话一致性校验。
                guard await authenticationSession.beginLogoutIfCurrent(
                    for: failure
                ) else {
                    return
                }

                await MainActor.run {
                    AppSession.shared.clear()
                    AppRouter.shared.showLogin()
                }

                await tokenManager.clearToken()
                await authenticationSession.markLoggedOut()
            }
        }
    )
}
```

登录成功后，用户先持久化 Token，再更新框架运行期状态：

```swift
AppSession.shared.saveToken(newToken)
await tokenManager.setToken(newToken)
await authenticationSession.markAuthenticated()
```

主动退出登录时同样建议同步清理：

```swift
AppSession.shared.clear()
await tokenManager.clearToken()
await authenticationSession.markLoggedOut()
```

如果 App 启动时必须异步读取 Token，也可以使用 `DefaultAuthenticationSessionManager.restore(using:)`，但它不能放在全局变量初始化中，因为 Swift 全局变量初始化不能 `await`。多数 App 推荐用 `initialToken + isAuthenticated:` 同步初始化，把 Token 持久化读写继续交给自己的账号系统或 `TokenManagerProtocol`。

用户也可以实现 `AuthenticationSessionManaging`，使用自己的 Actor、Keychain、UserDefaults、数据库或账号系统。自定义实现必须保证 `beginLogoutIfCurrent(expectedRevision:)` 中的 revision 比较与状态切换是原子操作。

```swift
actor AppAuthenticationSession: AuthenticationSessionManaging {
    private var state: AuthenticationState
    private var revision = UUID()

    init(hasPersistedToken: Bool) {
        state = hasPersistedToken ? .authenticated : .unauthenticated
    }

    func snapshot() -> AuthenticationSnapshot {
        AuthenticationSnapshot(state: state, revision: revision)
    }
    func beginLogoutIfCurrent(expectedRevision: UUID?) -> Bool {
        if let expectedRevision, expectedRevision != revision {
            return false
        }
        guard state == .authenticated else {
            return false
        }
        state = .loggingOut
        return true
    }
    // 已认证（登录）
    func markAuthenticated() {
        revision = UUID()
        state = .authenticated
    }
    // 退出登录
    func markLoggedOut() {
        // 可在调用本方法前由用户自己的账号系统清除持久化 Token。
        revision = UUID()
        state = .unauthenticated
    }
}
```

如果多个 `CryoNet` 实例或不同拦截器共享同一登录状态，应注入同一个 `AuthenticationSessionManaging` 实例。不要在拦截器中保存 `currentBusinessCode`、`currentFailure` 等可变的“当前请求”状态。

状态与 revision 规则：

- `.authenticated`：允许一次调用原子切换到 `.loggingOut`。
- `.loggingOut`：并发登录失效请求不再重复执行退出操作。
- `.unauthenticated`：忽略后续登录失效请求。
- `markAuthenticated()`：生成新 UUID revision 并切换为已登录。
- `markLoggedOut()`：生成新 UUID revision 并切换为未登录。
- 旧请求携带的 revision 与当前 revision 不一致时，不能退出当前新会话。
- revision 通常不需要持久化；App 重启后旧进程请求已不存在，启动时重新生成 UUID 即可。

以下描述适用于未设置专属失效回调的客户端。HTTP 401 仍会先由 Alamofire `RequestRetrier` 尝试刷新 Token 并重试；只有刷新失败或重试后仍然失败才进入 `handleFailure`。HTTP 200 下的业务登录失效码会直接进入 `handleFailure`。如果该业务码也需要自动刷新并重放原请求，则需要额外的异步业务重试机制，不建议在 `handleFailure` 中直接重放 `URLRequest`。

> `handleFailure` 不依赖局部 `failure` 闭包，但仍需要通过 `interceptModel`、`interceptJSON` 等响应 API 消费响应，才能解析服务端业务状态。仅创建 `request()` 而不注册任何响应处理时，业务 JSON 不会被解析。

### 完整接入示例

以如下服务端响应为例：

```json
{
  "code": 0,
  "message": "success",
  "data": {
    "id": 1001,
    "name": "CryoNet"
  }
}
```

1. 定义业务模型和请求：

```swift
import Alamofire
import CryoNet

struct User: Codable {
    let id: Int
    let name: String
}

struct APIResponse<T: Codable>: Codable {
    let code: Int
    let message: String
    let data: T
}

enum API {
    static let userDetail = RequestModel(
        path: "/users/detail",
        method: .get,
        encoding: .urlDefault,
        explain: "用户详情"
    )
}
```

2. 创建全局拦截器并配置 `CryoNet`：

```swift
let appInterceptor = AppInterceptor(
    extractData: { json, originalData in
        // interceptModel / interceptModelArray 成功时只返回 data 字段。
        JSON.extractDataFromJSON(json["data"], originalData: originalData)
    },
    isSuccess: { json in
        // 只有 HTTP 2xx 才会执行该业务成功判断。
        json["code"].intValue == 0
    },
    extractFailureReason: { json, _ in
        // HTTP 2xx 但 code != 0 时，生成 BusinessError 文案。
        json["message"].string
    },
    extractBusinessCode: { json, _ in
        // 保存到 CryoFailure.businessCode，供全局 handleFailure 判断。
        json["code"].int
    }
)

let cryoNet = CryoNet { config in
    config.baseURL = "https://api.example.com"
    config.defaultTimeout = 30
    config.basicHeaders = [
        .init(name: "Content-Type", value: "application/json")
    ]
    config.tokenManager = DefaultTokenManager(token: AppSession.shared.token)
    config.interceptor = appInterceptor
}
```

3. 只解析 `data` 字段。全局失败处理不依赖局部失败回调：

```swift
cryoNet.request(
    API.userDetail,
    parameters: ["id": 1001]
)
.interceptModel(
    type: User.self,
    success: { user in
        // HTTP 2xx + code == 0 + User 解码成功。
        print("用户: \(user.name)")
    }
)
```

4. 当前页面需要额外处理时，再传入结构化 `failure` 回调：

```swift
cryoNet.request(API.userDetail, parameters: ["id": 1001])
    .interceptModel(
        type: User.self,
        success: { user in
            updateUI(user)
        },
        failure: { failure in
            // 全局 handleFailure 已经先执行。
            stopLoading()

            switch failure.kind {
            case .network:
                showRetryButton()
            case .decoding:
                print("解析失败: \(failure.message)")
            default:
                break
            }
        }
    )
```

5. 如果模型需要包含 `code/message/data` 完整包装层，使用 `interceptModelCompleteData`：

```swift
cryoNet.request(API.userDetail, parameters: ["id": 1001])
    .interceptModelCompleteData(
        type: APIResponse<User>.self,
        success: { response in
            print(response.code)
            print(response.message)
            print(response.data.name)
        },
        failure: { failure in
            print("请求失败: \(failure.message)")
        }
    )
```

全局与局部处理的职责建议：

- `handleFailure`：处理退出登录、全局提示、日志、监控上报等所有请求的公共动作。
- `failure(CryoFailure)`：当前页面停止 loading、展示空态、提供重试按钮等局部动作。

### 不使用 `DefaultInterceptor` 时如何配置

你可以直接实现 `RequestInterceptorProtocol`，完全自定义请求与响应处理逻辑。如果仍需要统一全局失败入口，同时实现 `CryoFailureHandling`。

你也可以继承 `DefaultInterceptor`，只重写你关心的部分（例如 `isResponseSuccess`、`extractSuccessData`、`handleCustomError`）。

```swift
import Alamofire
import CryoNet

final class MyCustomInterceptor: RequestInterceptorProtocol, CryoFailureHandling, @unchecked Sendable {
    func interceptRequest(_ urlRequest: URLRequest, tokenManager: TokenManagerProtocol) async -> URLRequest {
        var request = urlRequest
        if let token = await tokenManager.getToken() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    func interceptResponse(_ response: AFDataResponse<Data?>) -> Result<Data, Error> {
        if let httpResponse = response.response, !(200..<300).contains(httpResponse.statusCode) {
            return .failure(NSError(domain: "HTTPError", code: httpResponse.statusCode))
        }
        if let error = response.error { return .failure(error) }
        guard let data = response.data else {
            return .failure(NSError(domain: "DataError", code: -1))
        }
        // 这里可按你的业务结构自行判断成功/失败并返回最终 Data
        return .success(data)
    }

    func interceptResponseWithCompleteData(_ response: AFDataResponse<Data?>) -> Result<Data, Error> {
        interceptResponse(response)
    }

    func handleFailure(_ failure: CryoFailure, request: URLRequest?) {
        // 统一处理使用当前拦截器的 intercept*** 最终失败
    }
}
```

继承 `DefaultInterceptor` 示例：

```swift
import CryoNet
import SwiftyJSON

final class MyBusinessInterceptor: DefaultInterceptor, @unchecked Sendable {
    override func isResponseSuccess(json: JSON) -> Bool {
        json["status"] == "ok"
    }

    override func extractSuccessData(from json: JSON, data: Data) -> Result<Data, Error> {
        JSON.extractDataFromJSON(json["result"], originalData: data)
    }
}
```

### 自定义 Token 管理

```swift
actor MyTokenManager: TokenManagerProtocol {
    private var token: String?
    func getToken() async -> String? { token }
    func setToken(_ newToken: String) async { token = newToken }
    func clearToken() async { token = nil }
    func refreshToken() async -> String? { nil }
}
```

## 会话、鉴权与日志

```swift
import Alamofire
import CryoNet

let credentials = DefaultTokenManager()
let auth = DefaultInterceptor()
let net = CryoNet { config in
    config.baseURL = "https://api.example.com"
    config.session = Session.default
    config.tokenManager = credentials
    config.interceptor = auth
    config.logging.level = .metadata
    config.logging.sensitiveKeys = ["pin", "mobile"]
    config.logging.bodyLimit = 512
    config.logging.output = { print($0) }
}

let config = net.getConfiguration()
let downloads = DownloadManager(
    baseURL: URL(string: config.baseURL),
    interceptor: auth, tokenManager: credentials,
    session: config.session, logging: config.logging
)
```

- 普通请求、单次流和 SSE 复用配置中的会话，默认是 `Session.default`。上传下载管理器及实例池可传入相同的 `session`、`interceptor`、`tokenManager` 和 `logging`。实例池按标识复用首次配置，切换账号时请先取消旧任务并移除旧实例。CryoNet 会主动启动请求，包括传入禁用自动启动的会话时。
- 示例中的默认凭证管理器不会自行刷新。接入时实现 `refreshToken()`，成功后先存储新值再返回，失败返回 nil 或空字符串。相同管理器和登录 revision 的并发 401 共享一次刷新。值类型管理器可通过 `refreshIdentity` 返回同一凭证存储对象，未提供时独立刷新。请让刷新接口避开业务重试链，并确保可重放的写操作具有幂等保护。
- 配置 `AuthenticationSessionManaging` 后，仅已登录且 revision 相同的请求参与刷新。刷新结果写入业务存储前也应核对账号，防止退出后写回过期凭证。取消某个请求不会中断其他请求等待的刷新。
- 取消 Swift Task 会结束当前异步订阅。通过同一 `CryoResult` 或 `CryoStreamResult` 注册的最后一个消费者取消时会取消底层请求。直接操作底层 Alamofire 请求的订阅不在此计数内。
- 网络日志默认 `.off`，仅 DEBUG 构建可开启。`.metadata` 记录请求 ID、主机、方法、HTTP 状态和耗时，SSE 记录握手耗时。`.debug` 额外记录脱敏的请求头和 JSON 预览。内置规则覆盖 Authorization、Cookie、Token、密码等字段，可按业务追加敏感键。预览默认 1024 字符，超过 256 KiB 或非 JSON 的正文仅记录大小。不会打印 URL 路径、查询串、完整 cURL 和流式消息正文。

## 前台实时消息（SSEClient）

将已配置的 `CryoNet` 实例传入，按账号持有一个订阅。App 在进入前台时调用 `activate()`，进入后台时调用 `deactivate()`，退出或切换账号时取消并销毁旧实例。

```swift
import CryoNet

@MainActor
final class OrderMessages {
    private let stream: SSEClient

    init(net: CryoNet) {
        stream = net.sseClient(path: "/events")
    }

    func activate() {
        stream.connect { update in
            switch update {
            case .connected: print("已连接")
            case .event(let message):
                print(message.event, message.id as Any, message.data)
            case .reconnecting(let seconds, _): print("等待重连", seconds)
            case .failed(let failure): print(failure.message)
            case .closed: print("订阅已结束")
            }
        }
    }

    func deactivate() { stream.cancel() }
}
```

- GET 地址由 `baseURL + path` 得到。默认复用 CryoNet 配置中的会话、基础请求头和请求拦截器，可传 `headers` 覆盖业务头。等待数据默认超时 60 秒。自定义 Session 建议关闭额外的自动重试。
- 回调在主线程，闭包中引用持有者时用 `[weak self]`。重复连接无效，`cancel()` 静默停止，保留内存中的 `lastEventID`。不要在 `.reconnecting` 中再次启动连接。
- 配有拦截器时，401 最多尝试一次共享刷新，Token 管理器需保存新值供下一次请求适配。刷新失败或再次 401 时触发一次 `.failed`。订阅通过上述回调报告状态，不调用普通请求的全局失败回调。绑定会话时非 2xx 握手会提取错误字段，可触发专属失效通知。配置认证会话时，重新连接前若发现 revision 已变或正在退出，会静默停止。
- 正常断流、超时、断网等暂时性连接错误和 HTTP 408、429、500、502、503、504 会自动重连。首次等待 1 秒，之后翻倍，最长 60 秒，收到消息后重置。服务端 `retry` 以毫秒指定基础间隔，限制在 0.5～60 秒。`autoReconnect: false` 关闭断线重连。204 正常结束，403、错误的响应类型、TLS 错误等终止订阅。

### 可选策略与续传

```swift
@MainActor
func makeSubscription(net: CryoNet, savedID: String?) -> SSEClient {
    let policy = SSEConfiguration(
        initialDelay: 1, minimumDelay: 0.5, maximumDelay: 60,
        jitter: 0.2, maximumRetries: 8,
        maximumLineBytes: 256 * 1024, maximumEventBytes: 1024 * 1024
    )
    return net.sseClient(path: "/events", configuration: policy, lastEventID: savedID)
}
```

- `state` 可读取当前阶段。解析在独立串行队列执行，事件和状态回调按序回到主线程。默认单行上限 256 KiB，单事件上限 1 MiB，超限以 `.failed` 终止。
- 默认无限次重连且无抖动。示例允许连续重连 8 次，每次随机增加至多 20% 等待时间。有效的 `Retry-After` 秒数或 HTTP 日期可将等待时间延长到超过退避上限，最长一天。重连次数耗尽后，正常 EOF 返回 `.closed`，错误返回 `.failed`。
- `lastEventID` 只在内存保留。跨启动续传时，由 App 按账号和订阅保存已处理的游标，并在初始化时传入。不要把另一个账号的游标带到新会话。

### 服务端续传约定

返回 HTTP 200 和 `Content-Type: text/event-stream`，按 [SSE 规范](https://html.spec.whatwg.org/multipage/server-sent-events.html#event-stream-interpretation) 使用 UTF-8，每条消息以空行结束并及时刷新，关闭代理缓冲。空闲时可每 15 秒发送一次 `: ping\n\n`。

```text
id: 42
event: order.updated
data: {"orderId":"A12","status":"paid"}

```

每条需补发的消息应带稳定、唯一的 ID。重连将最近完整事件块的非空 ID 放入 `Last-Event-ID`，空 `id:` 清除游标。服务端需按账号和订阅范围保存历史，按顺序补发该 ID **之后** 的消息，再衔接实时流。客户端不会自动推断丢失内容，也不会过滤合法的同 ID 消息。应按事件 ID 和版本幂等处理重复消息，首次启动、游标过期或历史不可用时通过普通 HTTP 同步订单和未读数。

## 流式请求（SSE / JSON / Decodable）

以下为单次流式请求接口。需要事件类型、续传或自动重连时使用上面的 `SSEClient`。

```swift
let streamModel = RequestModel.streamRequest(path: "/stream", method: .get)
let stream = cryoNet.streamRequest(streamModel)

Task {
    do {
        for try await event in stream.sseStream() {
            print("SSE:", event)
        }
    } catch {
        print(error)
    }
}
```

`dataStream()` 直接提供网络块。其他模型流收到首批数据后读取 MIME 类型，`text/event-stream` 共用 SSE 解析器，`application/json` 和 `+json` 在正常结束后解码完整文档，NDJSON 按 LF 或 CRLF 分行，未知类型的模型流按行解码。JSON 文档或单行上限为 16 MiB。需要强制逐行时使用 `lineDelimitedDecodableStream`。取消和解析错误不会触发单次流自动重连。

可用流接口：
- `dataStream()`
- `jsonStream()`
- `modelStream(_:)`
- `decodableStream(_:)`
- `lineDelimitedDecodableStream(_:)`
- `sseStream()`
- `sseModelStream(_:)`
- `sseDecodableStream(_:)`

## 批量下载

下载与上传暂停时释放并发名额，恢复时继续原请求。取消或失败后调用 `resumeTask` 会从头重试，未提供跨进程断点续传。删除和取消都会忽略旧请求的迟到回调。下载先写同目录临时文件，通过 HTTP 2xx 校验后才替换目标文件。成功文件按 URL 处理，HTTP 错误正文最多读取 64 KiB。

下载与基础 `CryoNetConfiguration` 解耦，使用 `DownloadManager` 单独管理。

推荐流程：
- 创建 manager（设置并发数、可选 `baseURL`/全局 headers）
- 注册回调（任务状态、任务分组、整体进度）
- 批量创建并启动任务（`batchDownload`）或先注册再启动（`batchAddTasks` + `batchStart`）
- 根据业务控制任务（暂停/恢复/取消/移除）
- 通过查询方法读取当前任务分组（active/completed/failed/cancelled）

常用控制方法说明：
- `batchPause(ids:)`：暂停任务，可 `batchResume(ids:)` 恢复
- `batchCancel(ids:shouldDeleteFile:)`：取消任务，任务记录保留，可重新 `batchStart(ids:)`
- `batchRemove(ids:shouldDeleteFile:)`：彻底移除任务记录（可选删除本地文件）
- `removeAllTasks(shouldDeleteFile:)`：清空所有任务记录

非闭包获取状态：
- 下载支持 `DownloadManagerDelegate`，可以不用链式闭包
- 适合在 `ViewModel`/`Controller` 中统一接收状态事件

```swift
final class MyDownloadDelegate: DownloadManagerDelegate {
    func downloadDidUpdate(task: DownloadTask) {
        print("单任务:", task.id, task.state.rawValue, task.progress)
    }
    func downloadManagerDidUpdateActiveTasks(_ tasks: [DownloadTask]) {
        print("活跃任务数:", tasks.count)
    }
    func downloadManagerDidUpdateCompletedTasks(_ tasks: [DownloadTask]) {
        print("已完成任务数:", tasks.count)
    }
    func downloadManagerDidUpdateFailureTasks(_ tasks: [DownloadTask]) {
        print("失败任务数:", tasks.count)
    }
    func downloadManagerDidUpdateCancelTasks(_ tasks: [DownloadTask]) {
        print("已取消任务数:", tasks.count)
    }
    func downloadManagerDidUpdateProgress(overallProgress: Double, batchState: DownloadBatchState) {
        print("整体进度:", overallProgress, "批量状态:", batchState.rawValue)
    }
}

let delegate = MyDownloadDelegate()
await manager.addDelegate(delegate)
```

闭包获取状态：

```swift
let manager = DownloadManager(identifier: "videos", maxConcurrentDownloads: 3)

await manager
    .onDownloadDidUpdate { task in
        print("单任务:", task.id, task.state.rawValue, task.progress)
    }
    .onActiveTasksUpdate { tasks in
        print("活跃任务数:", tasks.count)
    }
    .onCompletedTasksUpdate { tasks in
        print("已完成任务数:", tasks.count)
    }
    .onFailedTasksUpdate { tasks in
        print("失败任务数:", tasks.count)
    }
    .onCancelTasksUpdate { tasks in
        print("已取消任务数:", tasks.count)
    }
    .onProgressUpdate { overall, batchState in
        print("整体进度:", overall, "批量状态:", batchState.rawValue)
    }

let ids = await manager.batchDownload(
    pathsOrURLs: [
        "https://example.com/a.mp4",
        "https://example.com/b.mp4"
    ],
    destinationFolder: nil,
    saveToAlbum: false
)

// 例如：暂停第一个，恢复全部，取消全部
if let first = ids.first {
    await manager.pauseTask(id: first)
}
await manager.batchResume(ids: ids)
await manager.batchCancel(ids: ids, shouldDeleteFile: false)

// 查询分组结果
let active = await manager.activeTasks()
let completed = await manager.completedTasks()
let failed = await manager.failedTasks()
let cancelled = await manager.cancelledTasks()
print(active.count, completed.count, failed.count, cancelled.count)
```

## 批量上传

上传使用泛型 `UploadManager<Model>`，`Model` 需实现 `JSONParseable`。

推荐流程：
- 先按服务端响应结构配置 `DefaultInterceptor`（决定成功码和数据字段）
- 初始化 `UploadManager<Model>`
- `addTask(files:)` 生成任务，`startTask(id:)` 或 `startAllTasks()` 启动
- 通过 `uploadDidUpdate` / `onProgressUpdate` / 各任务分组回调更新 UI
- 失败后可 `resumeTask(id:)` 或 `batchResume(ids:)` 重试，彻底删除用 `deleteTask(id:)`

常用控制方法说明：
- `pauseTask(id:)` / `resumeTask(id:)`：暂停与恢复
- `cancelTask(id:)`：取消任务（任务记录保留，可恢复）
- `deleteTask(id:)`：删除任务（不可恢复）
- `cancelAllTasks()` / `deleteAllTasks()`：全部取消或全部删除

非闭包获取状态：
- 当前上传管理器未提供 delegate 接口

```swift
final class UploadModel: JSONParseable {
    var url: String = ""
    required init?(json: JSON) {
        self.url = json["url"] ?? ""
    }
}

let uploadManager = UploadManager<UploadModel>(
    uploadURL: URL(string: "https://api.example.com/upload")!,
    parameters: ["key": "xxx"],
    maxConcurrentUploads: 3,
    interceptor: DefaultInterceptor(
        extractData: { json, originalData in
            JSON.extractDataFromJSON(json["data"], originalData: originalData)
        },
        isSuccess: { json in
            json["code"].intValue == 0
        },
        extractFailureReason: { json, _ in
            json["msg"].string
        }
    )
)

await uploadManager
    .uploadDidUpdate { task in
        print("单任务:", task.id, task.state.rawValue, task.progress)
    }
    .onTasksUpdate { tasks in
        print("总任务数:", tasks.count)
    }
    .onActiveTasksUpdate { tasks in
        print("活跃任务数:", tasks.count)
    }
    .onFailureTasksUpdated { tasks in
        print("失败任务数:", tasks.count)
    }
    .onCompletedTasksUpdate { tasks in
        print("完成任务数:", tasks.count)
    }
    .onProgressUpdate { overall, batchState in
        print("整体进度:", overall, "批量状态:", batchState.rawValue)
    }

let file = UploadFileItem(data: imageData, name: "file", fileName: "a.jpg", mimeType: "image/jpeg") // 构造上传文件项（内存数据）
let id = await uploadManager.addTask(files: [file]) // 注册任务，返回任务ID
await uploadManager.startTask(id: id) // 按任务ID启动上传

// 查询任务分组
let active = await uploadManager.activeTasks()
let completed = await uploadManager.completedTasks()
let failed = await uploadManager.failedTasks()
let cancelled = await uploadManager.cancelledTasks()
print(active.count, completed.count, failed.count, cancelled.count)
```

## 说明

- `RequestModel.applyBasicURL = false` 时不会拼接 `baseURL`。
- 超时优先级：`RequestModel.overtime > 0` 时使用请求级超时；否则回退到 `CryoNetConfiguration.defaultTimeout`。
- 批量上传/下载的 URL、headers、并发配置在各自 manager 内独立维护。
- 默认 `DefaultInterceptor` 不强依赖固定字段，建议通过 `isSuccess/extractData/extractFailureReason` 声明业务结构。
- 网络调试日志仅在 `DEBUG` 下按配置输出。
- `DownloadManagerPool.removeManager/removeAll` 与 `UploadManagerPool.removeManager` 为 `async` 方法，调用时需要 `await`，返回时清理已完成。

## 资源

- 项目地址：https://github.com/snoux/CryoNet
- 文档地址：https://snoux.github.io/CryoNet
- 简单Demo: https://gitee.com/snoux/cryo-net-demo.git
