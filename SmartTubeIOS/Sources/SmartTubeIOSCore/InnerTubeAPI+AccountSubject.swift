import Foundation

extension InnerTubeAPI {
    static let tokenInfoURL = URL(string: "https://www.googleapis.com/oauth2/v3/tokeninfo")!

    /// The signed-in Google account's stable ID (the OpenID `sub` claim of the current token), read from Google's
    /// tokeninfo once per sign-in session; a token refresh keeps it. Nil while signed out, when the token was issued
    /// without the `openid` scope, or when the request fails. Unlike the display name it never collides between
    /// accounts, and unlike `AuthService.gaiaId` it is available after a relaunch.
    public func accountSubject() async -> String? {
        guard let token = authToken else { return nil }
        let current = signInSession
        if let cached = accountSubjectCache, cached.session == current { return cached.subject }
        var request = URLRequest(url: Self.tokenInfoURL)
        // POST keeps the token out of the URL.
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "access_token", value: token)]
        request.httpBody = form.percentEncodedQuery.map { Data($0.utf8) }
        guard let (data, response) = try? await session.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let subject = Self.subject(fromTokenInfo: data),
            signInSession == current
        else { return nil }
        accountSubjectCache = (current, subject)
        return subject
    }

    /// The selected Brand Account's page ID; nil for the account's primary channel.
    public var activePageID: String? { activeChannel.pageId }

    static func subject(fromTokenInfo data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let subject = json["sub"] as? String, !subject.isEmpty
        else { return nil }
        return subject
    }
}
