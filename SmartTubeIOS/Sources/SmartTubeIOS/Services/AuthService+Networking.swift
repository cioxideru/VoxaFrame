import Foundation

extension AuthService {

    // MARK: - Retry

    /// Retries `operation` up to `maxAttempts` times on transient URLErrors,
    /// using exponential backoff. Permanent OAuth and parsing errors are thrown
    /// immediately without retrying. Task cancellation propagates immediately.
    @discardableResult
    func retryWithBackoff<T>(
        maxAttempts: Int = 3,
        initialDelay: TimeInterval = 1.0,
        maxDelay: TimeInterval = 10.0,
        _ operation: () async throws -> T
    ) async throws -> T {
        let transientCodes: [URLError.Code] = [
            .timedOut, .networkConnectionLost, .notConnectedToInternet,
            .cannotConnectToHost, .cannotFindHost, .secureConnectionFailed,
        ]
        var delay = initialDelay
        var lastError: (any Error)?
        for attempt in 1...maxAttempts {
            do {
                return try await operation()
            } catch let urlError as URLError
                where transientCodes.contains(urlError.code) && attempt < maxAttempts
            {
                authLog.notice(
                    "retryWithBackoff: attempt \(attempt)/\(maxAttempts) failed (\(urlError.code.rawValue)), retrying in \(Int(delay))s"
                )
                lastError = urlError
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                delay = min(delay * 2, maxDelay)
            } catch {
                throw error
            }
        }
        throw lastError ?? URLError(.timedOut)
    }

    // MARK: - Session guard

    /// True while the session read as `generation` is still the current one. Every write of tokens,
    /// account data or cookies that follows a network wait checks this first, so a reply that
    /// arrives after a sign-out, a new sign-in or a channel switch cannot restore or overwrite it.
    func isCurrentSession(_ generation: Int) -> Bool {
        guard generation == sessionGeneration else {
            authLog.notice("Dropping a reply from an earlier session (\(generation) → \(self.sessionGeneration))")
            return false
        }
        return true
    }

    /// Sends `request` and throws `AuthError.sessionChanged` when the session changed meanwhile.
    func send(_ request: URLRequest, session generation: Int) async throws -> (Data, URLResponse) {
        let result = try await sendRequest(request)
        guard isCurrentSession(generation) else { throw AuthError.sessionChanged }
        return result
    }

    // MARK: - Helpers

    func formEncode(_ params: [String: String]) -> Data? {
        params.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? v
            return "\(ek)=\(ev)"
        }
        .joined(separator: "&")
        .data(using: .utf8)
    }
}
