import Foundation
import Alamofire
import XCTest
@testable import CryoNet

private actor TestTokens: TokenManagerProtocol {
    var calls = 0
    var token: String? = "old"
    func getToken() async -> String? { token }
    func setToken(_ newToken: String) async { token = newToken }
    func clearToken() async { token = nil }
    func refreshToken() async -> String? {
        calls += 1
        try? await Task.sleep(nanoseconds: 100_000_000)
        token = "new"
        return token
    }
}

/// 使用独立的 Session，无需真实服务器，不注册全局 URLProtocol。
final class LifecycleStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        if url.path == "/wait" { return }
        let fresh = request.value(forHTTPHeaderField: "Authorization") == "Bearer new"
        var code = 200
        var headers = ["Content-Type": "application/json"]
        var body = "{\n\"value\":42\n}"
        switch url.path {
        case "/auth", "/always":
            if !fresh || url.path == "/always" { code = 401 }
        case "/auth-stream":
            if fresh {
                headers["Content-Type"] = "text/event-stream"
                body = "data: ok\n\n"
            } else { code = 401 }
        case "/denied": code = 403
        case "/conflict", "/blocked", "/business", "/expired":
            code = ["/conflict": 409, "/blocked": 403, "/expired": 401][url.path] ?? 200
            body = #"{"result":77,"hint":"  会话已结束  "}"#
        case "/malformed":
            code = 409
            body = "<html>private debug output</html>"
        case "/blank":
            code = 403
            body = #"{"result":78,"hint":"   "}"#
        case "/stream":
            headers["Content-Type"] = "text/event-stream; charset=utf-8"
            body = ": ping\r\ndata: 中文\r\ndata: 😀\r\n\r\ndata: incomplete"
        case "/lines":
            headers["Content-Type"] = "application/x-ndjson"
            body = "{\"value\":1}\r\n{\"value\":2}"
        case "/limited":
            XCTAssertEqual(request.value(forHTTPHeaderField: "Last-Event-ID"), "abc")
            headers["Retry-After"] = "7"
            code = 429
        default: break
        }
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for byte in body.utf8 { client?.urlProtocol(self, didLoad: Data([byte])) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class NetworkLifecycleTests: XCTestCase {
    private let base = "https://example.invalid"
    private struct Payload: JSONParseable, Codable, Sendable { let value: Int }

    private func network(_ tokens: TestTokens = TestTokens()) -> CryoNet {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LifecycleStub.self]
        return CryoNet {
            $0.baseURL = base
            $0.session = Session(configuration: config)
            $0.tokenManager = tokens
            $0.interceptor = DefaultInterceptor()
        }
    }

    func testParallel401AndBoundedRetry() async throws {
        let tokens = TestTokens()
        let net = network(tokens)
        let model = RequestModel(path: "/auth", method: .get)
        let first = net.request(model)
        let second = net.request(model)
        async let a = first.interceptModelAsync(Payload.self)
        async let b = second.interceptModelAsync(Payload.self)
        let results = try await [a.value, b.value]
        XCTAssertEqual(results, [42, 42])
        let calls = await tokens.calls
        XCTAssertEqual(calls, 1)
        let denied = net.request(.init(path: "/always", method: .get))
        do {
            _ = try await denied.interceptJSONAsync()
            XCTFail("401 should fail")
        } catch let failure as CryoFailure {
            XCTAssertEqual(failure.kind, .authenticationExpired)
            XCTAssertEqual(denied.request.retryCount, 1)
        }
    }

    func testChangedRevisionRejectsRefresh() async {
        let session = DefaultAuthenticationSessionManager(isAuthenticated: true)
        let revision = await session.revision
        await session.markAuthenticated()
        let tokens = TestTokens()
        let success = await TokenRefreshCoordinator.shared.refresh(tokens, authorization: nil,
                                                                   session: session, revision: revision)
        XCTAssertFalse(success)
        let calls = await tokens.calls
        XCTAssertEqual(calls, 0)
    }

    func testAsyncCancellationDoesNotCancelAnotherSubscriber() async {
        let net = network()
        let shared = net.request(.init(path: "/wait", method: .get))
        shared.responseData { _ in XCTFail() }
        let reader = Task { try await shared.responseDataAsync() }
        try? await Task.sleep(nanoseconds: 30_000_000)
        reader.cancel()
        if case .failure(let error) = await reader.result { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(shared.request.isCancelled)
        shared.request.cancel()

        let sole = net.request(.init(path: "/wait", method: .get))
        let only = Task { try await sole.interceptJSONAsync() }
        try? await Task.sleep(nanoseconds: 30_000_000)
        only.cancel()
        _ = await only.result
        XCTAssertTrue(sole.request.isCancelled)
    }

    func testFragmentsForSingleSSEAndJSON() async throws {
        let net = network()
        var messages = [String]()
        for try await text in net.streamRequest(.streamRequest(path: "/stream")).sseStream() {
            messages.append(text)
        }
        XCTAssertEqual(messages, ["中文\n😀"])
        for (path, expected) in [("/lines", [1, 2]), ("/document", [42])] {
            var values = [Int]()
            for try await item in net.streamRequest(.streamRequest(path: path)).autoDecodableStream(Payload.self) {
                values.append(item.value)
            }
            XCTAssertEqual(values, expected)
        }
    }

    func testLimitsAndRedaction() {
        var parser = SSEParser(configuration: .init(maximumLineBytes: 8))
        XCTAssertEqual(parser.consume(Data("data:1234".utf8)), [.overflow])
        parser = SSEParser(configuration: .init(maximumEventBytes: 10))
        XCTAssertEqual(parser.consume(Data("data:a\ndata:b\n\n".utf8)), [.overflow])
        var log = CryoLogConfiguration()
        log.sensitiveKeys = ["pin"]
        let body = Data(#"{"items":[{"access_token":"hidden","PIN":"hidden","password":"hidden"}],"value":42}"#.utf8)
        XCTAssertFalse(log.preview(body).contains("hidden"))
        XCTAssertTrue(log.preview(body).contains("42"))
        XCTAssertFalse(log.preview(Data("hidden".utf8)).contains("hidden"))
    }

    @MainActor func testCursorAndRetryAfter() async {
        let stream = network().sseClient(path: "/limited", configuration: .init(maximumDelay: 1), lastEventID: "abc")
        let ready = expectation(description: "429")
        stream.connect { update in
            guard case .reconnecting(let seconds, let failure) = update else { return XCTFail() }
            XCTAssertEqual(seconds, 7)
            XCTAssertEqual(failure?.statusCode, 429)
            XCTAssertEqual(stream.state, .reconnecting)
            stream.cancel()
            ready.fulfill()
        }
        await fulfillment(of: [ready], timeout: 2)
        XCTAssertEqual(stream.state, .idle)
    }

    @MainActor func testRetryBudgetAndOverflowTerminate() async {
        for (path, kind) in [("/limited", CryoFailure.Kind.http), ("/stream", .decoding)] {
            let policy = SSEConfiguration(maximumRetries: 0, maximumLineBytes: 8)
            let stream = network().sseClient(path: path, configuration: policy, lastEventID: "abc")
            let done = expectation(description: path)
            stream.connect { update in
                if case .connected = update { return }
                guard case .failed(let error) = update else { return XCTFail() }
                XCTAssertEqual(error.kind, kind)
                done.fulfill()
            }
            await fulfillment(of: [done], timeout: 2)
            XCTAssertEqual(stream.state, .failed)
        }
    }

    func testDownloadResumeReusesRequestAndRestartUsesNewOne() async throws {
        let manager = DownloadManager(maxConcurrentDownloads: 1, session: network().getConfiguration().session)
        let first = await manager.startDownload(pathOrURL: base + "/wait")
        let original = await manager.getTaskInfo(id: first)?.response
        XCTAssertNotNil(original)
        await manager.pauseTask(id: first)
        let second = await manager.startDownload(pathOrURL: base + "/wait")
        await manager.resumeTask(id: first)
        await manager.cancelTask(id: second)
        try await Task.sleep(nanoseconds: 60_000_000)
        let resumed = await manager.getTaskInfo(id: first)
        XCTAssertEqual(resumed?.state, .downloading)
        XCTAssertTrue(resumed?.response === original)
        await manager.pauseTask(id: first)
        await manager.cancelTask(id: first)
        XCTAssertTrue(original?.isCancelled == true)
        await manager.resumeTask(id: first)
        try await Task.sleep(nanoseconds: 60_000_000)
        let restarted = await manager.getTaskInfo(id: first)
        XCTAssertEqual(restarted?.state, .downloading)
        XCTAssertFalse(restarted?.response === original)
        await manager.removeAllTasks(shouldDeleteFile: false)
    }

    func testUploadDeleteReleasesSlot() async throws {
        let manager = UploadManager<Payload>(uploadURL: URL(string: base + "/wait")!, maxConcurrentUploads: 1,
                                             interceptor: DefaultInterceptor(), session: network().getConfiguration().session)
        let file = UploadFileItem(data: Data([1]), fileName: "test.txt")
        let a = await manager.addTask(files: [file])
        let b = await manager.addTask(files: [file])
        await manager.startTask(id: a)
        await manager.startTask(id: b)
        await manager.deleteTask(id: a)
        try await Task.sleep(nanoseconds: 60_000_000)
        let task = await manager.getTask(id: b)
        XCTAssertEqual(task?.state, .uploading)
        await manager.deleteAllTasks()
    }

    @MainActor func testSharedRefreshAcrossUploadDownloadAndSSE() async throws {
        let tokens = TestTokens()
        let net = network(tokens)
        let session = net.getConfiguration().session
        let interceptor = DefaultInterceptor()
        let download = DownloadManager(interceptor: interceptor, tokenManager: tokens, session: session)
        let upload = UploadManager<Payload>(uploadURL: URL(string: base + "/auth")!, interceptor: interceptor,
                                            tokenManager: tokens, session: session)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("previous".utf8).write(to: file)
        let downloaded = expectation(description: "下载完成")
        let uploaded = expectation(description: "上传完成")
        let delivered = expectation(description: "订阅收到消息")
        let closed = expectation(description: "订阅正常结束")
        await download.onDownloadDidUpdate { task in
            if task.state == .failed { XCTFail("下载失败") }
            if task.state == .completed { downloaded.fulfill() }
        }
        await upload.uploadDidUpdate { task in
            if task.state == .failed { XCTFail("上传失败") }
            if task.state == .completed {
                XCTAssertEqual(task.model?.value, 42)
                uploaded.fulfill()
            }
        }
        let stream = net.sseClient(path: "/auth-stream", autoReconnect: false)
        stream.connect { update in
            if case .closed = update { closed.fulfill() }
            if case .event(let event) = update {
                XCTAssertEqual(event.data, "ok")
                delivered.fulfill()
            }
        }
        let id = await upload.addTask(files: [.init(data: Data([1]), fileName: "test.txt")])
        await upload.startTask(id: id)
        _ = await download.startDownload(pathOrURL: base + "/auth", destination: file)
        await fulfillment(of: [delivered, downloaded, uploaded, closed], timeout: 4)
        XCTAssertEqual(stream.state, .closed)
        let calls = await tokens.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try JSONDecoder().decode(Payload.self, from: Data(contentsOf: file)).value, 42)
    }

    func testHTTPFailureNeverReplacesDownload() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let original = Data("keep".utf8)
        try original.write(to: file)
        let failed = expectation(description: "403")
        let interceptor = DefaultInterceptor(handleFailure: { error, _ in
            XCTAssertEqual(error.statusCode, 403)
            XCTAssertNotNil(error.responseData)
            failed.fulfill()
        })
        let manager = DownloadManager(interceptor: interceptor, session: network().getConfiguration().session)
        let id = await manager.startDownload(pathOrURL: base + "/denied", destination: file)
        await fulfillment(of: [failed], timeout: 3)
        let state = await manager.getTaskInfo(id: id)?.state
        XCTAssertEqual(state, .failed)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testStreamCancellationOnlyStopsLastConsumer() async throws {
        let net = network()
        let stream = net.streamRequest(.streamRequest(path: "/wait"))
        func reader() -> Task<Void, Error> {
            let subscription = stream.dataStream()
            return Task {
                for try await _ in subscription { XCTFail() }
            }
        }
        let first = reader()
        let second = reader()
        first.cancel()
        _ = await first.result
        XCTAssertFalse(stream.request.isCancelled)
        second.cancel()
        _ = await second.result
        XCTAssertTrue(stream.request.isCancelled)
    }

    func testEmptyRefreshIsRejected() async {
        let empty = EmptyRefresh()
        let refreshed = await TokenRefreshCoordinator.shared.refresh(empty, authorization: nil, session: nil, revision: nil)
        XCTAssertFalse(refreshed)
    }

    private final class EmptyRefresh: DefaultTokenManager, @unchecked Sendable {
        override func refreshToken() async -> String? { "" }
    }

    #if DEBUG
    func testLoggerMasksHeadersQueryAndPayload() async throws {
        let config = network().getConfiguration()
        let logged = expectation(description: "logged")
        let net = CryoNet {
            $0 = config
            $0.logging.level = .debug
            $0.logging.sensitiveKeys = ["pin"]
            $0.logging.output = { line in
                XCTAssertTrue(line.contains("HTTP 200"))
                XCTAssertTrue(line.contains("ms"))
                XCTAssertFalse(line.contains("Bearer old"))
                XCTAssertFalse(line.contains("hidden"))
                logged.fulfill()
            }
        }
        _ = try await net.request(.init(path: "/document?param=hidden"),
                                  parameters: ["pin": "hidden", "password": "hidden"]).responseDataAsync()
        await fulfillment(of: [logged], timeout: 2)
    }
    #endif
}
