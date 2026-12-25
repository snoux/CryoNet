import Alamofire
import XCTest
@testable import CryoNet

/// 通过实际 request 入口观察到达 URLSession 的凭证及请求头。
private final class PolicyStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let info: [String: Any] = [
            "total": 100, "list": [["id": 1, "name": "甲"]], "empty": [], "flag": true,
            "auth": request.value(forHTTPHeaderField: "Authorization") ?? "",
            "app": request.value(forHTTPHeaderField: "X-App") ?? "",
            "local": request.value(forHTTPHeaderField: "X-Local") ?? ""
        ]
        let body: [String: Any] = ["code": url.path == "/failed" ? 77 : 200, "data": info, "alt": ["total": 42]]
        let response = HTTPURLResponse(url: url, statusCode: url.path == "/401" ? 401 : 200,
                                       httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class RequestPolicyTests: XCTestCase {
    struct Item: Codable, Equatable { let id: Int; let name: String }

    private func rules(_ key: String = "data") -> ResponseConfig {
        ResponseConfig(extractData: { json, _ in Result { try json[key].rawData() } },
                       isSuccess: { $0["code"].int == 200 })
    }

    private func api(_ session: CryoSession, global: (@Sendable (CryoFailure, URLRequest?) -> Void)? = nil) -> CryoNet {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PolicyStub.self]
        return CryoNet {
            $0.session = Session(configuration: config)
            $0.baseURL = "https://first.invalid"
            $0.basicHeaders = [.init(name: "X-App", value: "private"), .authorization(bearerToken: "static")]
            $0.useSession(session, responseConfig: rules(), expiredBusinessCodes: [77], handleFailure: global)
        }
    }

    @MainActor func testBusinessPathAndCompleteEnvelope() async throws {
        let net = api(CryoSession())
        let result = net.request(.init(path: "/ok", method: .get))
        let items = try await result.interceptModelArrayAsync(Item.self, keyPath: "list")
        let item = try await result.interceptModelAsync(Item.self, keyPath: "list.0")
        let text = try await result.interceptJSONAsync(keyPath: "list.0.name")
        let flag = try await result.interceptModelAsync(Bool.self, keyPath: "flag")
        let data = try await result.interceptDataAsync(keyPath: "total")
        let empty = try await result.interceptModelArrayAsync(Item.self, keyPath: "empty")
        let full = try await result.interceptJSONAsync()
        let business = try await result.interceptJSONAsync(keyPath: nil)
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
        result.interceptModelArray(type: Item.self, keyPath: "list.8") { _ in XCTFail() } failure: {
            XCTAssertEqual($0.kind, .decoding)
            local.fulfill()
        }
        let ok = expectation(description: "success")
        ok.expectedFulfillmentCount = 3
        result.interceptData(keyPath: "list.0.name") { data in
            XCTAssertEqual(String(decoding: data, as: UTF8.self), #""甲""#)
            ok.fulfill()
        }
        result.interceptModel(type: Int.self, keyPath: "total") { XCTAssertEqual($0, 100); ok.fulfill() }
        result.interceptJSON(keyPath: "flag") { XCTAssertEqual($0.bool, true); ok.fulfill() }
        await fulfillment(of: [forwarded, local, ok], timeout: 3)
    }

    @MainActor func testCrossOriginAnonymousAndSameOrigin() async throws {
        let session = CryoSession()
        try session.login(token: "secret")
        let net = api(session)
        for base in ["https://third.invalid", "http://first.invalid", "https://first.invalid:8443"] {
            let result = net.request(.init(path: base + "/ok", applyBasicURL: false),
                                     headers: [.init(name: "X-Local", value: "public")])
            let data = try await result.interceptJSONAsync(keyPath: nil)
            XCTAssertEqual(data["auth"].string, "")
            XCTAssertEqual(data["app"].string, "")
            XCTAssertEqual(data["local"].string, "public")
            let unauthorized = net.request(.init(path: base + "/401", applyBasicURL: false))
            _ = try? await unauthorized.interceptJSONAsync()
            XCTAssertEqual(unauthorized.request.retryCount, 0)
            XCTAssertTrue(session.isLoggedIn)
        }
        let same = try await net.request(.init(path: "https://FIRST.invalid:443/ok", applyBasicURL: false))
            .interceptJSONAsync(keyPath: nil)
        XCTAssertEqual(same["auth"].string, "Bearer secret")
        XCTAssertEqual(same["app"].string, "private")
        let login = try await net.request(.init(path: "/ok", tokenPolicy: .disabled)).interceptJSONAsync(keyPath: nil)
        XCTAssertEqual(login["auth"].string, "")
        XCTAssertEqual(login["app"].string, "private")
        for path in ["/failed", "/401"] {
            do {
                _ = try await net.request(.init(path: path, tokenPolicy: .disabled)).interceptJSONAsync()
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
        let raw = RequestModel(path: "/ok", interception: .disabled)
        let json = try await net.request(raw).responseJSONAsync()
        XCTAssertEqual(json["data"]["auth"].string, "")
        do { _ = try await net.request(raw).interceptJSONAsync(); XCTFail() }
        catch let failure as CryoFailure { XCTAssertEqual(failure.kind, .interceptorMissing) }
        let alt = DefaultInterceptor(responseConfig: rules("alt"))
        for request in [net.request(raw, interceptor: alt),
                        net.request(.init(path: "/ok", interception: .custom(alt))),
                        net.request(.init(path: "/ok", interception: .response(rules("alt"))))] {
            let total = try await request.interceptModelAsync(Int.self, keyPath: "total")
            XCTAssertEqual(total, 42)
        }
        let standard = try await net.request(.init(path: "/ok")).interceptModelAsync(Int.self, keyPath: "total")
        XCTAssertEqual(standard, 100)
        let bad = net.request(.init(path: "/failed", interception: .response(rules("alt"))))
        do { _ = try await bad.interceptDataAsync(keyPath: "missing"); XCTFail() }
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
        let endpoint = RequestModel(path: "/ok", interception: .response(rules()))
        let auth = try await net.request(endpoint).interceptModelAsync(String.self, keyPath: "auth")
        XCTAssertEqual(auth, "Bearer secret")
        for stream in [RequestModel.streamRequest(path: "/ok", tokenPolicy: .disabled),
                       .streamRequest(path: "https://other.invalid/ok", applyBasicURL: false)] {
            let request = net.streamRequest(stream)
            var body = Data()
            for try await bytes in request.dataStream() { body.append(bytes) }
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let inner = try XCTUnwrap(object["data"] as? [String: Any])
            XCTAssertEqual(inner["auth"] as? String, "")
        }
        let denied = net.request(.init(path: "/401", interception: .response(rules())))
        _ = try? await denied.interceptJSONAsync()
        XCTAssertFalse(session.isLoggedIn)
    }

    @MainActor func testCrossOriginCustomAndLegacyOverrideReceiveNoClientToken() async throws {
        let session = CryoSession()
        try session.login(token: "secret")
        let net = api(session)
        let custom = DefaultInterceptor(responseConfig: rules())
        let endpoint = RequestModel(path: "https://third.invalid/ok", applyBasicURL: false, interception: .custom(custom))
        for result in [net.request(endpoint), net.request(endpoint, interceptor: custom)] {
            let header = try await result.interceptModelAsync(String.self, keyPath: "auth")
            XCTAssertTrue(header.isEmpty)
        }
        XCTAssertTrue(session.isLoggedIn)
    }
}
