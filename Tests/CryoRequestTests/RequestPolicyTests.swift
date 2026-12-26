import Alamofire
import XCTest
@testable import CryoRequest

/// 通过实际 request 入口观察到达 URLSession 的凭证及请求头。
private final class PolicyStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let info: [String: Any] = [
            "accept": request.value(forHTTPHeaderField: "Accept") ?? "",
            "content": request.value(forHTTPHeaderField: "Content-Type") ?? "",
            "lang": request.value(forHTTPHeaderField: "Accept-Language") ?? "",
            "idempotencyKey": request.value(forHTTPHeaderField: "Idempotency-Key") ?? "",
            "cache": request.value(forHTTPHeaderField: "Cache-Control") ?? "",
            "total": 100, "list": [["id": 1, "name": "甲"]], "empty": [], "flag": true,
            "auth": request.value(forHTTPHeaderField: "Authorization") ?? "",
            "app": request.value(forHTTPHeaderField: "X-App") ?? "",
            "local": request.value(forHTTPHeaderField: "X-Local") ?? ""
        ]
        let body: [String: Any] = ["code": url.path == "/failed" ? 77 : 200, "data": info, "alt": ["total": 42]]
        let response = HTTPURLResponse(url: url, statusCode: url.path == "/401" ? 401 : 200,
                                       httpVersion: nil, headerFields: ["Content-Type": url.path == "/text" ? "text/plain" : "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class RequestPolicyTests: XCTestCase {
    struct Item: Codable, Equatable { let id: Int; let name: String }

    private func rules(_ key: String = "data") -> CryoResponseConfiguration {
        CryoResponseConfiguration(extractData: { json, _ in Result { try json[key].rawData() } },
                       isSuccess: { $0["code"].int == 200 })
    }

    private func api(_ session: CryoSession, global: (@Sendable (CryoFailure, URLRequest?) -> Void)? = nil) -> CryoRequest {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PolicyStub.self]
        return CryoRequest {
            $0.session = Session(configuration: config)
            $0.baseURL = "https://first.invalid"
            $0.defaultHeaders = [.init(name: "X-App", value: "private"), .authorization(bearerToken: "static")]
            $0.authSession = session
            $0.responseConfig = rules()
            $0.failureHandler = .init(expiredBusinessCodes: [77], onFailure: { global?($0, nil) })
        }
    }

    @MainActor func testIdempotencyKeyIsScopedToOneRequest() async throws {
        let net = api(CryoSession())
        let endpoint = CryoEndpoint(path: "/orders")
        let key = "order-123"
        let result = try await net.request(endpoint, headers: [.idempotencyKey(key)]).json()
        XCTAssertEqual(result["idempotencyKey"].string, key)
        XCTAssertEqual(result["app"].string, "private")

        let next = try await net.request(endpoint).json()
        XCTAssertEqual(next["idempotencyKey"].string, "")

        let quoted = #""order-456""#
        let override = try await net.request(endpoint, headers: [
            .init(name: "idempotency-key", value: key), .idempotencyKey(quoted)
        ]).json()
        XCTAssertEqual(override["idempotencyKey"].string, quoted)
    }

    @MainActor func testBusinessPathAndCompleteEnvelope() async throws {
        let net = api(CryoSession())
        let result = net.request(.init(path: "/ok", method: .get))
        let items = try await result.models(Item.self, keyPath: "list")
        let item = try await result.model(Item.self, keyPath: "list.0")
        let text = try await result.json(keyPath: "list.0.name")
        let flag = try await result.model(Bool.self, keyPath: "flag")
        let data = try await result.data(keyPath: "total")
        let empty = try await result.models(Item.self, keyPath: "empty")
        let full = try await result.fullJSON()
        let business = try await result.json(keyPath: nil)
        XCTAssertEqual(items, [item])
        XCTAssertEqual(item.name, "甲")
        XCTAssertEqual(text.string, "甲")
        XCTAssertTrue(flag)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "100")
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(full["code"].int, 200)
        XCTAssertNil(business["code"].int)
        XCTAssertEqual(business["total"].int, 100)
    }

    @MainActor func testMissingPathAndCallbacks() async throws {
        let forwarded = expectation(description: "global")
        let local = expectation(description: "local")
        let net = api(CryoSession()) { failure, _ in
            XCTAssertEqual(failure.kind, .decoding)
            forwarded.fulfill()
        }
        let result = net.request(.init(path: "/ok"))
        result.models(Item.self, keyPath: "list.8") { _ in XCTFail() } failure: {
            XCTAssertEqual($0.kind, .decoding)
            local.fulfill()
        }
        let ok = expectation(description: "success")
        ok.expectedFulfillmentCount = 3
        result.data(keyPath: "list.0.name") { data in
            XCTAssertEqual(String(decoding: data, as: UTF8.self), #""甲""#)
            ok.fulfill()
        }
        result.model(Int.self, keyPath: "total") { XCTAssertEqual($0, 100); ok.fulfill() }
        result.json(keyPath: "flag") { XCTAssertEqual($0.bool, true); ok.fulfill() }
        await fulfillment(of: [forwarded, local, ok], timeout: 3)
    }

    @MainActor func testCrossOriginAnonymousAndSameOrigin() async throws {
        let session = CryoSession()
        try session.login(token: "secret")
        let net = api(session)
        for base in ["https://third.invalid", "http://first.invalid", "https://first.invalid:8443"] {
            let result = net.request(.init(path: base + "/ok", useBaseURL: false),
                                     headers: [.init(name: "X-Local", value: "public")])
            let data = try await result.json(keyPath: nil)
            XCTAssertEqual(data["auth"].string, "")
            XCTAssertEqual(data["app"].string, "")
            XCTAssertEqual(data["local"].string, "public")
            let unauthorized = net.request(.init(path: base + "/401", useBaseURL: false))
            _ = try? await unauthorized.fullJSON()
            XCTAssertEqual(unauthorized.request.retryCount, 0)
            XCTAssertTrue(session.isLoggedIn)
        }
        let same = try await net.request(.init(path: "https://FIRST.invalid:443/ok", useBaseURL: false))
            .json(keyPath: nil)
        XCTAssertEqual(same["auth"].string, "Bearer secret")
        XCTAssertEqual(same["app"].string, "private")
        let login = try await net.request(.init(path: "/ok", sendToken: false)).json(keyPath: nil)
        XCTAssertEqual(login["auth"].string, "")
        XCTAssertEqual(login["app"].string, "private")
        for path in ["/failed", "/401"] {
            do {
                _ = try await net.request(.init(path: path, sendToken: false)).fullJSON()
                XCTFail()
            } catch let error as CryoFailure {
                XCTAssertNil(error.authenticationRevision)
                XCTAssertEqual(error.kind, path == "/401" ? .authenticationExpired : .business)
            }
            XCTAssertTrue(session.isLoggedIn)
        }
    }

    @MainActor func testOverridesAndSessionIsolation() async throws {
        let session = CryoSession()
        try session.login(token: "secret")
        let failed = expectation(description: "failure")
        let net = api(session) { error, _ in
            XCTAssertEqual(error.businessCode, 77)
            failed.fulfill()
        }
        let raw = CryoEndpoint(path: "/ok", sendToken: false, responseConfig: .raw)
        let json = try await net.request(raw).rawJSON()
        XCTAssertEqual(json["data"]["auth"].string, "")
        let complete = try await net.request(raw).json()
        XCTAssertEqual(complete["code"].int, 200)
        for request in [net.request(.init(path: "/ok", responseConfig: rules("alt")))] {
            let total = try await request.model(Int.self, keyPath: "total")
            XCTAssertEqual(total, 42)
        }
        let standard = try await net.request(.init(path: "/ok")).model(Int.self, keyPath: "total")
        XCTAssertEqual(standard, 100)
        let bad = net.request(.init(path: "/failed", responseConfig: rules("alt")))
        do { _ = try await bad.data(keyPath: "missing"); XCTFail() }
        catch let error as CryoFailure { XCTAssertEqual(error.kind, .business) }
        await fulfillment(of: [failed], timeout: 2)
        await Task.yield()
        XCTAssertFalse(session.isLoggedIn)
    }

    func testRedirectPolicy() {
        let url = URL(string: "https://first.invalid/a")!
        let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: nil)!
        let task = URLSession.shared.dataTask(with: url)
        defer { task.cancel() }
        for target in ["https://first.invalid/b", "https://first.invalid.other/b", "http://first.invalid/b"] {
            let request = URLRequest(url: URL(string: target)!)
            OriginRedirect(upstream: nil).task(task, willBeRedirectedTo: request, for: response) {
                XCTAssertEqual($0 != nil, target == "https://first.invalid/b")
            }
        }
    }

    @MainActor func testResponseOnlyRetainsAuthAndAnonymousStreamOmitsCredentials() async throws {
        let session = CryoSession()
        try session.login(token: "secret")
        let net = api(session)
        let endpoint = CryoEndpoint(path: "/ok", responseConfig: rules())
        let auth = try await net.request(endpoint).model(String.self, keyPath: "auth")
        XCTAssertEqual(auth, "Bearer secret")
        for stream in [CryoEndpoint.init(path: "/ok", method: .get, sendToken: false),
                       .init(path: "https://other.invalid/ok", useBaseURL: false, method: .get)] {
            let request = net.streamRequest(stream)
            var body = Data()
            for try await bytes in request.dataStream() { body.append(bytes) }
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let inner = try XCTUnwrap(object["data"] as? [String: Any])
            XCTAssertEqual(inner["auth"] as? String, "")
        }
        let denied = net.request(.init(path: "/401", responseConfig: rules()))
        _ = try? await denied.fullJSON()
        XCTAssertFalse(session.isLoggedIn)
    }

    @MainActor func testIndependentSessionAndSilentFailure() async throws {
        let session = CryoSession()
        let other = CryoSession()
        try session.login(token: "secret")
        try other.login(token: "independent")
        let net = api(session) { _, _ in XCTFail() }
        for (credentials, expected) in [(session, ""), (other, "Bearer independent")] {
            let endpoint = CryoEndpoint(path: "https://third.invalid/ok", useBaseURL: false, authSession: credentials)
            let header = try await net.request(endpoint).model(String.self, keyPath: "auth")
            XCTAssertEqual(header, expected)
        }
        let denied = CryoEndpoint(path: "https://third.invalid/401", useBaseURL: false,
                                  authSession: other, failureHandler: .silent)
        do { _ = try await net.request(denied).json(); XCTFail() }
        catch let failure as CryoFailure { XCTAssertEqual(failure.statusCode, 401) }
        XCTAssertFalse(other.isLoggedIn)
        XCTAssertTrue(session.isLoggedIn)
    }

    private struct Marker: CryoRequestAdapter {
        let value: String
        func adapt(_ request: URLRequest) async throws -> URLRequest {
            var request = request
            request.setValue(value, forHTTPHeaderField: "X-Local")
            return request
        }
    }

    @MainActor func testAdapterAndTokenAreIndependent() async throws {
        let session = CryoSession()
        try session.login(token: "token")
        var config = api(session).getConfiguration()
        config.requestAdapter = Marker(value: "global")
        config.responseConfig = .standard(successCodes: [200])
        let net = CryoRequest(configuration: config)
        let login = try await net.request(.init(path: "/ok", sendToken: false)).json()
        XCTAssertEqual(login["auth"].string, "")
        XCTAssertEqual(login["local"].string, "global")
        let normal = try await net.request(.init(path: "/ok", requestAdapter: .disabled)).json()
        XCTAssertEqual(normal["auth"].string, "Bearer token")
        XCTAssertEqual(normal["local"].string, "")
        config.sendToken = false
        let other = CryoRequest(configuration: config)
        let optedIn = try await other.request(.init(path: "/ok", sendToken: true,
                                                     requestAdapter: Marker(value: "local"))).json()
        XCTAssertEqual(optedIn["local"].string, "local")
        XCTAssertEqual(optedIn["auth"].string, "Bearer token")
        let third = try await net.request(.init(path: "https://other.invalid/ok", useBaseURL: false)).json()
        XCTAssertEqual(third["local"].string, "")
        XCTAssertEqual(third["auth"].string, "")
    }

    @MainActor func testGuestAndExplicitAnonymousFailure() async throws {
        let session = CryoSession()
        var config = api(session).getConfiguration()
        let ordinary = expectation(description: "普通失败")
        ordinary.expectedFulfillmentCount = 2
        config.failureHandler = .init(onSessionExpired: { _ in XCTFail() }, onFailure: { failure in
            XCTAssertEqual(failure.businessCode, 200)
            XCTAssertEqual(failure.statusCode, 401)
            ordinary.fulfill()
        })
        let net = CryoRequest(configuration: config)
        let guest = try await net.request(.init(path: "/ok")).json()
        XCTAssertEqual(guest["auth"].string, "")
        _ = try? await net.request(.init(path: "/401")).json()
        try session.login(token: "current")
        _ = try? await net.request(.init(path: "/401", sendToken: false)).json()
        await fulfillment(of: [ordinary], timeout: 2)
        XCTAssertTrue(session.isLoggedIn)
    }

    @MainActor func testFailureHandlerOverridesOnlyThisEndpoint() async throws {
        let session = CryoSession()
        try session.login(token: "current")
        let global = expectation(description: "全局处理")
        let local = expectation(description: "独立处理")
        let net = api(session) { failure, _ in
            XCTAssertEqual(failure.kind, .decoding)
            global.fulfill()
        }
        let endpoint = CryoEndpoint(path: "/failed", failureHandler: .init(onFailure: { failure in
            XCTAssertEqual(failure.businessCode, 77)
            local.fulfill()
        }))
        _ = try? await net.request(endpoint).json()
        XCTAssertTrue(session.isLoggedIn)
        _ = try? await net.request(.init(path: "/ok")).json(keyPath: "missing")
        await fulfillment(of: [local, global], timeout: 2)
        XCTAssertTrue(session.isLoggedIn)
    }

    func testDefaultAndTypedHeaders() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PolicyStub.self]
        let net = CryoRequest {
            $0.session = Session(configuration: config)
            $0.baseURL = "https://first.invalid"
            $0.defaultHeaders.append(.acceptLanguage(.simplifiedChinese))
        }
        let endpoint = CryoEndpoint(path: "/ok")
        let defaults = try await net.request(endpoint, parameters: ["id": 7]).json(keyPath: "data")
        XCTAssertEqual(defaults["accept"].string, "application/json, */*;q=0.1")
        XCTAssertEqual(defaults["content"].string, "application/json")
        XCTAssertEqual(defaults["lang"].string, "zh-Hans")
        let local = try await net.request(endpoint, headers: [
            .accept(.json), .contentType(.form), .acceptLanguage(.english), .cacheControl(.maxAge(60))
        ]).json(keyPath: "data")
        XCTAssertEqual(local["accept"].string, "application/json")
        XCTAssertEqual(local["content"].string, "application/x-www-form-urlencoded")
        XCTAssertEqual(local["lang"].string, "en")
        XCTAssertEqual(local["cache"].string, "max-age=60")
        let text = try await net.request(.init(path: "/text", method: .get)).data()
        XCTAssertFalse(text.isEmpty)
        let explicit = try await net.request(.init(path: "/text", method: .get),
                                             headers: [.accept(.text)]).json(keyPath: "data")
        XCTAssertEqual(explicit["accept"].string, "text/plain")
        XCTAssertEqual(explicit["lang"].string, "zh-Hans")
        XCTAssertEqual(HTTPHeader.cacheControl(.noStore).value, "no-store")
        XCTAssertEqual(HTTPHeader.accept("application/custom").value, "application/custom")
    }
}

