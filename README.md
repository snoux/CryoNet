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
        config.responseConfig = .standard(successCodes: [200])
    }

    var body: some View {
        List {
            if let errorText { Text(errorText) }
            ForEach(lives) { live in Text(live.name) }
        }
        .task {
            let endpoint = CryoEndpoint(path: "/lives.json", method: .get)
            do {
                lives = try await Self.api.request(endpoint)
                    .models(LiveModel.self, keyPath: "list")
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

运行后列表显示「第一场直播」。这里显式指定了 GET，`CryoEndpoint` 的默认方法是 POST。把 keyPath 从 `"list"` 改为 `"missing"` 可以看到解析错误。使用 `rawModel` 等直接读取原文的方法时，无需配置拦截器。

## extractData 到底返回什么

以这个分页响应为例，HTTP 状态来自响应头，JSON 里的 code 是服务端自己定义的业务码。

```json
{"code":200,"data":{"total":100,"list":[]}}
```

1. HTTP 校验通过后，`isSuccess` 收到完整 JSON。这里约定 code 为 200 代表业务成功。失败时直接进入错误处理，不调用 extractData。
2. `extractData` 的第一个参数 `json` 是可按字段访问的完整 JSON，第二个参数 `originalData` 是这段响应体的原始字节。两个参数对应同一份内容。Swift 的 `Data` 表示字节，服务端名为 `data` 的字段可以叫 result、payload 或其他名字。
3. 返回值 `Result<Data, Error>` 有两种情况。`.success(bytes)` 把这些字节交给后续解析，`.failure(error)` 停止解析并报告失败。示例中的 `Result { try json["data"].rawData() }` 将 data 对象重新编码为表示 `{"total":100,"list":[]}` 的字节，抛错时自动得到 failure。没有包装层时省略 extractData 或返回 `.success(originalData)`。
4. 局部 `keyPath: "list"` 在上一步的对象里选出 `[]`，此时写 `"data.list"` 会重复进入 data。最后 `LiveModel.self` 指定数组元素类型，返回值是 `[LiveModel]`。取总数可用 `model(Int.self, keyPath: "total")`。同一服务端的接口可共用提取规则，分别选择列表、总数或整个分页对象。

### 按返回内容选择方法

回调和 async 方法同名。每次调用 `api.request` 都会新建请求。一个结果可以注册多个解析回调。

| 方法 | 取值起点 | 业务校验 |
| --- | --- | --- |
| `data()`、`json()`、`model(T.self)`、`models(T.self)` | extractData 输出，可传 `keyPath` | 按 responseConfig |
| `fullJSON()`、`fullModel(T.self)` | 完整包装，跳过 extractData | 按 responseConfig |
| `rawData()`、`rawJSON()`、`rawModel(T.self)`、`rawModels(T.self)` | 完整响应体 | 跳过 |
| `jsonModel`、`jsonModels` | 提取后的业务 JSON，使用 CryoJSONParseable 或 parser | 按 responseConfig |
| `rawJSONModel`、`rawJSONModels` | 完整 JSON，使用 CryoJSONParseable 或 parser | 跳过 |

前四个方法支持点分路径。`list.0.name` 取第一项的 name。空数组有效，缺字段、越界或类型不匹配会产生 `CryoFailure.Kind.decoding`。字符串节点的 Data 保留 JSON 引号。含点的字段名可用 `json()` 后下标访问。SwiftyJSON 模型方法的 keyPath 仅选择单个字面字段，非数组可能得到空数组。需要严格校验时用 `models`。

`raw` 开头的方法走底层响应路径，保留 HTTP 校验与请求阶段的凭证处理，但跳过业务解析和普通失败分发。需要保留统一错误回调又直接读取完整数据时，设置 `responseConfig: .raw`，再用 `data()` 或 `json()`。

```swift
@MainActor
func loadLives(api: CryoNet) {
    api.request(.init(path: "/lives.json", method: .get))
        .models(LiveModel.self, keyPath: "list", success: { print($0.count) },
                failure: { print($0.message) })
}
```

## 一个客户端访问多个服务

接口省略某项时继承客户端设置，传值只替换对应模块。局部模块不接受 nil。`sendToken` 默认 true，表示有凭证时自动携带。没有凭证也会发送请求。是否需要登录、展示提示或打开登录页由业务代码决定。

```swift
import Foundation
import CryoNet

struct PlatformAdapter: CryoRequestAdapter {
    func adapt(_ request: URLRequest) async throws -> URLRequest {
        var result = request
        result.setValue("ios", forHTTPHeaderField: "X-Platform")
        return result
    }
}

@MainActor
func makeAPI(session: CryoSession) -> CryoNet {
    CryoNet { config in
        config.baseURL = "https://api.example.com"
        config.authSession = session
        config.requestAdapter = PlatformAdapter()
        config.responseConfig = .standard(successCodes: [200], messageKey: "msg")
        config.failureHandler = CryoFailureHandler(
            expiredHTTPStatusCodes: [401],
            expiredBusinessCodes: [10001, 10002], // 示例，请换成服务端约定
            onSessionExpired: { failure in print("会话失效", failure.message) },
            onFailure: { failure in print("请求失败", failure.message) }
        )
    }
}

@MainActor
func endpoints(other: CryoSession) -> [CryoEndpoint] {
    [
        // 不带默认凭证，仍执行 PlatformAdapter 和业务判断
        CryoEndpoint(path: "/login", sendToken: false),
        // 只改响应字段，保留原会话
        CryoEndpoint(path: "/legacy", responseConfig: .standard(
            codeKey: "status", successCodes: [0], dataKey: "result")),
        // 跳过额外适配、读取原文、关闭全局通知，仍维护会话
        CryoEndpoint(path: "/file", method: .get, requestAdapter: .disabled,
                     responseConfig: .raw, failureHandler: .silent),
        // 独立会话和错误规则，仅向可信的固定地址发送该会话凭证
        CryoEndpoint(path: "https://partner.example.org/me", useBaseURL: false,
                     method: .get, authSession: other, responseConfig: .raw,
                     failureHandler: .init(onFailure: { print($0.message) }))
    ]
}
```

- `.standard` 读取顶层业务码和数据字段，默认字段为 code、message、data。成功码需显式提供。`dataKey: ""` 保留整包。自定义规则可用 `CryoResponseConfiguration(extractData:isSuccess:extractFailureReason:extractBusinessCode:)`。默认客户端为 `.raw`。
- 同源由协议、主机和有效端口确定。跨源不继承 defaultHeaders、全局适配器或主会话凭证，仍继承响应和错误规则。显式指定 `useBaseURL: false` 和不同的会话实例才允许跨源自动携带该独立凭证。请勿让不同实例共用同一份密钥。普通请求、单次流和 SSE 拒绝跨源重定向。
- 同源先合并默认头和单次 headers。启用会话或关闭自动凭证时忽略默认 Authorization。有 Token 时自动写入 Bearer，之后执行适配器。`sendToken: false` 跳过自动注入、刷新和失效清理。调用方显式请求头、适配器、Cookie 和自定义 Alamofire Session 仍可自行附加信息，敏感服务请使用隔离的网络会话。
- `onFailure` 接收普通失败，线程不固定。非 2xx 保留 HTTP 状态、原始响应，尽量提取业务码和提示。401 优先尝试刷新一次。最终非 2xx 命中 HTTP 或业务失效码，或 2xx 业务失败命中业务失效码，才会检查会话。403、409 默认不作为 HTTP 失效码。
- `onSessionExpired` 仅在请求版本、Bearer 与当前会话匹配且清理成功时在主执行器通知一次。游客 401、刷新暂时失败、旧请求或清理失败不会触发。`failure.kind` 中的 authenticationExpired 可表示 HTTP 401，不能据此推断已退出。使用 `failure.businessCode`、`statusCode` 和 `message` 区分服务端原因。
- 专属失效通知已处理的失败不再交给普通回调。未设置专属回调时由普通回调接收。`.silent` 沿用失效码并静默维护会话。局部 failure 和 async throws 始终保留。显式创建新的处理器会整体替换该模块，包括失效码。


## 登录会话

`CryoSession` 在主执行器上维护登录状态。只需创建一份会话，页面和网络客户端使用同一实例。将会话赋给 authSession 即可。

### 快速使用共享会话

```swift
import CryoNet

@MainActor
func makeClient() -> CryoNet {
    CryoNet {
        $0.baseURL = "https://api.example.com"
        $0.authSession = .shared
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
        let store = CryoKeychainStore(service: "com.example.app.production")
        let session = CryoSession(store: store)
        self.session = session
        api = CryoNet {
            $0.baseURL = "https://api.example.com"
            $0.authSession = session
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

- `CryoKeychainStore` 保存一个原始 Bearer Token，按 service 和 account（默认 `session-token`）区分账号和环境。也可实现 `CryoTokenStoring` 提供自定义存储。
- 创建会话时同步恢复。恢复只表示本地有凭证。读取失败可检查 `storageError`，解锁后调用 `try session.restore()`。写入、删除失败时会抛错并保留上次成功的会话。
- 需要刷新时，把上例的初始化替换为 `CryoSession(store: store) { old in try await authAPI.refresh(old) }`。其中 `authAPI` 是自有的独立刷新客户端。返回新 Token 会更新存储。临时失败请抛错以保留登录，明确失效时返回 nil。
- 主动调用 `refreshToken()` 失败时返回 nil。自动检测依赖请求响应，不定时轮询服务端。

## 前台实时消息（CryoSSEClient）

将已配置的 `CryoNet` 实例传入，按账号持有一个订阅。App 在进入前台时调用 `activate()`，进入后台时调用 `deactivate()`，退出或切换账号时取消并销毁旧实例。

```swift
import CryoNet

@MainActor
final class OrderMessages {
    private let stream: CryoSSEClient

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

- GET 地址由 `baseURL + path` 得到。默认复用 CryoNet 配置中的会话、基础请求头和请求适配器，可传 `headers` 覆盖业务头。等待数据默认超时 60 秒。自定义 Session 建议关闭额外的自动重试。
- 回调在主线程，闭包中引用持有者时用 `[weak self]`。重复连接无效，`cancel()` 静默停止，保留内存中的 `lastEventID`。不要在 `.reconnecting` 中再次启动连接。
- 启用自动凭证时，401 最多尝试一次共享刷新，Token 管理器需保存新值供下一次请求适配。刷新失败或再次 401 时触发一次 `.failed`。订阅通过上述回调报告状态，不调用普通请求的全局失败回调。绑定会话时非 2xx 握手会提取错误字段，可触发专属失效通知。配置认证会话时，重新连接前若发现 revision 已变或正在退出，会静默停止。
- 正常断流、超时、断网等暂时性连接错误和 HTTP 408、429、500、502、503、504 会自动重连。首次等待 1 秒，之后翻倍，最长 60 秒，收到消息后重置。服务端 `retry` 以毫秒指定基础间隔，限制在 0.5～60 秒。`autoReconnect: false` 关闭断线重连。204 正常结束，403、错误的响应类型、TLS 错误等终止订阅。

### 可选策略与续传

```swift
@MainActor
func makeSubscription(net: CryoNet, savedID: String?) -> CryoSSEClient {
    let policy = CryoSSEConfiguration(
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

以下为单次流式请求接口。需要事件类型、续传或自动重连时使用上面的 `CryoSSEClient`。

单次流示例使用 GET，超时 3600 秒。

```swift
func readStream(api: CryoNet) async throws {
    let endpoint = CryoEndpoint(path: "/stream", method: .get, timeout: 3600)
    for try await bytes in api.streamRequest(endpoint).dataStream() {
        print(bytes.count)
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

下载与基础 `CryoNetConfiguration` 解耦，使用 `CryoDownloadManager` 单独管理。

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
- 下载支持 `CryoDownloadManagerDelegate`，可以不用链式闭包
- 适合在 `ViewModel`/`Controller` 中统一接收状态事件

```swift
final class MyDownloadDelegate: CryoDownloadManagerDelegate {
    func downloadDidUpdate(task: CryoDownloadTask) {
        print("单任务:", task.id, task.state.rawValue, task.progress)
    }
    func downloadManagerDidUpdateActiveTasks(_ tasks: [CryoDownloadTask]) {
        print("活跃任务数:", tasks.count)
    }
    func downloadManagerDidUpdateCompletedTasks(_ tasks: [CryoDownloadTask]) {
        print("已完成任务数:", tasks.count)
    }
    func downloadManagerDidUpdateFailureTasks(_ tasks: [CryoDownloadTask]) {
        print("失败任务数:", tasks.count)
    }
    func downloadManagerDidUpdateCancelTasks(_ tasks: [CryoDownloadTask]) {
        print("已取消任务数:", tasks.count)
    }
    func downloadManagerDidUpdateProgress(overallProgress: Double, batchState: CryoDownloadBatchState) {
        print("整体进度:", overallProgress, "批量状态:", batchState.rawValue)
    }
}

func startDownloads(delegate: MyDownloadDelegate) async -> CryoDownloadManager {
    let manager = CryoDownloadManager(identifier: "videos", maxConcurrentDownloads: 3)
    await manager.addDelegate(delegate)
    _ = await manager.batchDownload(pathsOrURLs: [
        "https://example.com/a.mp4",
        "https://example.com/b.mp4"
    ])
    return manager
}
```

请持有返回的管理器及代理。也可以用 `onDownloadDidUpdate` 等闭包监听进度。

## 批量上传

上传使用泛型 `CryoUploadManager<Model>`，`Model` 需实现 `CryoJSONParseable`。

推荐流程：
- 先按服务端响应结构配置 `CryoDefaultInterceptor`（决定成功码和数据字段）
- 初始化 `CryoUploadManager<Model>`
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
import SwiftyJSON

struct UploadModel: CryoJSONParseable, Sendable {
    let url: String
    init?(json: JSON) {
        guard let value = json["url"].string else { return nil }
        url = value
    }
}

func startUpload(imageData: Data, destination: URL) async -> CryoUploadManager<UploadModel> {
    let manager = CryoUploadManager<UploadModel>(
        uploadURL: destination,
        interceptor: CryoDefaultInterceptor(responseConfig: .standard(successCodes: [0]))
    )
    let file = CryoUploadFile(data: imageData, name: "file", fileName: "a.jpg", mimeType: "image/jpeg")
    let id = await manager.addTask(files: [file])
    await manager.startTask(id: id)
    return manager
}
```

示例假设响应是 `{"code":0,"data":{"url":"https://example.com/a.jpg"}}`。直接导入 SwiftyJSON 时需将该产品加入使用它的 target。

## 升级迁移

此版本不保留旧类型别名或旧重载。已使用早期 2.0.0 预发布的工程要核对 Package.resolved 的 revision。同名标签变更后，既有锁文件、缓存或 SwiftPM 安全校验可能仍指向旧提交。重新解析前先核对仓库和标签，避免直接清空所有依赖。

| 旧写法 | 新写法 |
| --- | --- |
| RequestModel、applyBasicURL、overtime、explain | CryoEndpoint、useBaseURL、timeout、description |
| basicHeaders、tokenPolicy: .disabled | defaultHeaders、sendToken: false |
| config.interceptor、useSession、request(interceptor:)、interception | 分别设置 authSession、requestAdapter、responseConfig、failureHandler |
| ResponseConfig、ResponseStructureConfig | CryoResponseConfiguration、CryoResponseConfigurable |
| KeychainTokenStore、SessionTokenStoring、TokenManagerProtocol | CryoKeychainStore、CryoTokenStoring、CryoTokenManaging |
| interceptModelAsync、interceptModelArrayAsync、interceptDataAsync | model、models、data，模型类型参数不写 type 标签 |
| interceptJSONAsync()、interceptJSONAsync(keyPath:) | fullJSON()、json(keyPath:)，json() 默认读取业务根 |
| interceptModelCompleteDataAsync、responseDataAsync、responseJSONAsync | fullModel、rawData、rawJSON |
| responseModel、responseModelArray、JSONParseable | rawModel、rawModels、CryoJSONParseable |
| SSEClient、SSEConfiguration、SSEEvent | CryoSSEClient、CryoSSEConfiguration、CryoSSEEvent |
| RequestModel.streamRequest(path:) | CryoEndpoint(path: "/stream", method: .get, timeout: 3600)，按需传入 Accept 和 Cache-Control |
| UploadFileItem、RequestInterceptorProtocol | CryoUploadFile、CryoRequestIntercepting |

上传、下载、默认拦截器和 JSON 工具等其他公开顶层类型统一加 Cryo 前缀。接口超时大于 0 时优先，否则沿用客户端 defaultTimeout。
