import XCTest
import Alamofire
@testable import CryoRequest

/// 测试用拦截器，记录统一全局失败入口收到的内容。
private final class FailureObservingInterceptor: CryoDefaultInterceptor, @unchecked Sendable {
    private(set) var receivedFailure: CryoFailure?
    private(set) var receivedRequest: URLRequest?

    override func handleFailure(_ failure: CryoFailure, request: URLRequest?) {
        receivedFailure = failure
        receivedRequest = request
    }
}

private final class ResponseStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        let body = url.path == "/list" ? #"[{"id":42}]"# : #"{"id":42}"#
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class CryoRequestTests: XCTestCase {
    private struct Item: Codable, CryoJSONParseable, Sendable {
        let id: Int
    }

    private func stubSession() -> Session {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ResponseStub.self]
        return Session(configuration: config)
    }

    func testAllInterceptCallbacksAllowSuccessOnly() {
        let session = stubSession()
        let done = expectation(description: "八种拦截回调都能省略 failure")
        done.expectedFulfillmentCount = 8
        func check(_ id: Int?) {
            XCTAssertEqual(id, 42)
            done.fulfill()
        }
        func result(_ path: String) -> CryoResult {
            CryoResult(request: session.request("https://example.invalid/" + path),
                       interceptor: CryoDefaultInterceptor())
        }
        result("item").model(Item.self) { check($0.id) }
        result("item").fullModel(Item.self) { check($0.id) }
        result("item").fullJSON { check($0["id"].int) }
        result("list").models(Item.self) { check($0.first?.id) }
        result("item").jsonModel(Item.self) { check($0.id) }
        result("list").jsonModels(Item.self) { check($0.first?.id) }
        result("item").jsonModel(parser: { $0["id"].int }) { check($0) }
        result("list").jsonModels(parser: { $0["id"].int }) { check($0.first) }
        withExtendedLifetime(session) { wait(for: [done], timeout: 3) }
    }

    func testInterceptFailuresWithAndWithoutLocalCallback() {
        let session = stubSession()
        let global = expectation(description: "省略局部回调时全局仍收到业务错误")
        let local = expectation(description: "未配置拦截器时收到结构化错误")
        let interceptor = CryoDefaultInterceptor(isSuccess: { _ in false }, handleFailure: { failure, _ in
            XCTAssertEqual(failure.kind, .business)
            global.fulfill()
        })
        CryoResult(request: session.request("https://example.invalid/item"), interceptor: interceptor)
            .model(Item.self) { _ in XCTFail("不应成功") }
        CryoResult(request: session.request("https://example.invalid/item"))
            .jsonModel(Item.self) { _ in
                XCTFail("不应成功")
            } failure: { failure in
                XCTAssertEqual(failure.kind, .interceptorMissing)
                local.fulfill()
            }
        withExtendedLifetime(session) { wait(for: [global, local], timeout: 3) }
    }


    func testRequestModelDefaultOvertimeIsZero() {
        let model = CryoEndpoint(path: "/ping")
        XCTAssertEqual(model.timeout, 0)
        XCTAssertEqual(model.method, HTTPMethod.post)
    }

    func testDefaultTokenManagerCanClearToken() async {
        let tokenManager = CryoDefaultTokenManager(token: "token")

        await tokenManager.clearToken()
        let token = await tokenManager.getToken()

        XCTAssertNil(token)
    }

    func testDefaultInterceptorDoesNotInjectEmptyToken() async {
        let interceptor = CryoDefaultInterceptor()
        let tokenManager = CryoDefaultTokenManager(token: "")
        let url = URL(string: "https://example.com")!

        let request = await interceptor.interceptRequest(
            URLRequest(url: url),
            tokenManager: tokenManager
        )

        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testDownloadPauseDoesNotChangeIdleTaskState() async {
        let manager = CryoDownloadManager()
        let id = await manager.addTask(pathOrURL: "https://example.com/file.txt")

        await manager.pauseTask(id: id)
        let task = await manager.getTaskInfo(id: id)

        XCTAssertEqual(task?.state, .idle)
    }

    func testInvalidDownloadURLDoesNotCrashAndMarksFailed() async {
        let manager = CryoDownloadManager()
        let id = await manager.addTask(pathOrURL: "")
        let task = await manager.getTaskInfo(id: id)

        XCTAssertEqual(task?.state, .failed)
    }

    func testDefaultInterceptorReturnsHTTPErrorForNon2xxResponse() throws {
        let interceptor = CryoDefaultInterceptor()
        let body = Data(#"{"message":"not found"}"#.utf8)
        let response = try makeResponse(statusCode: 404, data: body)

        let result = interceptor.interceptResponse(response)

        guard case .failure(let error) = result else {
            return XCTFail("Expected a failed HTTP response")
        }
        let nsError = error as NSError
        XCTAssertEqual(nsError.domain, "ClientError")
        XCTAssertEqual(nsError.code, 404)
        XCTAssertEqual(nsError.localizedDescription, "not found")
        let fallback = interceptor.handleHTTPStatusCode(404, data: Data("{}".utf8))
        XCTAssertEqual(fallback?.localizedDescription, "资源未找到")
        XCTAssertEqual(nsError.userInfo["statusCode"] as? Int, 404)
        XCTAssertEqual(nsError.userInfo["responseData"] as? Data, body)
        XCTAssertNotNil(nsError.userInfo[NSUnderlyingErrorKey] as? AFError)

        let failure = CryoFailure.wrapping(
            error,
            response: response.response,
            responseData: body
        )
        XCTAssertEqual(failure.kind, .http)
        XCTAssertEqual(failure.statusCode, 404)
        XCTAssertEqual(failure.responseData, body)
    }

    func testDefaultInterceptorContinuesNormalFlowFor2xxResponse() throws {
        let interceptor = CryoDefaultInterceptor()
        let body = Data(#"{"message":"ok"}"#.utf8)
        let response = try makeResponse(statusCode: 200, data: body, validationError: false)

        let result = interceptor.interceptResponse(response)

        guard case .success(let data) = result else {
            return XCTFail("Expected a successful HTTP response")
        }
        XCTAssertEqual(data, body)
    }

    func testGlobalFailureHandlerRunsBeforeLocalFailureCallback() throws {
        let interceptor = FailureObservingInterceptor()
        let session = Session(startRequestsImmediately: false)
        let url = try XCTUnwrap(URL(string: "https://example.com/test"))
        let result = CryoResult(
            request: session.request(url),
            interceptor: interceptor
        )
        let failure = CryoFailure(
            kind: .authenticationExpired,
            message: "登录已失效",
            statusCode: 401
        )
        var localCallbackObservedGlobalHandler = false

        result.emitFailure(failure, request: URLRequest(url: url)) { localFailure in
            localCallbackObservedGlobalHandler = interceptor.receivedFailure?.kind == localFailure.kind
        }

        XCTAssertEqual(interceptor.receivedFailure?.kind, .authenticationExpired)
        XCTAssertEqual(interceptor.receivedRequest?.url, url)
        XCTAssertTrue(localCallbackObservedGlobalHandler)
    }

    func testConvenienceInitializerInvokesFailureHandler() {
        let expectation = expectation(description: "便捷初始化的全局失败闭包已执行")
        let interceptor = CryoDefaultInterceptor(handleFailure: { failure, request in
            XCTAssertEqual(failure.kind, .http)
            XCTAssertEqual(failure.statusCode, 503)
            XCTAssertEqual(request?.url?.absoluteString, "https://example.com/news")
            expectation.fulfill()
        })
        let failure = CryoFailure(
            kind: .http,
            message: "服务不可用",
            statusCode: 503
        )
        let request = URLRequest(url: URL(string: "https://example.com/news")!)

        interceptor.handleFailure(failure, request: request)

        wait(for: [expectation], timeout: 1)
    }

    func testBusinessFailureExtractsBusinessCode() throws {
        let interceptor = CryoDefaultInterceptor(
            isSuccess: { _ in false },
            extractFailureReason: { json, _ in json["message"].string },
            extractBusinessCode: { json, _ in json["code"].int }
        )
        let body = Data(#"{"code":10001,"message":"login expired"}"#.utf8)
        let response = try makeResponse(statusCode: 200, data: body, validationError: false)

        guard case .failure(let error) = interceptor.interceptResponse(response) else {
            return XCTFail("Expected a failed business response")
        }
        let failure = CryoFailure.wrapping(
            error,
            response: response.response,
            responseData: body
        )

        XCTAssertEqual(failure.kind, .business)
        XCTAssertEqual(failure.statusCode, 200)
        XCTAssertEqual(failure.businessCode, 10001)
        XCTAssertEqual(failure.message, "login expired")
    }

    func testAuthenticationSessionAllowsOnlyOneConcurrentLogout() async {
        let revision = UUID()
        let manager = CryoDefaultAuthenticationSessionManager(
            initialState: .authenticated,
            initialRevision: revision
        )

        async let first = manager.beginLogoutIfCurrent(expectedRevision: revision)
        async let second = manager.beginLogoutIfCurrent(expectedRevision: revision)
        let firstResult = await first
        let secondResult = await second
        let results = [firstResult, secondResult]

        XCTAssertEqual(results.filter { $0 }.count, 1)
        let snapshot = await manager.snapshot()
        XCTAssertEqual(snapshot.state, .loggingOut)
        XCTAssertEqual(snapshot.revision, revision)
    }

    func testAuthenticationSessionRejectsStaleRevisionAfterNewLogin() async {
        let oldRevision = UUID()
        let manager = CryoDefaultAuthenticationSessionManager(
            initialState: .authenticated,
            initialRevision: oldRevision
        )

        await manager.markAuthenticated()
        let newSnapshot = await manager.snapshot()
        let accepted = await manager.beginLogoutIfCurrent(
            expectedRevision: oldRevision
        )

        XCTAssertNotEqual(newSnapshot.revision, oldRevision)
        XCTAssertFalse(accepted)
        XCTAssertEqual(newSnapshot.state, .authenticated)
    }

    func testAuthenticationSessionRestoresFromInitialToken() async {
        let tokenManager = CryoDefaultTokenManager(token: "persisted-token")

        let manager = await CryoDefaultAuthenticationSessionManager.restore(
            using: tokenManager
        )
        let snapshot = await manager.snapshot()

        XCTAssertEqual(snapshot.state, .authenticated)
    }

    func testAuthenticationSessionConvenienceInitializerAndFailureLogout() async {
        let manager = CryoDefaultAuthenticationSessionManager(isAuthenticated: true)
        let snapshot = await manager.snapshot()
        let failure = CryoFailure(
            kind: .authenticationExpired,
            message: "登录已失效",
            authenticationRevision: snapshot.revision
        )

        let first = await manager.beginLogoutIfCurrent(for: failure)
        let second = await manager.beginLogoutIfCurrent(for: failure)

        XCTAssertTrue(first)
        XCTAssertFalse(second)
    }

    func testFailureKeepsCapturedAuthenticationRevision() {
        let revision = UUID()
        let failure = CryoFailure(
            kind: .business,
            message: "login expired",
            businessCode: 10001
        ).attachingAuthenticationRevision(revision)

        XCTAssertEqual(failure.authenticationRevision, revision)
    }

    func testRequestAuthenticationContextKeepsInitialRevision() {
        let initialRevision = UUID()
        let context = RequestAuthenticationContext()

        context.captureIfNeeded(initialRevision)
        context.captureIfNeeded(UUID())

        XCTAssertEqual(context.revision, initialRevision)
    }

    func testInterceptorAdapterCapturesAuthenticationRevisionDuringAdapt() async throws {
        let revision = UUID()
        let authenticationSession = CryoDefaultAuthenticationSessionManager(
            initialState: .authenticated,
            initialRevision: revision
        )
        let authenticationContext = RequestAuthenticationContext()
        let adapter = InterceptorAdapter(
            authenticationSession: authenticationSession,
            authenticationContext: authenticationContext
        )
        let session = Session(startRequestsImmediately: false)
        let url = try XCTUnwrap(URL(string: "https://example.com/test"))

        _ = try await withCheckedThrowingContinuation { continuation in
            adapter.adapt(URLRequest(url: url), for: session) { result in
                continuation.resume(with: result)
            }
        } as URLRequest

        XCTAssertEqual(authenticationContext.revision, revision)
    }

    private func makeResponse(
        statusCode: Int,
        data: Data,
        validationError: Bool = true
    ) throws -> AFDataResponse<Data?> {
        let url = try XCTUnwrap(URL(string: "https://example.com/test"))
        let request = URLRequest(url: url)
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        ))
        let result: Result<Data?, AFError> = validationError
            ? .failure(.responseValidationFailed(reason: .unacceptableStatusCode(code: statusCode)))
            : .success(data)

        return AFDataResponse(
            request: request,
            response: response,
            data: data,
            metrics: nil,
            serializationDuration: 0,
            result: result
        )
    }
}
