import CryptoKit
import Foundation

struct AntigravityAccountIdentity: Codable, Equatable, Hashable, Sendable {
    var googleID: String
    var email: String

    var normalized: AntigravityAccountIdentity {
        AntigravityAccountIdentity(
            googleID: googleID.trimmingCharacters(in: .whitespacesAndNewlines),
            email: email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        )
    }
}

struct AntigravitySavedCredential: Codable, Equatable, Sendable {
    var googleID: String
    var email: String
    var refreshToken: String
    var accessToken: String?
    var expiresAtMs: Double?
    var updatedAtMs: Double
}

/// TokenPlan-owned Antigravity multi-account vault (`0600` via `LocalTextFileAccessor`).
/// Never writes to Antigravity's own `(service: "gemini", account: "antigravity")` Keychain slot.
struct AntigravitySavedAccountsStore: Sendable {
    static let defaultAccountsPath = "~/Library/Application Support/TokenPlan/antigravity/accounts.json"
    static let defaultKeychainIdentityPath = "~/Library/Application Support/TokenPlan/antigravity/keychain_identity.json"
    static let refreshBuffer: TimeInterval = 60

    var accountsPath: String
    var keychainIdentityPath: String
    var files: TextFileAccessing
    var now: @Sendable () -> Date

    init(
        accountsPath: String = Self.defaultAccountsPath,
        keychainIdentityPath: String = Self.defaultKeychainIdentityPath,
        files: TextFileAccessing = LocalTextFileAccessor(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.accountsPath = accountsPath
        self.keychainIdentityPath = keychainIdentityPath
        self.files = files
        self.now = now
    }

    func loadAccounts() -> [AntigravitySavedCredential] {
        do {
            guard let text = try files.readTextIfPresent(accountsPath) else { return [] }
            guard text.utf8.count <= 512 * 1024 else {
                AppLog.warn(LogTag.auth("antigravity"), "saved-accounts file exceeds size limit; ignoring")
                return []
            }
            let decoded = try JSONDecoder().decode([AntigravitySavedCredential].self, from: Data(text.utf8))
            return decoded.filter {
                !$0.googleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !$0.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        } catch {
            AppLog.warn(LogTag.auth("antigravity"), "saved-accounts read failed: \(error.localizedDescription)")
            return []
        }
    }

    func loadAccount(googleID: String) -> AntigravitySavedCredential? {
        loadAccounts().first { $0.googleID == googleID }
    }

    func usableAccessToken(for credential: AntigravitySavedCredential) -> String? {
        guard let token = credential.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              let expiresAtMs = credential.expiresAtMs,
              expiresAtMs > (now().timeIntervalSince1970 + Self.refreshBuffer) * 1000
        else { return nil }
        return token
    }

    func upsertAccount(
        identity: AntigravityAccountIdentity,
        refreshToken: String,
        accessToken: String?,
        expiresAtMs: Double?
    ) throws {
        let normalized = identity.normalized
        let trimmedRefresh = refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.googleID.isEmpty, !trimmedRefresh.isEmpty else {
            throw AntigravityError.invalidCredentialData
        }
        var current = loadAccounts()
        let entry = AntigravitySavedCredential(
            googleID: normalized.googleID,
            email: normalized.email,
            refreshToken: trimmedRefresh,
            accessToken: accessToken?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            expiresAtMs: expiresAtMs,
            updatedAtMs: now().timeIntervalSince1970 * 1000
        )
        if let index = current.firstIndex(where: { $0.googleID == normalized.googleID }) {
            current[index] = entry
        } else {
            current.append(entry)
        }
        try writeAccounts(current)
    }

    func updateCachedAccessToken(
        googleID: String,
        accessToken: String,
        expiresIn: Double,
        rotatedRefreshToken: String? = nil
    ) {
        var current = loadAccounts()
        guard let index = current.firstIndex(where: { $0.googleID == googleID }) else { return }
        current[index].accessToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        current[index].expiresAtMs = (now().timeIntervalSince1970 + expiresIn) * 1000
        if let rotated = rotatedRefreshToken?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            current[index].refreshToken = rotated
        }
        current[index].updatedAtMs = now().timeIntervalSince1970 * 1000
        do {
            try writeAccounts(current)
        } catch {
            AppLog.warn(LogTag.auth("antigravity"), "failed to cache saved-account access token: \(error.localizedDescription)")
        }
    }

    func removeAccount(googleID: String) {
        let current = loadAccounts()
        let remaining = current.filter { $0.googleID != googleID }
        guard remaining.count != current.count else { return }
        do {
            if remaining.isEmpty {
                try files.remove(accountsPath)
            } else {
                try writeAccounts(remaining)
            }
        } catch {
            AppLog.warn(LogTag.auth("antigravity"), "failed to remove saved Antigravity account: \(error.localizedDescription)")
        }
    }

    private func writeAccounts(_ accounts: [AntigravitySavedCredential]) throws {
        let data = try JSONEncoder().encode(accounts)
        try files.writeText(accountsPath, String(decoding: data, as: UTF8.self))
    }

    // MARK: - Keychain login identity cache (non-secret)

    private struct CachedKeychainIdentity: Codable {
        var credentialFingerprint: Data
        var googleID: String
        var email: String
    }

    func loadCachedKeychainIdentity(matching token: AntigravityKeychainToken) -> AntigravityAccountIdentity? {
        guard let fingerprint = Self.fingerprint(for: token) else { return nil }
        if let matchingSaved = loadAccounts().first(where: {
            Self.fingerprint(raw: $0.refreshToken) == fingerprint
        }) {
            return AntigravityAccountIdentity(googleID: matchingSaved.googleID, email: matchingSaved.email)
        }
        guard let text = try? files.readTextIfPresent(keychainIdentityPath),
              let cached = try? JSONDecoder().decode(CachedKeychainIdentity.self, from: Data(text.utf8)),
              cached.credentialFingerprint == fingerprint,
              !cached.googleID.isEmpty
        else { return nil }
        return AntigravityAccountIdentity(googleID: cached.googleID, email: cached.email)
    }

    func cacheKeychainIdentity(_ identity: AntigravityAccountIdentity, matching token: AntigravityKeychainToken) {
        guard let fingerprint = Self.fingerprint(for: token) else { return }
        let normalized = identity.normalized
        guard !normalized.googleID.isEmpty else { return }
        let cached = CachedKeychainIdentity(
            credentialFingerprint: fingerprint,
            googleID: normalized.googleID,
            email: normalized.email
        )
        if let data = try? JSONEncoder().encode(cached) {
            try? files.writeText(keychainIdentityPath, String(decoding: data, as: UTF8.self))
        }
    }

    static func fingerprint(for token: AntigravityKeychainToken) -> Data? {
        fingerprint(raw: token.refreshToken ?? token.accessToken)
    }

    static func fingerprint(raw: String?) -> Data? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else { return nil }
        return Data(SHA256.hash(data: Data(trimmed.utf8)))
    }

    /// When a user explicitly signs in via OAuth to a Google account they previously removed, clear
    /// its tombstone so `ProviderAccountsStore.reconcile` restores the card instead of ignoring it.
    @MainActor
    static func clearTombstoneIfPresent(googleID: String, defaults: UserDefaults) {
        guard let data = defaults.data(forKey: ProviderAccountsStore.storageKey),
              var records = try? JSONDecoder().decode([ProviderAccountRecord].self, from: data)
        else { return }
        var changed = false
        for index in records.indices where records[index].family == "antigravity"
            && records[index].identityKey == googleID
            && records[index].removedTombstone
        {
            records[index].removedTombstone = false
            changed = true
        }
        if changed, let encoded = try? JSONEncoder().encode(records) {
            defaults.set(encoded, forKey: ProviderAccountsStore.storageKey)
        }
    }
}
