import Foundation

/// Antigravity surfaces three user-facing failures. Every per-strategy error (LS not running, a decode
/// miss) is swallowed and the next strategy is tried; only when all strategies are exhausted does one of
/// these reach the UI.
enum AntigravityError: Error, LocalizedError, Equatable {
    /// No usable credentials anywhere (no LS running, no keychain token, nothing cached).
    case notSignedIn
    /// The Keychain credential may exist, but macOS would not let OpenUsage read it.
    case credentialStoreUnreadable
    /// The Keychain item was present but did not contain usable Antigravity credential data.
    case invalidCredentialData
    /// A token was found but rejected (401/403) and a refresh couldn't recover it.
    case authExpired
    /// An account-scoped Google login expired or was revoked and requires browser sign-in again.
    case accountAuthExpired
    /// Credentials exist and look valid, but every endpoint was unreachable (network / server outage).
    /// Distinct from `notSignedIn` so a signed-in user isn't told to start Antigravity during an outage.
    case unavailable

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return tr("Start Antigravity or run `agy` and try again.")
        case .credentialStoreUnreadable:
            return tr("Couldn't read Antigravity credentials from Keychain. Unlock Keychain or sign in to Antigravity again.")
        case .invalidCredentialData:
            return tr("Antigravity credentials are invalid. Open Antigravity or run `agy` to sign in again.")
        case .authExpired:
            return tr("Antigravity sign-in expired. Open Antigravity or run `agy` to refresh.")
        case .accountAuthExpired:
            return tr("Google sign-in expired for this Antigravity account. Sign in again to refresh.")
        case .unavailable:
            return tr("Antigravity usage is temporarily unavailable. Try again shortly.")
        }
    }
}
