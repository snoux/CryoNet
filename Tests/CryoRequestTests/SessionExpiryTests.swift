import Alamofire
import XCTest
@testable import CryoRequest

/// 经由真实 Alamofire 适配器及响应序列化，使用独立 URLProtocol 避免访问外部服务。
final class SessionExpiryTests: XCTestCase {
    private let body = Data(#"{"result":77,"hint":"  会话已结束  "}"#.utf8)

    private func client(_ session: CryoSession, statuses: Set<Int> = [401], codes: Set<Int> = [],
                        expired: (@MainActor @Sendable (CryoFailure) -> Void)? = nil,
                        global: (@Sendable (CryoFailure, URLRequest?) -> Void)? = nil) -> CryoRequest {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LifecycleStub.self]
        return CryoRequest {
            $0.baseURL = "https://example.invalid"
            $0.session = Session(configuration: config)
            $0.authSession = session
            $0.responseConfig = CryoResponseConfiguration(
                isSuccess: { $0["result"].int == nil },
                extractFailureReason: { json, _ in json["hint"].string },
                extractBusinessCode: { json, _ in json["result"].int }
            )
            $0.failureHandler = .init(expiredHTTPStatusCodes: statuses, expiredBusinessCodes: codes,
                                      onSessionExpired: expired, onFailure: { global?($0, nil) })
        }
    }

    private func failure(_ net: CryoRequest, _ path: String) async throws -> CryoFailure {
        do {
            _ = try await net.request(.init(path: path, method: .get)).fullJSON()
            XCTFail("应抛出 CryoFailure")
            throw URLError(.unknown)
        } catch let error as CryoFailure { return error }
    }

    @MainActor func testCustomHTTPAndBusinessTogetherPreserveLocalAndAsyncFailures() async throws {
        let session = CryoSession()
        try session.login(token: "old")
        let revision = session.revision
        var received = [CryoFailure]()
        let net = client(session, statuses: [401, 403, 409], codes: [76, 77], expired: {
            MainActor.assertIsolated()
            XCTAssertFalse(session.isLoggedIn)
            received.append($0)
        }, global: { _, _ in XCTFail("失效不应二次提示") })
        let result = net.request(.init(path: "/conflict", method: .get))
        let local = expectation(description: "局部失败")
        result.fullJSON(success: { _ in XCTFail() }, failure: {
            XCTAssertEqual($0.message, "会话已结束")
            local.fulfill()
        })
        do {
            _ = try await result.fullJSON()
            XCTFail()
        } catch let error as CryoFailure {
            XCTAssertEqual(error.kind, .http)
            XCTAssertEqual(error.businessCode, 77)
            XCTAssertEqual(error.message, "会话已结束")
        }
        await fulfillment(of: [local], timeout: 2)
        XCTAssertEqual(received.count, 1)
        let event = try XCTUnwrap(received.first)
        XCTAssertEqual(event.authenticationRevision, revision)
        XCTAssertEqual(event.statusCode, 409)
        XCTAssertEqual(event.businessCode, 77)
        XCTAssertEqual(event.message, "会话已结束")
        XCTAssertEqual(event.responseData, body)
        XCTAssertNotNil(event.underlyingError)
        XCTAssertEqual(result.request.retryCount, 0)
    }

    @MainActor func testDefaultStatusesAndOrdinaryGlobalFailures() async throws {
        let session = CryoSession()
        try session.login(token: "old")
        let forwarded = expectation(description: "普通失败")
        forwarded.expectedFulfillmentCount = 3
        let net = client(session, expired: { _ in XCTFail() }, global: { _, _ in forwarded.fulfill() })
        for path in ["/blocked", "/conflict", "/business"] {
            let error = try await failure(net, path)
            XCTAssertEqual(error.businessCode, 77)
            XCTAssertEqual(error.message, "会话已结束")
            XCTAssertTrue(session.isLoggedIn)
        }
        await fulfillment(of: [forwarded], timeout: 2)
    }

    @MainActor func testBusinessCodesAcrossHTTPAndBusinessFailures() async throws {
        for path in ["/blocked", "/business", "/expired"] {
            let session = CryoSession()
            try session.login(token: "old")
            let event = expectation(description: path)
            let net = client(session, statuses: [], codes: [70, 77], expired: {
                XCTAssertEqual($0.businessCode, 77)
                XCTAssertEqual($0.message, "会话已结束")
                event.fulfill()
            }, global: { _, _ in XCTFail() })
            _ = try await failure(net, path)
            await fulfillment(of: [event], timeout: 2)
            XCTAssertFalse(session.isLoggedIn)
        }
    }