final class ParameterEncodingTests: XCTestCase {
    struct Input: Encodable {
        let name = "A & B"
        enum CodingKeys: String, CodingKey { case name = "display_name" }
    }

    private func client() -> CryoRequest {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PolicyStub.self]
        return CryoRequest {
            $0.baseURL = "https://first.invalid"
            $0.session = Session(configuration: configuration)
        }
    }

    func testQueryMethodsPreserveURLAndOmitBody() async throws {
        let api = client()
        for method: HTTPMethod in [.get, .head, .delete] {
            let endpoint = CryoEndpoint(path: "/ok?page=1", method: method)
            let result = api.request(endpoint, parameters: Input())
            _ = try await result.data()
            let sent = try XCTUnwrap(result.request.request)
            XCTAssertEqual(sent.url?.query, "page=1&display_name=A%20%26%20B")
            XCTAssertNil(sent.httpBody)
            XCTAssertNil(sent.value(forHTTPHeaderField: "Content-Type"))
        }
    }

    func testJSONAndHeaderPrecedence() async throws {
        var configuration = client().getConfiguration()
        configuration.defaultHeaders.append(.contentType("application/global"))
        let api = CryoRequest(configuration: configuration)
        for method: HTTPMethod in [.post, .put, .patch] {
            let result = api.request(.init(path: "/ok", method: method), parameters: [Input()],
                                     headers: [.contentType("application/local")])
            _ = try await result.data()
            let sent = try XCTUnwrap(result.request.request)
            XCTAssertEqual(sent.value(forHTTPHeaderField: "Content-Type"), "application/local")
            let json = try JSONSerialization.jsonObject(with: XCTUnwrap(sent.httpBody)) as? [[String: String]]
            XCTAssertEqual(json, [["display_name": "A & B"]])
        }
        let request = api.request(.init(path: "/ok", encoding: .form), parameters: Input())
        _ = try await request.data()
        XCTAssertEqual(request.request.request?.value(forHTTPHeaderField: "Content-Type"), "application/global")
    }

    func testStreamMatchesDictionaryAndModel() async throws {
        let api = client()
        for encoding: CryoParameterEncoding in [.form, .query, .json, .custom({ request, fields in
            var value = try request.asURLRequest()
            value.setValue(fields?["display_name"] as? String, forHTTPHeaderField: "X-Name")
            return value
        })] {
            let endpoint = CryoEndpoint(path: "/ok", encoding: encoding)
            let dictionary: [String: Any] = ["display_name": "A & B"]
            let response = api.request(endpoint, parameters: dictionary)
            _ = try await response.data()
            let stream = api.streamRequest(endpoint, parameters: Input())
            for try await _ in stream.dataStream() {}
            let sent = try XCTUnwrap(response.request.request)
            let streamed = try XCTUnwrap(stream.request.request)
            XCTAssertEqual(sent.url, streamed.url)
            XCTAssertEqual(sent.httpBody, streamed.httpBody)
            let content = sent.value(forHTTPHeaderField: "Content-Type")
            XCTAssertEqual(content, streamed.value(forHTTPHeaderField: "Content-Type"))
            switch encoding {
            case .form:
                XCTAssertTrue(content?.hasPrefix("application/x-www-form-urlencoded") == true)
                XCTAssertEqual(String(decoding: try XCTUnwrap(sent.httpBody), as: UTF8.self), "display_name=A%20%26%20B")
            case .json: XCTAssertEqual(content, "application/json")
            case .query: XCTAssertEqual(sent.url?.query, "display_name=A%20%26%20B")
            case .custom: XCTAssertEqual(streamed.value(forHTTPHeaderField: "X-Name"), "A & B")
            case .automatic: XCTFail()
            }
        }
    }

    func testEncodingFailureStopsBeforeSending() async throws {
        let api = client()
        let response = api.request(.init(path: "/ok", method: .get), parameters: [Input()])
        do { _ = try await response.data(); XCTFail() }
        catch { XCTAssertNil(response.request.task) }
        let stream = api.streamRequest(.init(path: "/ok"), parameters: Double.nan)
        do { for try await _ in stream.dataStream() {}; XCTFail() }
        catch { XCTAssertNil(stream.request.task) }
    }
}
