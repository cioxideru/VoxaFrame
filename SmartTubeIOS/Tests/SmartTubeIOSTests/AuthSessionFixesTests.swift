import Foundation
import Synchronization
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

// PLAN-0056: a reply that arrives after sign-out must not sign the user back in, and a temporary
// Google error while polling for the device-code token must not end sign-in. `clearSession()` is
// sign-out without the Keychain and the process-wide cookie stores, so tests touch no shared state.

private let testCreds = YouTubeClientCredentials(clientId: "test-client", clientSecret: "test-secret")

private func reply(_ status: Int, _ body: String) -> (Data, URLResponse) {
    let response =
        HTTPURLResponse(
            url: URL(fileURLWithPath: "/token"), statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)
        ?? HTTPURLResponse()
    return (Data(body.utf8), response)
}

/// An AuthService with its own Keychain service, channel state and notification center, whose
/// requests go to `send` instead of the network.
@MainActor
private func makeAuthService(
    _ send: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)
) -> AuthService {
    let auth = AuthService(
        tokenManager: TokenManager(keychainService: "test-auth-fixes-\(UUID().uuidString)"),
        activeChannel: ActiveChannel(), notificationCenter: NotificationCenter())
    auth.evictAccountPlayerData = {}
    auth.sendRequest = send
    return auth
}

/// Holds every request until the test releases it with a reply.
private final class HeldRequest: Sendable {
    let arrived: AsyncStream<Void>
    private let arrivedContinuation: AsyncStream<Void>.Continuation
    private let replies: AsyncStream<(Data, URLResponse)>
    private let replyContinuation: AsyncStream<(Data, URLResponse)>.Continuation

    init() {
        (arrived, arrivedContinuation) = AsyncStream.makeStream()
        (replies, replyContinuation) = AsyncStream.makeStream()
    }

    var send: @Sendable (URLRequest) async throws -> (Data, URLResponse) {
        { [self] _ in
            arrivedContinuation.yield()
            for await reply in replies { return reply }
            throw CancellationError()
        }
    }

    func waitForRequest() async {
        for await _ in arrived { return }
    }

    func release(_ status: Int, _ body: String) {
        replyContinuation.yield(reply(status, body))
    }
}

@MainActor
@Suite("Auth replies after sign-out (PLAN-0056)")
struct AuthLateReplyTests {

    private func signedIn(_ auth: AuthService) {
        auth.accessToken = "old-token"
        auth.refreshToken = "refresh"
        auth.isSignedIn = true
    }

