import Foundation
import SmartTubeIOSCore

extension AuthService {

    // MARK: - Poll timing (RFC 8628 §3.2, §3.5)

    /// Default and lowest interval between token polls.
    static let minimumPollInterval: TimeInterval = 5
    /// Added to the interval for this and every later poll after `slow_down` or HTTP 429.
    static let slowDownIncrement: TimeInterval = 5

    /// What the poll loop does after an attempt failed.
    enum PollStep: Equatable {
        case retry(interval: TimeInterval)
        case stop
    }

    /// Pending approval, `slow_down` and temporary failures (network, 5xx, 429, a non-JSON body) poll
    /// again until the code expires; anything else (`access_denied`, `expired_token`, another OAuth
    /// error) is final.
    static func pollStep(after error: any Error, interval: TimeInterval) -> PollStep {
        switch error {
        case AuthError.slowDown: .retry(interval: interval + slowDownIncrement)
        case AuthError.authorizationPending, AuthError.temporarilyUnavailable, is URLError:
            .retry(interval: interval)
        default: .stop
        }
    }

    // MARK: - Device Code request

    struct DeviceCodeResponse {
        let deviceCode: String
        let userCode: String
        let verificationURL: String
        let expiresIn: Int
        let interval: Int
    }

    func requestDeviceCode(creds: YouTubeClientCredentials) async throws -> DeviceCodeResponse {
        var req = URLRequest(url: Self.deviceCodeURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formEncode([
            "client_id": creds.clientId,
            "client_secret": creds.clientSecret,
            "scope": scope,
        ])

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AuthError.deviceCodeRequestFailed
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let deviceCode = json["device_code"] as? String,
            let userCode = json["user_code"] as? String,
            let verURL = json["verification_url"] as? String,
            let expiresIn = json["expires_in"] as? Int
        else { throw AuthError.deviceCodeRequestFailed }

        return DeviceCodeResponse(
            deviceCode: deviceCode,
            userCode: userCode,
            verificationURL: verURL,
            expiresIn: expiresIn,
            interval: json["interval"] as? Int ?? Int(Self.minimumPollInterval)
        )
    }

    // MARK: - Polling

    func pollForToken(
        deviceCode: String,
        interval initialInterval: TimeInterval,
        expiresAt: Date,
        creds: YouTubeClientCredentials,
        pollImmediately: Bool = false
    ) async {
        var interval = initialInterval
        authLog.notice("Starting poll loop (interval \(Int(interval))s, immediate=\(pollImmediately))")
        var skipInitialSleep = pollImmediately
        while !Task.isCancelled {
            if skipInitialSleep {
                skipInitialSleep = false
            } else {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            guard Date() < expiresAt else {
                finishPolling(with: AuthError.deviceCodeExpired)
                return
            }

            do {
                try await exchangeDeviceCode(deviceCode: deviceCode, creds: creds)
                authLog.notice("✅ Token exchanged — fetching user info")
                try await fetchUserInfo()
                authLog.notice("✅ Signed in")
                // Fetch YouTube.com SAPISID cookie for WEB_CREATOR SAPISIDHASH auth.
                // Best-effort: runs in background, failure doesn't block sign-in.
                Task { await self.fetchYouTubeWebCookies() }
                pendingActivation = nil
                pollTask = nil
                return
            } catch AuthError.sessionChanged {
                // Signed out while the exchange was in flight: sign-out already ended this attempt.
                return
            } catch {
                switch Self.pollStep(after: error, interval: interval) {
                case .retry(let next):
                    if next != interval {
                        authLog.notice("slow_down — polling every \(Int(next))s from now on")
                        interval = next
                        currentInterval = next
                    } else {
                        authLog.debug("Polling again: \(ViewModelLogger.errorSummary(error))")
                    }
                case .stop:
                    authLog.error("❌ Poll error: \(String(describing: error))")
                    if isSignedIn { return }
                    finishPolling(with: error)
                    return
                }
            }
        }
        authLog.notice("Poll loop cancelled")
    }

    private func finishPolling(with error: any Error) {
        self.error = error
        pendingActivation = nil
        pollTask = nil
    }

    func exchangeDeviceCode(deviceCode: String, creds: YouTubeClientCredentials) async throws {
        let generation = sessionGeneration
        var req = URLRequest(url: Self.tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formEncode([
            "code": deviceCode,
            "client_id": creds.clientId,
            "client_secret": creds.clientSecret,
            "grant_type": "http://oauth.net/grant_type/device/1.0",
        ])

        let (data, response) = try await send(req, session: generation)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0

        // Rate limiting without an OAuth body is `slow_down`; a server error or an HTML error page
        // is temporary — keep polling until the code expires.
        if statusCode == 429 { throw AuthError.slowDown }
        if (500..<600).contains(statusCode) { throw AuthError.temporarilyUnavailable }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AuthError.temporarilyUnavailable
        }

        // RFC 8628 §3.5 error codes
        if let oauthError = json["error"] as? String {
            switch oauthError {
            case "authorization_pending": throw AuthError.authorizationPending
            case "slow_down": throw AuthError.slowDown
            case "access_denied": throw AuthError.cancelled
            case "expired_token": throw AuthError.deviceCodeExpired
            default: throw AuthError.tokenExchangeFailed
            }
        }

        guard (200..<300).contains(statusCode) else { throw AuthError.tokenExchangeFailed }

        accessToken = json["access_token"] as? String
        if let r = json["refresh_token"] as? String { refreshToken = r }
        if let exp = json["expires_in"] as? TimeInterval {
            tokenExpiry = Date().addingTimeInterval(exp - 60)
        }
        isSignedIn = accessToken != nil
        sessionGeneration += 1
        saveToKeychain()
        scheduleProactiveRefresh()
    }
}
