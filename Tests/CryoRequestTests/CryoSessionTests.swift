import Alamofire
import Observation
import XCTest
@testable import CryoRequest

/// 仅由主线程测试和主线程会话读写。
private final class TestStore: CryoTokenStoring, @unchecked Sendable {
    var value: String?
    var fails = false
    func load() throws -> String? {
        if fails { throw CocoaError(.fileReadUnknown) }
        return value
    }
    func save(_ token: String) throws {
        if fails { throw CocoaError(.fileWriteUnknown) }
        value = token
    }
    func delete() throws {
        if fails { throw CocoaError(.fileWriteUnknown) }
        value = nil
    }
}

final class CryoSessionTests: XCTestCase {
    private func client(_ session: CryoSession, codes: Set<Int> = []) -> CryoRequest {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LifecycleStub.self]
        return CryoRequest {
            $0.baseURL = "https://example.invalid"
            $0.session = Session(configuration: config)
            $0.authSession = session
            $0.responseConfig = CryoResponseConfiguration(
                isSuccess: { _ in codes.isEmpty }, extractBusinessCode: { _, _ in 99 }
            )
            $0.failureHandler = .init(expiredBusinessCodes: codes)
        }
    }

    @MainActor func testRestoreObservationAndInvalidation() async throws {
        let store = TestStore()
        store.value = "old"
        store.fails = true
        let session = CryoSession(store: store)
        XCTAssertFalse(session.isLoggedIn)
        XCTAssertNotNil(session.storageError)
        let observed = expectation(description: "login observed")
        withObservationTracking { _ = session.isLoggedIn } onChange: { observed.fulfill() }
        var changes = [Bool]()
        session.onLoginChange = { changes.append($0) }
        store.fails = false
        try session.restore()
        await fulfillment(of: [observed], timeout: 1)
        XCTAssertNil(session.storageError)
        let previous = session.revision
        try session.login(token: "old")
        XCTAssertFalse(try session.invalidate(ifCurrent: previous))
        XCTAssertTrue(try session.invalidate(ifCurrent: session.revision))
        try session.logout()
        XCTAssertNil(store.value)
        XCTAssertEqual(changes, [true, true, false])
    }

    @MainActor func testFailedPersistenceRetainsCommittedState() async throws {
        let store = TestStore()
        let session = CryoSession(store: store)
        try session.login(token: "old")
        let revision = session.revision
        for invalid in ["", " ", "a\rb", "x\ny", "Bearer old"] {
            XCTAssertThrowsError(try session.login(token: invalid))
            XCTAssertThrowsError(try CryoKeychainStore(service: UUID().uuidString).save(invalid))
        }
        store.fails = true
        XCTAssertThrowsError(try session.login(token: "changed"))
        XCTAssertThrowsError(try session.logout())
        XCTAssertEqual(session.revision, revision)
        XCTAssertTrue(session.isLoggedIn)
        let token = await session.getToken()
        XCTAssertEqual(token, "old")
        XCTAssertEqual(store.value, token)
    }

    @MainActor func testLateRefreshAndLogoutCannotReplaceNewLogin() async throws {
        let started = expectation(description: "refresh")
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let store = TestStore()
        let session = CryoSession(store: store) { _ in
            started.fulfill()
            for await _ in stream { break }
            return "stale"
        }
        try session.login(token: "same")
        let task = Task { await session.refreshToken() }
        await fulfillment(of: [started], timeout: 1)
        let acquired = await session.beginLogoutIfCurrent(expectedRevision: session.revision)
        XCTAssertTrue(acquired)
        try session.login(token: "same")
        await session.markLoggedOut()
        continuation.finish()
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertEqual(store.value, "same")
        XCTAssertTrue(session.isLoggedIn)
    }

    @MainActor func testHTTPRefreshAndFinal401() async throws {
        let store = TestStore()
        let session = CryoSession(store: store) { _ in "new" }
        try session.login(token: "old")
        let revision = session.revision
        let net = client(session)
        _ = try await net.request(.init(path: "/auth", method: .get)).fullJSON()
        XCTAssertEqual(store.value, "new")
        XCTAssertEqual(session.revision, revision)
        _ = try? await net.request(.init(path: "/denied", method: .get)).fullJSON()
        XCTAssertTrue(session.isLoggedIn)
        var changes = [Bool]()
        session.onLoginChange = { changes.append($0) }
        let first = net.request(.init(path: "/always", method: .get))
        let second = net.request(.init(path: "/always", method: .get))
        _ = try? await first.fullJSON()
        _ = try? await second.fullJSON()
        XCTAssertEqual(changes, [false])
        XCTAssertNil(store.value)
    }

    @MainActor func testOnlyConfiguredBusinessCodeExpires() async throws {
        let session = CryoSession()
        try session.login(token: "old")
        for code in [98, 99] {
            let net = client(session, codes: [code])
            do {
                _ = try await net.request(.init(path: "/document", method: .get)).fullJSON()
                XCTFail()
            } catch let failure as CryoFailure {
                XCTAssertEqual(failure.businessCode, 99)
            }
            await Task.yield()
            XCTAssertEqual(session.isLoggedIn, code != 99)
        }
    }

    @MainActor func testTemporaryRefreshFailureRetainsLogin() async throws {
        let session = CryoSession { _ in throw URLError(.timedOut) }
        try session.login(token: "old")
        let net = client(session)
        do {
            _ = try await net.request(.init(path: "/auth", method: .get)).fullJSON()
            XCTFail()
        } catch let failure as CryoFailure {
            XCTAssertEqual(failure.statusCode, 401)
        }
        XCTAssertTrue(session.isLoggedIn)
    }

    @MainActor func testSSEFinal401Expires() async throws {
        let session = CryoSession()
        try session.login(token: "old")
        let net = client(session)
        let stream = net.sseClient(path: "/always")
        let failed = expectation(description: "expired")
        stream.connect { update in
            if case .failed(let failure) = update {
                XCTAssertEqual(failure.kind, .authenticationExpired)
                failed.fulfill()
            }
        }
        await fulfillment(of: [failed], timeout: 2)
        XCTAssertFalse(session.isLoggedIn)
        XCTAssertEqual(stream.state, .failed)
    }

    @MainActor func testIndependentObserversAndRelease() throws {
        let session = CryoSession()
        XCTAssertTrue(CryoSession.shared === CryoSession.shared)
        XCTAssertFalse(CryoSession.shared === session)
        var a = [Bool](), b = [Bool](), legacy = [Bool]()
        session.onLoginChange = { legacy.append($0) }
        let first = session.observeLoginState { a.append($0) }
        var second: CryoSessionObservation? = session.observeLoginState(deliverCurrent: false) { b.append($0) }
        XCTAssertNotNil(second)
        try session.login(token: "one")
        first.cancel()
        first.cancel()
        try session.login(token: "two")
        second = nil
        try session.logout()
        XCTAssertEqual(a, [false, true])
        XCTAssertEqual(b, [true, true])
        XCTAssertEqual(legacy, [true, true, false])
    }

    @MainActor func testIndependentStreamsAndFinish() async throws {
        var session: CryoSession? = CryoSession()
        var first = session!.loginStates.makeAsyncIterator()
        var second = session!.loginStates.makeAsyncIterator()
        let initial = await first.next()
        XCTAssertEqual(initial, false)
        try session?.login(token: "one")
        let loggedIn = await first.next()
        let latest = await second.next()
        XCTAssertEqual(loggedIn, true)
        XCTAssertEqual(latest, true)
        session = nil
        let finished = await first.next()
        XCTAssertNil(finished)
    }

    @MainActor func testCancellingOneStreamLeavesOthersActive() async throws {
        let session = CryoSession()
        var remaining = session.loginStates.makeAsyncIterator()
        let first = session.loginStates
        let consumer = Task {
            for await _ in first {}
        }
        consumer.cancel()
        await consumer.value
        try session.login(token: "one")
        let value = await remaining.next()
        XCTAssertEqual(value, true)
    }

    @MainActor func testReentrantLogoutStopsStaleDelivery() throws {
        let session = CryoSession()
        var states = [Bool]()
        let first = session.observeLoginState { if $0 { try? session.logout() } }
        let second = session.observeLoginState { states.append($0) }
        try session.login(token: "one")
        XCTAssertEqual(states.last, false)
        XCTAssertFalse(session.isLoggedIn)
        withExtendedLifetime((first, second)) {}
    }

    @MainActor func testComputedViewModelStateTracksSession() async throws {
        let model = Model()
        let changed = expectation(description: "nested login state")
        withObservationTracking { _ = model.isLoggedIn } onChange: { changed.fulfill() }
        try model.session.login(token: "one")
        await fulfillment(of: [changed], timeout: 1)
        XCTAssertTrue(model.isLoggedIn)
    }
}

@MainActor @Observable
private final class Model {
    let session = CryoSession()
    var isLoggedIn: Bool { session.isLoggedIn }
}