    @MainActor func testDisabledStatusAndLegacyGlobalHandler() async throws {
        let session = CryoSession()
        try session.login(token: "old")
        let disabled = client(session, statuses: [], expired: { _ in XCTFail() })
        _ = try await failure(disabled, "/expired")
        XCTAssertTrue(session.isLoggedIn)
        let forwarded = expectation(description: "未配置专属回调时转发")
        let net = client(session, global: { failure, _ in
            XCTAssertEqual(failure.message, "会话已结束")
            forwarded.fulfill()
        })
        _ = try await failure(net, "/expired")
        await fulfillment(of: [forwarded], timeout: 2)
        XCTAssertFalse(session.isLoggedIn)
    }

    @MainActor func testMalformedBodyAndBlankMessageKeepHTTPFallback() async throws {
        let session = CryoSession()
        let net = client(session, statuses: [409, 403], expired: { _ in XCTFail("游客") })
        let invalid = try await failure(net, "/malformed")
        XCTAssertEqual(invalid.kind, .http)
        XCTAssertEqual(invalid.statusCode, 409)
        XCTAssertNil(invalid.businessCode)
        XCTAssertFalse(invalid.message.contains("private"))
        XCTAssertEqual(invalid.responseData, Data("<html>private debug output</html>".utf8))
        let blank = try await failure(net, "/blank")
        XCTAssertEqual(blank.message, "访问被拒绝")
        XCTAssertEqual(blank.businessCode, 78)
    }

    @MainActor func testRefreshAndCleanupFailuresDoNotNotify() async throws {
        struct Locked: CryoTokenStoring {
            func load() throws -> String? { "old" }
            func save(_ token: String) throws {}
            func delete() throws { throw CocoaError(.fileWriteNoPermission) }
        }
        let locked = CryoSession(store: Locked())
        let temporary = CryoSession { _ in throw URLError(.timedOut) }
        try temporary.login(token: "old")
        for session in [locked, temporary] {
            let net = client(session, codes: [77], expired: { _ in XCTFail() })
            _ = try await failure(net, "/expired")
            XCTAssertTrue(session.isLoggedIn)
        }
        XCTAssertNotNil(locked.storageError)
        let valid = CryoSession { _ in "new" }
        try valid.login(token: "old")
        let net = client(valid, expired: { _ in XCTFail() })
        _ = try await net.request(.init(path: "/auth", method: .get)).fullJSON()
        XCTAssertTrue(valid.isLoggedIn)
        try valid.logout()
    }

    @MainActor func testOldRevisionAndCredentialRejectedAndConcurrentFailureNotifiedOnce() async throws {
        let session = CryoSession()
        try session.login(token: "same")
        var notifications = 0
        let net = client(session, expired: { _ in notifications += 1 })
        let interceptor = try XCTUnwrap(RequestPolicy(.init(path: "/"), config: net.getConfiguration(), headers: []).response as? SessionInterceptor)
        let old = CryoFailure(kind: .authenticationExpired, message: "旧请求", statusCode: 401,
                              authenticationRevision: session.revision)
        try session.login(token: "same")
        XCTAssertFalse(interceptor.expire(old, authorization: "Bearer same"))
        let current = CryoFailure(kind: .authenticationExpired, message: "当前请求", statusCode: 401,
                                  authenticationRevision: session.revision)
        XCTAssertFalse(interceptor.expire(current, authorization: "Bearer stale"))
        XCTAssertTrue(session.isLoggedIn)
        XCTAssertEqual(notifications, 0)
        async let a = failure(net, "/expired")
        async let b = failure(net, "/expired")
        _ = try await [a, b]
        XCTAssertEqual(notifications, 1)
        XCTAssertFalse(session.isLoggedIn)
    }

