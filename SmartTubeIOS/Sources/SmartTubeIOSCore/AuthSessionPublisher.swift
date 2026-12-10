import Foundation

// MARK: - AuthSessionPublisher (PLAN-0058)

/// Hands the signed-in account's OAuth token, web-session SAPISID and sign-in session to the app's shared
/// `InnerTubeAPI` as one pair. Every publication takes the next revision, and the API applies only a newer one, so
/// two hops that run out of order cannot leave a signed-in token without its SAPISID, a SAPISID after sign-out, or
/// one account's token with another's session. Once it has published, the API's older single-value setters can no
/// longer replace the pair.
@MainActor
public final class AuthSessionPublisher {
    private let api: InnerTubeAPI
    private var revision = 0

    public init(api: InnerTubeAPI) {
        self.api = api
    }

    /// Publishes the current values; call it on every change of the token, the SAPISID or the session.
    @discardableResult
    public func publish(token: String?, sapisid: String?, sessionID: Int) -> Task<Void, Never> {
        revision += 1
        let revision = revision
        let api = api
        return Task { await api.setSession(token: token, sapisid: sapisid, sessionID: sessionID, revision: revision) }
    }
}
