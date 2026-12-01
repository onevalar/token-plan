import XCTest
@testable import OpenUsage

@MainActor
final class AntigravityMultiAccountTests: XCTestCase {

    private func makeScratchDefaults() -> UserDefaults {
        let suite = "com.onevalar.tokenplan.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testSavedAccountsStorePersistsUpdatesAndRemovesAccounts() throws {
        let files = FakeFiles()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = AntigravitySavedAccountsStore(
            accountsPath: "/tmp/ag/accounts.json",
            keychainIdentityPath: "/tmp/ag/kc.json",
            files: files,
            now: { now }
        )

        let alice = AntigravityAccountIdentity(googleID: "111", email: "Alice@Example.com")
        let bob = AntigravityAccountIdentity(googleID: "222", email: "bob@example.com")
        try store.upsertAccount(identity: alice, refreshToken: "refresh-alice", accessToken: "access-alice", expiresAtMs: (now.timeIntervalSince1970 + 3600) * 1000)
        try store.upsertAccount(identity: bob, refreshToken: "refresh-bob", accessToken: nil, expiresAtMs: nil)

        let loaded = store.loadAccounts()
        XCTAssertEqual(loaded.map(\.googleID), ["111", "222"])
        XCTAssertEqual(loaded.map(\.email), ["alice@example.com", "bob@example.com"])
        XCTAssertEqual(store.usableAccessToken(for: loaded[0]), "access-alice")
        XCTAssertNil(store.usableAccessToken(for: loaded[1]))

        store.updateCachedAccessToken(googleID: "222", accessToken: "fresh-bob", expiresIn: 1800)
        let refreshedBob = try XCTUnwrap(store.loadAccount(googleID: "222"))
        XCTAssertEqual(store.usableAccessToken(for: refreshedBob), "fresh-bob")

        store.removeAccount(googleID: "111")
        XCTAssertEqual(store.loadAccounts().map(\.googleID), ["222"])
        store.removeAccount(googleID: "222")
        XCTAssertTrue(store.loadAccounts().isEmpty)
        XCTAssertFalse(files.exists("/tmp/ag/accounts.json"))
    }