    @MainActor func testSSEErrorBodyAndConfiguredStatus() async throws {
        for path in ["/expired", "/conflict", "/blocked"] {
            let session = CryoSession()
            try session.login(token: "old")
            let expired = expectation(description: "SSE 会话通知")
            let failed = expectation(description: "订阅失败")
            let net = client(session, statuses: [401, 409], codes: [77], expired: {
                XCTAssertEqual($0.message, "会话已结束")
                XCTAssertEqual($0.businessCode, 77)
                expired.fulfill()
            })
            let stream = net.sseClient(path: path)
            stream.connect {
                if case .failed(let error) = $0 {
                    XCTAssertEqual(error.responseData, self.body)
                    failed.fulfill()
                }
            }
            await fulfillment(of: [expired, failed], timeout: 2)
            XCTAssertFalse(session.isLoggedIn)
            XCTAssertEqual(stream.state, .failed)
        }
    }

    private struct Payload: CryoJSONParseable, Codable, Sendable { let value: Int }

    @MainActor func testUploadAndDownloadUseSessionRouting() async throws {
        let session = CryoSession()
        let expired = expectation(description: "上传和下载各通知一次")
        expired.expectedFulfillmentCount = 2
        let net = client(session, codes: [77], expired: {
            XCTAssertEqual($0.message, "会话已结束")
            XCTAssertEqual($0.statusCode, 409)
            expired.fulfill()
        }, global: { _, _ in XCTFail("转发了已处理的失效") })
        let config = net.getConfiguration()
        let interceptor = try XCTUnwrap(RequestPolicy(.init(path: "/"), config: config, headers: []).response as? CryoDefaultInterceptor)
        let url = URL(string: "https://example.invalid/conflict")!
        let upload = CryoUploadManager<Payload>(uploadURL: url, interceptor: interceptor,
                                            tokenManager: session, session: config.session)
        let uploaded = expectation(description: "上传失败")
        await upload.uploadDidUpdate { if $0.state == .failed { uploaded.fulfill() } }
        try session.login(token: "first")
        let id = await upload.addTask(files: [.init(data: Data([1]), fileName: "test.txt")])
        await upload.startTask(id: id)
        await fulfillment(of: [uploaded], timeout: 2)
        XCTAssertFalse(session.isLoggedIn)

        let download = CryoDownloadManager(interceptor: interceptor, tokenManager: session, session: config.session)
        let downloaded = expectation(description: "下载失败")
        await download.onDownloadDidUpdate { if $0.state == .failed { downloaded.fulfill() } }
        try session.login(token: "second")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        _ = await download.startDownload(pathOrURL: url.absoluteString, destination: file)
        await fulfillment(of: [downloaded, expired], timeout: 3)
        XCTAssertFalse(session.isLoggedIn)
    }

    @MainActor func testFinal401AfterRefreshUsesNewCredential() async throws {
        let session = CryoSession { _ in "new" }
        try session.login(token: "old")
        var count = 0
        let net = client(session, expired: {
            XCTAssertEqual($0.message, "会话已结束")
            count += 1
        }, global: { _, _ in XCTFail() })
        let result = net.request(.init(path: "/expired", method: .get))
        _ = try? await result.fullJSON()
        XCTAssertEqual(result.request.retryCount, 1)
        XCTAssertEqual(count, 1)
        XCTAssertFalse(session.isLoggedIn)
    }

    @MainActor func testLegacyTrailingClosureAndSingleExtractionForMultipleSubscribers() async throws {
        let session = CryoSession()
        try session.login(token: "old")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LifecycleStub.self]
        let extracted = expectation(description: "仅提取一次")
        extracted.assertForOverFulfill = true
        let forwarded = expectation(description: "原有全局回调")
        forwarded.expectedFulfillmentCount = 2
        let net = CryoRequest {
            $0.baseURL = "https://example.invalid"
            $0.session = Session(configuration: config)
            let rules = CryoResponseConfiguration(extractBusinessCode: { json, _ in
                extracted.fulfill()
                return json["result"].int
            })
            $0.authSession = session
            $0.responseConfig = rules
            $0.failureHandler = .init(expiredBusinessCodes: [77], onFailure: { failure in
                XCTAssertEqual(failure.statusCode, 403)
                XCTAssertEqual(failure.businessCode, 77)
                forwarded.fulfill()
            })
        }
        let result = net.request(.init(path: "/blocked", method: .get))
        result.fullJSON(success: { _ in XCTFail() })
        _ = try? await result.fullJSON()
        await fulfillment(of: [extracted, forwarded], timeout: 2)
        XCTAssertFalse(session.isLoggedIn)
    }
}
