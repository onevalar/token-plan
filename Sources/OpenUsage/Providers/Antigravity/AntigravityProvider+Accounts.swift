import Foundation

extension AntigravityProvider {
    /// Refreshes a card bound to a specific Google account identity. Never consults the local
    /// language server (whose RPC carries no verified account identity), so two accounts can never
    /// bleed into each other. Prefers a matching live Keychain credential when available, falling
    /// back to TokenPlan's per-account vault credential.
    func probeScopedAccount(_ identity: AntigravityAccountIdentity) async throws -> StrategyResult {
        let authStore = self.authStore
        let savedStore = self.savedAccountsStore
        let keychainToken = try? await loadOffMainActor { try authStore.loadKeychainToken() }

        if let keychainToken,
           let cachedIdentity = await loadOffMainActor({ savedStore.loadCachedKeychainIdentity(matching: keychainToken) }),
           cachedIdentity.googleID == identity.googleID
        {
            if let result = try? await probeVerifiedKeychainToken(keychainToken, identity: identity) {
                return result
            }
        }

        guard let saved = await loadOffMainActor({ savedStore.loadAccount(googleID: identity.googleID) }) else {
            throw AntigravityError.accountAuthExpired
        }

        var sawAuthFailure = false
        let usableAccess = savedStore.usableAccessToken(for: saved)
        if let access = usableAccess {
            switch await fetchCloudCode(token: access) {
            case .success(var result):
                result.accountEmail = identity.email
                return result
            case .authFailed:
                sawAuthFailure = true
            case .unavailable:
                throw AntigravityError.unavailable
            }
        }

        if sawAuthFailure || usableAccess == nil {
            switch await usageClient.refreshGoogleToken(saved.refreshToken) {
            case .refreshed(let accessToken, let expiresIn):
                await loadOffMainActor {
                    savedStore.updateCachedAccessToken(
                        googleID: identity.googleID,
                        accessToken: accessToken,
                        expiresIn: expiresIn
                    )
                }
                switch await fetchCloudCode(token: accessToken) {
                case .success(var result):
                    result.accountEmail = identity.email
                    return result
                case .authFailed:
                    throw AntigravityError.accountAuthExpired
                case .unavailable:
                    throw AntigravityError.unavailable
                }
            case .authFailed:
                throw AntigravityError.accountAuthExpired
            case .unavailable:
                throw AntigravityError.unavailable
            }
        }
        throw AntigravityError.unavailable
    }

    private func probeVerifiedKeychainToken(
        _ keychainToken: AntigravityKeychainToken,
        identity: AntigravityAccountIdentity
    ) async throws -> StrategyResult {
        let authStore = self.authStore
        let savedStore = self.savedAccountsStore
        let nowDate = self.now()
        var tokens: [String] = []
        if let access = keychainToken.accessToken, authStore.isUsable(expiry: keychainToken.expiry) {
            tokens.append(access)
        }
        if let cached = await loadOffMainActor({ authStore.loadCachedToken(matching: keychainToken) }),
           !tokens.contains(cached) {
            tokens.append(cached)
        }
        for token in tokens {
            if case .success(var result) = await fetchCloudCode(token: token) {
                if let refresh = keychainToken.refreshToken?.nilIfEmpty {
                    let expiryMs = keychainToken.expiry.map { $0.timeIntervalSince1970 * 1000 }
                    await loadOffMainActor {
                        try? savedStore.upsertAccount(identity: identity, refreshToken: refresh, accessToken: token, expiresAtMs: expiryMs)
                    }
                }
                result.accountEmail = identity.email
                return result
            }
        }
        guard let refreshToken = keychainToken.refreshToken?.nilIfEmpty,
              case .refreshed(let accessToken, let expiresIn) = await usageClient.refreshGoogleToken(refreshToken)
        else {
            throw AntigravityError.accountAuthExpired
        }
        await loadOffMainActor {
            authStore.cacheToken(accessToken, expiresIn: expiresIn, sourceRefreshToken: refreshToken)
            try? savedStore.upsertAccount(
                identity: identity,
                refreshToken: refreshToken,
                accessToken: accessToken,
                expiresAtMs: (nowDate.timeIntervalSince1970 + expiresIn) * 1000
            )
        }
        if case .success(var result) = await fetchCloudCode(token: accessToken) {
            result.accountEmail = identity.email
            return result
        }
        throw AntigravityError.unavailable
    }
}
