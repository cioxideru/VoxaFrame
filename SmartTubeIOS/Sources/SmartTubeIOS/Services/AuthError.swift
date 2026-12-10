import Foundation

// MARK: - AuthError

public enum AuthError: LocalizedError {
    case cancelled
    case missingCode
    case tokenExchangeFailed
    case notSignedIn
    case configurationError
    case deviceCodeRequestFailed
    case authorizationPending
    case slowDown
    case deviceCodeExpired
    /// The device-code token endpoint failed in a way worth polling again (5xx, a non-JSON body).
    case temporarilyUnavailable
    /// The account session changed (sign-out, a new sign-in, a channel switch) while a request was in flight.
    case sessionChanged

    public var errorDescription: String? {
        switch self {
        case .cancelled: return "Sign-in was cancelled"
        case .missingCode: return "OAuth code was missing from callback"
        case .tokenExchangeFailed: return "Failed to exchange code for tokens"
        case .notSignedIn: return "You are not signed in"
        case .configurationError: return "OAuth credentials could not be obtained"
        case .deviceCodeRequestFailed: return "Could not start sign-in. Check your internet connection."
        case .authorizationPending: return "Waiting for authorisation…"
        case .slowDown: return "Too many requests — slowing down"
        case .deviceCodeExpired: return "The sign-in code expired. Please try again."
        case .temporarilyUnavailable: return "Google sign-in is temporarily unavailable"
        case .sessionChanged: return "The account changed while the request was in flight"
        }
    }
}