    func testAssemblyPreservesBareAntigravityIDForPrimaryAndMintsDerivedIDForSecondAccount() async throws {
        let defaults = makeScratchDefaults()
        let files = FakeFiles()
        let keychain = FakeKeychain(#"{"token":{"access_token":"kc-access","refresh_token":"kc-refresh"}}"#)
        let savedStore = AntigravitySavedAccountsStore(
            accountsPath: "/tmp/ag/accounts.json",
            keychainIdentityPath: "/tmp/ag/kc.json",
            files: files
        )
        let kcToken = try XCTUnwrap(try AntigravityAuthStore(keychain: keychain, files: files).loadKeychainToken())
        let alice = AntigravityAccountIdentity(googleID: "google-alice", email: "alice@gmail.com")
        let bob = AntigravityAccountIdentity(googleID: "google-bob", email: "bob@gmail.com")
        savedStore.cacheKeychainIdentity(alice, matching: kcToken)
        try savedStore.upsertAccount(identity: alice, refreshToken: "kc-refresh", accessToken: "kc-access", expiresAtMs: nil)
        try savedStore.upsertAccount(identity: bob, refreshToken: "bob-refresh", accessToken: "bob-access", expiresAtMs: nil)

        let accountsStore = ProviderAccountsStore(defaults: defaults)
        let observer = DefaultAccountObserver(files: files, keychain: keychain)
        let cards = await ProviderAccountAssembly.makeAntigravityCards(
            observer: observer,
            accountsStore: accountsStore,
            savedStore: savedStore
        )

        XCTAssertEqual(cards.count, 2)
        XCTAssertEqual(cards[0].id, "antigravity")
        XCTAssertEqual(cards[0].identity.email, "alice@gmail.com")
        XCTAssertEqual(cards[1].id, ProviderAccountID.make(family: "antigravity", identityKey: "google-bob"))
        XCTAssertEqual(cards[1].identity.email, "bob@gmail.com")

        // Switching the IDE Keychain login to Bob keeps both cards in place and keeps Alice readable.
        let switchedKeychain = FakeKeychain(#"{"token":{"access_token":"bob-kc-access","refresh_token":"bob-refresh"}}"#)
        let cardsAfterSwitch = await ProviderAccountAssembly.makeAntigravityCards(
            observer: DefaultAccountObserver(files: files, keychain: switchedKeychain),
            accountsStore: accountsStore,
            savedStore: savedStore
        )
        XCTAssertEqual(cardsAfterSwitch.map(\.id), cards.map(\.id))
        XCTAssertEqual(cardsAfterSwitch.map(\.identity.email), ["alice@gmail.com", "bob@gmail.com"])
    }

    func testScopedAntigravityProvidersFetchIndependentQuotasWithoutCrossBleed() async throws {
        let files = FakeFiles()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let savedStore = AntigravitySavedAccountsStore(
            accountsPath: "/tmp/ag/accounts.json",
            keychainIdentityPath: "/tmp/ag/kc.json",
            files: files,
            now: { now }
        )
        let alice = AntigravityAccountIdentity(googleID: "google-alice", email: "alice@gmail.com")
        let bob = AntigravityAccountIdentity(googleID: "google-bob", email: "bob@gmail.com")
        try savedStore.upsertAccount(identity: alice, refreshToken: "refresh-alice", accessToken: "token-alice", expiresAtMs: (now.timeIntervalSince1970 + 3600) * 1000)
        try savedStore.upsertAccount(identity: bob, refreshToken: "refresh-bob", accessToken: "token-bob", expiresAtMs: (now.timeIntervalSince1970 + 3600) * 1000)

        let router = RoutingHTTPClient { request in
            let auth = request.headers["Authorization"] ?? ""
            if request.url.absoluteString.contains("loadCodeAssist") {
                let tier = auth == "Bearer token-alice" ? "Google AI Pro" : "Google AI Ultra"
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"paidTier":{"name":"\#(tier)"},"cloudaicompanionProject":"proj"}"#.utf8))
            }
            if request.url.absoluteString.contains("retrieveUserQuotaSummary") {
                let remaining = auth == "Bearer token-alice" ? "0.2" : "0.9"
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":\#(remaining)}]}]}"#.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let client = AntigravityUsageClient(lsHTTP: router, http: router)
        let emptyKeychain = FakeKeychain(nil)
        let emptyScanner = AntigravityDbUsageScanner(conversationsDirectories: { [] })

        let aliceProvider = AntigravityProvider(
            provider: AntigravityProvider.makeProvider(id: "antigravity", accountLabel: alice.email),
            expectedIdentity: alice,
            authStore: AntigravityAuthStore(keychain: emptyKeychain, files: files, now: { now }),
            savedAccountsStore: savedStore,
            usageClient: client,
            dbUsageScanner: emptyScanner,
            now: { now },
            pricing: { antigravityPricing }
        )
        let bobID = ProviderAccountID.make(family: "antigravity", identityKey: bob.googleID)
        let bobProvider = AntigravityProvider(
            provider: AntigravityProvider.makeProvider(id: bobID, accountLabel: bob.email),
            expectedIdentity: bob,
            authStore: AntigravityAuthStore(keychain: emptyKeychain, files: files, now: { now }),
            savedAccountsStore: savedStore,
            usageClient: client,
            dbUsageScanner: emptyScanner,
            now: { now },
            pricing: { antigravityPricing }
        )

        XCTAssertTrue(bobProvider.widgetDescriptors.contains(where: { $0.id == "\(bobID).geminiPro" }))

        let aliceSnap = await aliceProvider.refresh()
        let bobSnap = await bobProvider.refresh()

        XCTAssertEqual(aliceSnap.accountEmail, "alice@gmail.com")
        XCTAssertEqual(aliceSnap.plan, "Pro")
        if case .progress(_, let used, _, _, _, _, _)? = aliceSnap.line(label: "Session") {
            XCTAssertEqual(used, 80)
        } else { XCTFail("Missing Alice Session line") }

        XCTAssertEqual(bobSnap.accountEmail, "bob@gmail.com")
        XCTAssertEqual(bobSnap.plan, "Ultra")
        if case .progress(_, let used, _, _, _, _, _)? = bobSnap.line(label: "Session") {
            XCTAssertEqual(used, 10)
        } else { XCTFail("Missing Bob Session line") }
    }

    func testOAuthAuthorizationURLUsesLoopbackPKCEAndAccountChooser() {
        let url = AntigravityOAuthCoordinator.buildAuthorizationURL(
            redirectURI: "http://127.0.0.1:54321/auth/callback",
            state: "state123",
            codeChallenge: "challengeXYZ"
        )
        let components = URLComponents(string: url)
        XCTAssertEqual(components?.scheme, "https")
        XCTAssertEqual(components?.host, "accounts.google.com")
        XCTAssertEqual(components?.path, "/o/oauth2/v2/auth")
        let query = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["redirect_uri"], "http://127.0.0.1:54321/auth/callback")
        XCTAssertEqual(query["access_type"], "offline")
        XCTAssertEqual(query["prompt"], "select_account consent")
        XCTAssertEqual(query["code_challenge"], "challengeXYZ")
        XCTAssertEqual(query["code_challenge_method"], "S256")
        XCTAssertTrue((query["scope"] ?? "").contains("userinfo.email"))
    }

    func testPersistingSecondGoogleAccountPreservesExistingPrimaryCardAndCreatesSecondCard() async throws {
        let defaults = makeScratchDefaults()
        let files = FakeFiles()
        let savedStore = AntigravitySavedAccountsStore(
            accountsPath: "/tmp/ag/accounts.json",
            keychainIdentityPath: "/tmp/ag/kc.json",
            files: files
        )
        let alice = AntigravityAccountIdentity(googleID: "google-alice", email: "alice@gmail.com")
        let bob = AntigravityAccountIdentity(googleID: "google-bob", email: "bob@gmail.com")
        let coordinator = AntigravityOAuthCoordinator(
            usageClient: AntigravityUsageClient(lsHTTP: FakeHTTPClient(response: HTTPResponse(statusCode: 404, headers: [:], body: Data())), http: FakeHTTPClient(response: HTTPResponse(statusCode: 404, headers: [:], body: Data()))),
            authStore: AntigravityAuthStore(keychain: FakeKeychain(nil), files: files),
            savedStore: savedStore
        )

        let firstID = try await coordinator.persistAuthorizedAccount(
            identity: alice,
            accessToken: "access-alice",
            refreshToken: "refresh-alice",
            expiresIn: 3600,
            label: "Primary",
            defaults: defaults
        )
        let secondID = try await coordinator.persistAuthorizedAccount(
            identity: bob,
            accessToken: "access-bob",
            refreshToken: "refresh-bob",
            expiresIn: 3600,
            label: "Backup",
            defaults: defaults
        )

        XCTAssertEqual(firstID, "antigravity")
        XCTAssertEqual(secondID, ProviderAccountID.make(family: "antigravity", identityKey: "google-bob"))
        XCTAssertEqual(savedStore.loadAccounts().map(\.email), ["alice@gmail.com", "bob@gmail.com"])
        let enablement = ProviderEnablementStore(defaults: defaults)
        XCTAssertTrue(enablement.isEnabled(firstID))
        XCTAssertTrue(enablement.isEnabled(secondID))
    }
}
