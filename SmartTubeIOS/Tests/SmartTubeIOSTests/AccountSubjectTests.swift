import Foundation
import Testing

@testable import SmartTubeIOSCore

/// Answers Google's tokeninfo with `body` and counts the requests.
private final class TokenInfoStub: URLProtocol, @unchecked Sendable {
    // The serialized suite sets the body before a request; callbacks only read it.
    nonisolated(unsafe) static var body = Data()
    // Callbacks append before finishing a request; the serialized suite reads only after awaiting it.
    nonisolated(unsafe) static var requests: [URLRequest] = []

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        guard let url = request.url,
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Account subject for per-account offline history", .serialized)
struct AccountSubjectTests {
    private func api(token: String?) -> InnerTubeAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TokenInfoStub.self]
        TokenInfoStub.requests = []
        return InnerTubeAPI(authToken: token, session: URLSession(configuration: configuration))
    }

    @Test func signedOutAsksNothing() async {
        let api = api(token: nil)
        #expect(await api.accountSubject() == nil)
        #expect(TokenInfoStub.requests.isEmpty)
    }

    @Test func readsTheSubjectOncePerSignInSessionWithoutPuttingTheTokenInTheURL() async {
        TokenInfoStub.body = Data(#"{"sub":"1234567890","aud":"x"}"#.utf8)
        let api = api(token: "token-1")
        #expect(await api.accountSubject() == "1234567890")
        await api.setAuthToken("token-1-refreshed")
        #expect(await api.accountSubject() == "1234567890")
        #expect(TokenInfoStub.requests.count == 1)
        #expect(TokenInfoStub.requests.first?.httpMethod == "POST")
        #expect(TokenInfoStub.requests.first?.url?.query == nil)
        // A new sign-in (after a sign-out) may be another account: read again.
        await api.setAuthToken(nil)
        await api.setAuthToken("token-2")
        TokenInfoStub.body = Data(#"{"sub":"2222"}"#.utf8)
        #expect(await api.accountSubject() == "2222")
        #expect(TokenInfoStub.requests.count == 2)
    }

    @Test func aTokenWithoutOpenIDHasNoSubject() async {
        TokenInfoStub.body = Data(#"{"aud":"x","scope":"https://www.googleapis.com/auth/youtube"}"#.utf8)
        let api = api(token: "token")
        #expect(await api.accountSubject() == nil)
        #expect(InnerTubeAPI.subject(fromTokenInfo: Data(#"{"sub":""}"#.utf8)) == nil)
    }
}
