import XCTest
import Alamofire
@testable import CryoRequest

private final class SSEStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
        let cursor = request.value(forHTTPHeaderField: "Last-Event-ID")
        var status = 200
        var body = "data: should not arrive\n\n"
        switch url.path {
        case "/resume":
            XCTAssertEqual(url.query, "existing=1&name=A%20%26%20B")
            XCTAssertNil(request.value(forHTTPHeaderField: "Content-Type"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-App"), "override")
            if let cursor {
                XCTAssertEqual(cursor, "42")
                status = 204
            } else {
                body = "retry: 500\nid: 42\ndata: ok\n\nid: 43\ndata: incomplete\n"
            }
        case "/auth":
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer new" {
                body = "id: 1\ndata: first\n\nid: 2\ndata: second\n\n"
            } else {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer old")
                status = 401
            }
        case "/unauthorized": status = 401
        case "/forbidden": status = 403
        case "/busy": status = 503
        case "/json": break
        default: XCTFail("unexpected URL")
        }
        let mime = url.path == "/json" ? "application/json" : "text/event-stream; charset=utf-8"
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": mime])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private actor RefreshTokens: CryoTokenManaging {
    var count = 0
    var reads = 0
    private var token: String? = "old"
    func getToken() async -> String? {
        reads += 1
        return token
    }
    func setToken(_ newToken: String) async { token = newToken }
    func clearToken() async { token = nil }
    func refreshToken() async -> String? {
        count += 1
        token = "new"
        return token
    }
}

final class SSEClientTests: XCTestCase {
    func testEveryByteBoundary() {
        let raw = "\u{FEFF}: ping\r\nretry: 1234\rretry: -5\nretry: 2.0\nid: 7\r\r" +
            "id: x\0y\nevent: 订单\r\ndata:  😀:x\r\ndata: b\n\ndata\n\nid\ndata: z\n\n" +
            "event: ignored\n\n: ping\n\nid: unfinished\ndata: truncated\n"
        let bytes = Data(raw.utf8)
        let expected: [SSEParser.Output] = [
            .retry(1234), .cursor("7"), .event(.init(id: "7", event: "订单", data: " 😀:x\nb")),
            .event(.init(id: "7", event: "message", data: "")),
            .cursor(nil), .event(.init(id: nil, event: "message", data: "z"))
        ]
        for index in 0...bytes.count {
            var parser = SSEParser()
            XCTAssertEqual(parser.consume(bytes.prefix(index)) + parser.consume(bytes.dropFirst(index)), expected)
        }
    }

    @MainActor private func client(_ path: String, tokens: RefreshTokens = RefreshTokens()) -> CryoSSEClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SSEStub.self]
        let net = CryoRequest {
            $0.baseURL = "https://example.invalid"
            $0.defaultHeaders = [.init(name: "x-app", value: "default")]
            $0.tokenManager = tokens
        }
        struct Topic: Encodable { let name: String }
        if path == "/resume" {
            return net.sseClient(path: path + "?existing=1", parameters: Topic(name: "A & B"),
                                 headers: [.init(name: "X-App", value: "override")],
                                 session: Session(configuration: config))
        }
        return net.sseClient(path: path, headers: [.init(name: "X-App", value: "override")],
                             session: Session(configuration: config))
    }

    @MainActor func testResumeThen204() async {
        let stream = client("/resume")
        let done = expectation(description: "204")
        var received = [String]()
        stream.connect { update in
            switch update {
            case .connected: received.append("connected")
            case .event(let event): received.append(event.data)
            case .reconnecting(let delay, let error):
                XCTAssertEqual(delay, 0.5)
                XCTAssertNil(error)
                received.append("retry")
            case .closed: done.fulfill()
            case .failed(let error): XCTFail(error.message)
            }
        }
        stream.connect { _ in XCTFail("duplicate subscription") }
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(received, ["connected", "ok", "retry"])
        XCTAssertEqual(stream.lastEventID, "42")
    }

    @MainActor func testRefreshAndCancelWithinChunk() async {
        let tokens = RefreshTokens()
        let stream = client("/auth", tokens: tokens)
        let done = expectation(description: "first")
        stream.connect { update in
            switch update {
            case .connected: break
            case .event(let event):
                XCTAssertEqual(event.data, "first")
                stream.cancel()
                done.fulfill()
            default: XCTFail("unexpected update")
            }
        }
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(stream.lastEventID, "1")
        let count = await tokens.count
        XCTAssertEqual(count, 1)
    }

    @MainActor func testTerminalResponses() async {
        for (path, code) in [("/unauthorized", 401), ("/forbidden", 403), ("/json", 200)] {
            let tokens = RefreshTokens()
            let stream = client(path, tokens: tokens)
            let done = expectation(description: path)
            stream.connect { update in
                guard case .failed(let failure) = update else { return XCTFail("unexpected update") }
                XCTAssertEqual(failure.statusCode, code)
                done.fulfill()
            }
            await fulfillment(of: [done], timeout: 2)
            let count = await tokens.count
            XCTAssertEqual(count, code == 401 ? 1 : 0)
            withExtendedLifetime(stream) {}
        }
    }

    @MainActor func testCancelDuringBackoff() async {
        let tokens = RefreshTokens()
        let stream = client("/busy", tokens: tokens)
        let done = expectation(description: "retry scheduled")
        stream.connect { update in
            guard case .reconnecting(let delay, let failure) = update else { return XCTFail("unexpected update") }
            XCTAssertEqual(delay, 1)
            XCTAssertEqual(failure?.statusCode, 503)
            stream.cancel()
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 2)
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        let reads = await tokens.reads
        XCTAssertEqual(reads, 1)
        withExtendedLifetime(stream) {}
    }
}