    @Test("A token refresh that finishes after sign-out does not sign back in")
    func lateRefreshAfterSignOut() async {
        let held = HeldRequest()
        let auth = makeAuthService(held.send)
        signedIn(auth)
        let generation = auth.sessionGeneration
        let refresh = Task {
            try await auth.refreshAccessToken(refreshToken: "refresh", creds: testCreds, session: generation)
        }

        await held.waitForRequest()
        auth.clearSession()
        held.release(200, #"{"access_token":"late-token","expires_in":3600}"#)

        await #expect(throws: AuthError.sessionChanged) { try await refresh.value }
        #expect(auth.accessToken == nil)
        #expect(auth.isSignedIn == false)
    }

    @Test("A late permanent refresh failure from an old session does not sign the new session out")
    func lateInvalidGrantKeepsNewSession() async {
        let held = HeldRequest()
        let auth = makeAuthService(held.send)
        signedIn(auth)
        let generation = auth.sessionGeneration
        let refresh = Task {
            try await auth.refreshAccessToken(refreshToken: "refresh", creds: testCreds, session: generation)
        }

        await held.waitForRequest()
        auth.clearSession()
        auth.accessToken = "new-token"
        auth.isSignedIn = true
        held.release(400, #"{"error":"invalid_grant"}"#)

        await #expect(throws: AuthError.sessionChanged) { try await refresh.value }
        #expect(auth.accessToken == "new-token")
        #expect(auth.isSignedIn)
    }

    @Test("A device-code exchange that finishes after sign-out does not sign in")
    func lateDeviceCodeExchange() async {
        let held = HeldRequest()
        let auth = makeAuthService(held.send)
        let exchange = Task { try await auth.exchangeDeviceCode(deviceCode: "code", creds: testCreds) }

        await held.waitForRequest()
        auth.clearSession()
        held.release(200, #"{"access_token":"late-token","refresh_token":"late-refresh","expires_in":3600}"#)

        await #expect(throws: AuthError.sessionChanged) { try await exchange.value }
        #expect(auth.accessToken == nil)
        #expect(auth.refreshToken == nil)
        #expect(auth.isSignedIn == false)
    }

    @Test("An accounts_list reply after sign-out leaves no account name or channels")
    func lateUserInfo() async {
        let held = HeldRequest()
        let auth = makeAuthService(held.send)
        signedIn(auth)
        auth.tokenExpiry = Date().addingTimeInterval(3600)
        let fetch = Task { try await auth.fetchUserInfo() }

        await held.waitForRequest()
        auth.clearSession()
        let account = #"{"accountItem":{"accountName":{"simpleText":"Late User"},"isSelected":true}}"#
        let section = #"{"accountItemSectionRenderer":{"contents":[\#(account)]}}"#
        held.release(200, #"{"contents":[{"accountSectionListRenderer":{"contents":[\#(section)]}}]}"#)

        await #expect(throws: AuthError.sessionChanged) { try await fetch.value }
        #expect(auth.accountName == nil)
        #expect(auth.channels.isEmpty)
    }
}

private func sapisidCookie(_ value: String) -> HTTPCookie? {
    HTTPCookie(properties: [.domain: ".youtube.com", .path: "/", .name: "SAPISID", .value: value, .secure: "TRUE"])
}

/// Holds the MergeSession load until the test releases the cookies it set.
private final class HeldCookies: Sendable {
    let arrived: AsyncStream<Void>
    private let arrivedContinuation: AsyncStream<Void>.Continuation
    private let replies: AsyncStream<[HTTPCookie]>
    private let replyContinuation: AsyncStream<[HTTPCookie]>.Continuation

    init() {
        (arrived, arrivedContinuation) = AsyncStream.makeStream()
        (replies, replyContinuation) = AsyncStream.makeStream()
    }

    var load: @Sendable (URL) async throws -> [HTTPCookie] {
        { [self] _ in
            arrivedContinuation.yield()
            for await cookies in replies { return cookies }
            throw CancellationError()
        }
    }

    func waitForRequest() async {
        for await _ in arrived { return }
    }

    func release(_ cookies: [HTTPCookie]) { replyContinuation.yield(cookies) }
}

@MainActor
@Suite("MergeSession cookies after sign-out (PLAN-0056)")
struct MergeSessionCookieTests {

    private let mergeURL = URL(fileURLWithPath: "/MergeSession")

    /// A signed-in service whose MergeSession load waits for the test and whose cookie store is private.
    private struct Fixture {
        let auth: AuthService
        let held: HeldCookies
        let store: HTTPCookieStorage
    }

    private func makeCookieAuth() -> Fixture {
        let held = HeldCookies()
        let auth = makeAuthService { _ in throw URLError(.notConnectedToInternet) }
        auth.loadCookies = held.load
        let store = URLSessionConfiguration.ephemeral.httpCookieStorage ?? HTTPCookieStorage()
        auth.cookieStorage = store
        auth.accessToken = "token"
        auth.isSignedIn = true
        return Fixture(auth: auth, held: held, store: store)
    }

    @Test("Cookies that arrive after sign-out never reach the shared cookie store")
    func lateCookiesAreDropped() async throws {
        let fixture = makeCookieAuth()
        let (auth, held, store) = (fixture.auth, fixture.held, fixture.store)
        let cookie = try #require(sapisidCookie("late-sapisid"))
        let generation = auth.sessionGeneration
        let exchange = Task { await auth.adoptMergeSession(mergeURL, session: generation) }

        await held.waitForRequest()
        auth.clearSession()
        held.release([cookie])
        await exchange.value

        #expect(store.cookies?.isEmpty ?? true)
        #expect(auth.sapisid == nil)
    }

    @Test("Cookies for the current session are copied to the cookie store and SAPISID is kept")
    func currentCookiesAreAdopted() async throws {
        let fixture = makeCookieAuth()
        let (auth, held, store) = (fixture.auth, fixture.held, fixture.store)
        let cookie = try #require(sapisidCookie("current-sapisid"))
        let exchange = Task { await auth.adoptMergeSession(mergeURL, session: auth.sessionGeneration) }

        await held.waitForRequest()
        held.release([cookie])
        await exchange.value

        #expect(store.cookies?.map(\.value) == ["current-sapisid"])
        #expect(auth.sapisid == "current-sapisid")
    }
}

/// Holds one HTTP response until the test releases it with the SAPISID value to set, and records
/// the cookie store of the session the production loader created.
private final class SetCookieGate: Sendable {
    let sessionJar = Mutex<HTTPCookieStorage?>(nil)
    let arrived: AsyncStream<Void>
    let arrivedContinuation: AsyncStream<Void>.Continuation
    let values: AsyncStream<String>
    let valueContinuation: AsyncStream<String>.Continuation

    init() {
        (arrived, arrivedContinuation) = AsyncStream.makeStream()
        (values, valueContinuation) = AsyncStream.makeStream()
    }

    func waitForRequest() async {
        for await _ in arrived { return }
    }
}

/// Answers every request with `Set-Cookie: SAPISID=…` once the current gate is released. URLSession
/// applies `Set-Cookie` only in its own HTTP stack, never for a custom protocol, so the stub does
/// that step itself: it stores the cookie in the loading session's cookie store, as the real
/// redirect chain would. Only the serialized suite below installs a gate, one test at a time.
private final class HeldSetCookieProtocol: URLProtocol, @unchecked Sendable {
    static let gate = Mutex<SetCookieGate?>(nil)

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let gate = Self.gate.withLock({ $0 }), let url = request.url else { return }
        Task { @Sendable [self, gate, url] in
            gate.arrivedContinuation.yield()
            var value: String?
            for await released in gate.values {
                value = released
                break
            }
            let headers = ["Set-Cookie": "SAPISID=\(value ?? ""); Domain=.youtube.com; Path=/; Secure"]
            if let jar = gate.sessionJar.withLock({ $0 }) {
                jar.setCookies(
                    HTTPCookie.cookies(withResponseHeaderFields: headers, for: url), for: url, mainDocumentURL: nil)
            }
            guard
                let response = HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
            else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

@MainActor
@Suite("MergeSession through the production cookie loader (PLAN-0056)", .serialized)
struct MergeSessionLoaderTests {

    private let mergeURL = URL(string: "https://www.youtube.com/merge-session-test")

    /// A signed-in service that loads MergeSession with the production loader over the stub
    /// protocol, with a private store standing in for the shared one.
    private func makeAuth(gate: SetCookieGate) -> (auth: AuthService, store: HTTPCookieStorage) {
        HeldSetCookieProtocol.gate.withLock { $0 = gate }
        let auth = makeAuthService { _ in throw URLError(.notConnectedToInternet) }
        auth.loadCookies = AuthService.isolatedCookieLoader { config in
            gate.sessionJar.withLock { $0 = config.httpCookieStorage }
            config.protocolClasses = [HeldSetCookieProtocol.self]
        }
        let store = URLSessionConfiguration.ephemeral.httpCookieStorage ?? HTTPCookieStorage()
        auth.cookieStorage = store
        auth.accessToken = "token"
        auth.isSignedIn = true
        return (auth, store)
    }

    @Test("A Set-Cookie response released after sign-out leaves the cookie store unchanged")
    func lateSetCookieIsDropped() async throws {
        let gate = SetCookieGate()
        let (auth, store) = makeAuth(gate: gate)
        let url = try #require(mergeURL)
        let generation = auth.sessionGeneration
        let exchange = Task { await auth.adoptMergeSession(url, session: generation) }

        await gate.waitForRequest()
        auth.clearSession()
        gate.valueContinuation.yield("late-sapisid")
        await exchange.value
        HeldSetCookieProtocol.gate.withLock { $0 = nil }

        // The response did set the cookie, in the loader's private store, not the shared one.
        let jar = try #require(gate.sessionJar.withLock { $0 })
        #expect(jar !== HTTPCookieStorage.shared)
        #expect(jar.cookies?.map(\.value) == ["late-sapisid"])
        #expect(store.cookies?.isEmpty ?? true)
        #expect(HTTPCookieStorage.shared.cookies?.contains { $0.value == "late-sapisid" } != true)
        #expect(auth.sapisid == nil)
    }

    @Test("A Set-Cookie response for the current session reaches the cookie store")
    func currentSetCookieIsAdopted() async throws {
        let gate = SetCookieGate()
        let (auth, store) = makeAuth(gate: gate)
        let url = try #require(mergeURL)
        let exchange = Task { await auth.adoptMergeSession(url, session: auth.sessionGeneration) }

        await gate.waitForRequest()
        gate.valueContinuation.yield("current-sapisid")
        await exchange.value
        HeldSetCookieProtocol.gate.withLock { $0 = nil }

        let jar = try #require(gate.sessionJar.withLock { $0 })
        #expect(jar !== HTTPCookieStorage.shared)
        #expect(store.cookies?.map(\.value) == ["current-sapisid"])
        #expect(HTTPCookieStorage.shared.cookies?.contains { $0.value == "current-sapisid" } != true)
        #expect(auth.sapisid == "current-sapisid")
    }
}

/// Answers the token endpoint from a fixed list, one reply per request, and counts the requests.
private final class ScriptedReplies: Sendable {
    private let state: Mutex<(replies: [(Int, String)], count: Int)>

    init(_ replies: [(Int, String)]) { state = Mutex((replies, 0)) }

    var requestCount: Int { state.withLock { $0.count } }

    var send: @Sendable (URLRequest) async throws -> (Data, URLResponse) {
        { [self] _ in
            let next = state.withLock { state -> (Int, String)? in
                state.count += 1
                return state.replies.isEmpty ? nil : state.replies.removeFirst()
            }
            guard let next else { throw URLError(.badServerResponse) }
            return reply(next.0, next.1)
        }
    }
}

@MainActor
@Suite("Device-code polling on temporary errors (PLAN-0056)")
struct DeviceCodePollingTests {

    private func poll(_ auth: AuthService, expiresAt: Date = .distantFuture) async {
        await auth.pollForToken(
            deviceCode: "code", interval: 0, expiresAt: expiresAt, creds: testCreds, pollImmediately: true)
    }

    @Test("5xx, an HTML error page and a non-JSON body keep polling; access_denied then stops")
    func transientErrorsKeepPolling() async {
        let script = ScriptedReplies([
            (503, "Service Unavailable"),
            (502, "<html><body>Bad Gateway</body></html>"),
            (200, "not json"),
            (500, #"{"error":"internal_failure"}"#),
            (428, #"{"error":"authorization_pending"}"#),
            (403, #"{"error":"access_denied"}"#),
        ])
        let auth = makeAuthService(script.send)

        await poll(auth)

        #expect(script.requestCount == 6)
        #expect(auth.error as? AuthError == .cancelled)
        #expect(auth.isSignedIn == false)
    }

    @Test("A definitive OAuth error stops at once", arguments: ["expired_token", "invalid_client"])
    func definitiveErrorStops(oauthError: String) async {
        let script = ScriptedReplies([(400, #"{"error":"\#(oauthError)"}"#), (503, "")])
        let auth = makeAuthService(script.send)

        await poll(auth)

        #expect(script.requestCount == 1)
        #expect(auth.error != nil)
    }

    @Test("Polling stops when the device code has expired, without another request")
    func stopsAtExpiry() async {
        let script = ScriptedReplies([(503, "")])
        let auth = makeAuthService(script.send)

        await poll(auth, expiresAt: Date().addingTimeInterval(-1))

        #expect(script.requestCount == 0)
        #expect(auth.error as? AuthError == .deviceCodeExpired)
    }

    @Test("slow_down and HTTP 429 raise the interval for every later poll")
    func slowDownRaisesInterval() async {
        let step = AuthService.slowDownIncrement
        #expect(AuthService.pollStep(after: AuthError.slowDown, interval: 5) == .retry(interval: 5 + step))
        #expect(AuthService.pollStep(after: AuthError.temporarilyUnavailable, interval: 10) == .retry(interval: 10))
        #expect(AuthService.pollStep(after: URLError(.timedOut), interval: 10) == .retry(interval: 10))
        #expect(AuthService.pollStep(after: AuthError.cancelled, interval: 10) == .stop)

        let auth = makeAuthService(ScriptedReplies([(429, "Too Many Requests")]).send)
        await #expect(throws: AuthError.slowDown) {
            try await auth.exchangeDeviceCode(deviceCode: "code", creds: testCreds)
        }
    }
}
