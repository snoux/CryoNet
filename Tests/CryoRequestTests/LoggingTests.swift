import Alamofire
import Foundation
import XCTest
@testable import CryoRequest

private final class LogSink: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    var lines: [String] { lock.withLock { values } }
    func append(_ line: String) { lock.withLock { values.append(line) } }
}

final class LoggingTests: XCTestCase {
    private func api(_ sink: LogSink, _ configure: (inout CryoRequestConfiguration) -> Void = { _ in }) -> CryoRequest {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [LifecycleStub.self]
        return CryoRequest { config in
            config.baseURL = "https://example.invalid"
            config.session = Session(configuration: session)
            config.logging.output = { sink.append($0) }
            configure(&config)
        }
    }

    func testOffAndReleaseOverride() async throws {
        let sink = LogSink()
        let net = api(sink) { $0.logging.level = .off }
        _ = try await net.request(.init(path: "/ok")).json()
        _ = try? await net.request(.init(path: "/denied")).json()
        #if !DEBUG
        XCTAssertEqual(CryoLogConfiguration().level, .off)
        let forced = api(sink) { $0.logging.level = .debug }
        _ = try await forced.request(.init(path: "/ok")).json()
        _ = try? await forced.request(.init(path: "/denied")).json()
        forced.getConfiguration().logging.sse("不应输出")
        #endif
        XCTAssertTrue(sink.lines.isEmpty)
    }

    #if DEBUG
    func testDefaultRedactsURLHeadersBodyAndSSE() async throws {
        let sink = LogSink()
        let net = api(sink) { $0.logging.sensitiveKeys = ["card"] }
        XCTAssertEqual(net.getConfiguration().logging.level, .debug)
        let endpoint = CryoEndpoint(path: "/ok?inline=privateValue", description: "保存资料")
        _ = try await net.request(endpoint,
                                  parameters: ["nested": ["mobile": "privateValue", "card": "privateValue"],
                                               "echo": "Bearer privateValue", "public": "visible"],
                                  headers: [.authorization(bearerToken: "privateValue"),
                                            .idempotencyKey("hiddenOrderKey")]).json()
        let line = try XCTUnwrap(sink.lines.first)
        XCTAssertEqual(sink.lines.count, 1)
        XCTAssertTrue(line.contains("保存资料"))
        XCTAssertTrue(line.contains("visible"))
        XCTAssertTrue(line.contains("HTTP 200"))
        XCTAssertFalse(line.contains("privateValue"))
        XCTAssertTrue(line.lowercased().contains("idempotency-key"))
        XCTAssertFalse(line.contains("hiddenOrderKey"))
        var log = net.getConfiguration().logging
        let event = CryoSSEEvent(id: "privateValue", event: "news", data: #"{"id":42,"token":"privateValue"}"#)
        log.sse("事件", event: event)
        XCTAssertFalse(sink.lines.last!.contains("42"))
        log.showSSEData = true
        log.sse("事件", event: event)
        XCTAssertTrue(sink.lines.last!.contains("42"))
        XCTAssertFalse(sink.lines.last!.contains("privateValue"))
        log.bodyLimit = 5
        XCTAssertEqual(log.preview(Data(event.data.utf8)).count, 6)
    }

    func testInfoAndVisibilityControls() async throws {
        let sink = LogSink()
        for level: CryoLogConfiguration.Level in [.info, .debug] {
            let net = api(sink) {
                $0.logging.level = level
                $0.logging.showResponse = false
                $0.logging.showHeaders = false
                $0.logging.showParameters = false
            }
            _ = try await net.request(.init(path: "/ok", method: .get), parameters: ["q": "hidden"],
                                      headers: [.init(name: "X-Test", value: "hidden")]).data()
        }
        XCTAssertEqual(sink.lines.count, 2)
        XCTAssertFalse(sink.lines[0].contains("\n"))
        for line in sink.lines {
            XCTAssertFalse(line.contains("hidden"))
            XCTAssertFalse(line.contains("响应数据"))
        }
    }

    func testErrorLevelUsesFinalResultOnly() async throws {
        let sink = LogSink()
        let net = api(sink) {
            $0.logging.level = .error
            $0.responseConfig = CryoResponseConfiguration(isSuccess: { $0["result"].int == nil },
                extractBusinessCode: { json, _ in json["result"].int })
        }
        _ = try await net.request(.init(path: "/ok")).data()
        let cancelled = net.request(.init(path: "/wait"))
        cancelled.request.cancel()
        _ = try? await cancelled.data()
        XCTAssertTrue(sink.lines.isEmpty)
        _ = try? await net.request(.init(path: "/business")).json()
        _ = try? await net.request(.init(path: "/denied")).json()
        struct Wrong: Decodable { let value: String }
        _ = try? await net.request(.init(path: "/ok")).rawModel(Wrong.self)
        XCTAssertEqual(sink.lines.count, 3)
        let lines = sink.lines.joined()
        for item in ["业务失败", "业务码 77", "HTTP 403", "解析失败", "目标模型 Wrong", "预期 String", "实际 Number"] {
            XCTAssertTrue(lines.contains(item), item)
        }
        XCTAssertFalse(lines.contains("请求成功"))
    }

    func testNestedArrayFailureAndFormMasking() async throws {
        struct Row: Decodable { let id: Int }
        let sink = LogSink()
        let net = api(sink) {
            $0.responseConfig = CryoResponseConfiguration(extractData: { _, _ in
                .success(Data(#"{"list":[{"id":"wrong"}]}"#.utf8))
            })
        }
        let endpoint = CryoEndpoint(path: "/ok", encoding: .form)
        let result = net.request(endpoint, parameters: ["password": "hidden", "page": "2"])
        _ = try? await result.models(Row.self, keyPath: "list")
        let line = try XCTUnwrap(sink.lines.first)
        XCTAssertEqual(sink.lines.count, 1)
        XCTAssertTrue(line.contains("list[0].id"))
        XCTAssertTrue(line.contains("实际 String"))
        XCTAssertTrue(line.contains("表单参数"))
        XCTAssertFalse(line.contains("hidden"))
        XCTAssertFalse(line.contains("请求成功"))
    }

    @MainActor func testOnlyConfirmedExpirationIsLogout() async throws {
        let sink = LogSink()
        let session = CryoSession()
        let net = api(sink) { $0.authSession = session }
        _ = try? await net.request(.init(path: "/expired")).data()
        XCTAssertFalse(sink.lines.last?.contains("已退出登录") ?? true)
        try session.login(token: "secret")
        _ = try? await net.request(.init(path: "/expired")).data()
        XCTAssertTrue(sink.lines.last?.contains("已退出登录") == true)
        XCTAssertFalse(session.isLoggedIn)
    }

    @MainActor func testRefreshAndRetry() async throws {
        let sink = LogSink()
        let session = CryoSession { _ in "new" }
        try session.login(token: "old")
        let net = api(sink) { $0.authSession = session }
        _ = try await net.request(.init(path: "/auth")).json()
        XCTAssertEqual(sink.lines.count, 1)
        XCTAssertTrue(sink.lines.first?.contains("首次响应 HTTP 401") == true)
        XCTAssertTrue(sink.lines.first?.contains("重试次数 1") == true)
    }
    #endif
}
