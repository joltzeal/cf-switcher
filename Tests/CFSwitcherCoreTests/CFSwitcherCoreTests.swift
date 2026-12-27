@testable import CFSwitcherCore
import Foundation
import Testing

struct MockCloudflareAPI: CloudflareIdentityResolving {
    var cfByToken: [String: ResolvedCFIdentity] = [:]
    var onResolve: (@Sendable () -> Void)?

    func resolveCFIdentity(bearerToken: String) async -> ResolvedCFIdentity {
        onResolve?()
        return cfByToken[bearerToken] ?? ResolvedCFIdentity()
    }

    func resolveCloudflaredIdentity(
        parsedCert: ParsedCloudflaredCert,
        knownAccounts: [CloudflareAccountRef]
    ) async -> ResolvedCloudflaredIdentity {
        let crossMatchedName = parsedCert.accountID.flatMap { id in
            knownAccounts.first(where: { $0.id == id })?.name
        }
        return ResolvedCloudflaredIdentity(accountName: crossMatchedName, zoneName: nil)
    }
}

@Suite("CFSwitcherCore Tests")
struct CFSwitcherCoreTests {
    private func makeSandbox() throws -> (URL, EnvironmentPaths, SecureStorage) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cfswitcher-tests-\(UUID().uuidString)", isDirectory: true)
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        let paths = EnvironmentPaths(homeDirectory: fakeHome, xdgConfigHome: nil)
        let storage = SecureStorage(paths: paths)
        return (root, paths, storage)
    }

    private func makeSampleCFJSON(oauthToken: String, refreshToken: String) -> String {
        """
        {
          "oauth_token": "\(oauthToken)",
          "expiration_time": "2026-12-02T12:00:00.000Z",
          "refresh_token": "\(refreshToken)",
          "scopes": ["account:read", "user:read"]
        }
        """
    }

    private func makeSampleCertPEM(accountID: String, zoneID: String, apiToken: String) throws -> String {
        let payload: [String: String] = [
            "accountID": accountID,
            "zoneID": zoneID,
            "apiToken": apiToken
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let base64 = jsonData.base64EncodedString()
        return """
        -----BEGIN CERTIFICATE-----
        MIIBszCCAVmgAwIBAgIUFAKECERTDATA==
        -----END CERTIFICATE-----
        -----BEGIN ARGO TUNNEL TOKEN-----
        \(base64)
        -----END ARGO TUNNEL TOKEN-----
        """
    }

    @Test("Parses cf default.json and Cloudflared cert.pem")
    func testCredentialParsers() throws {
        let cfJSON = makeSampleCFJSON(oauthToken: "cf_oauth_123", refreshToken: "cf_refresh_abc")
        let parsedCF = CredentialParser.parseCFJSON(cfJSON)
        #expect(parsedCF.isValid)
        #expect(parsedCF.oauthToken == "cf_oauth_123")
        #expect(parsedCF.refreshToken == "cf_refresh_abc")

        let pem = try makeSampleCertPEM(
            accountID: "acc_9988776655",
            zoneID: "zone_1122334455",
            apiToken: "tok_secret_xyz"
        )
        let parsedCert = CredentialParser.parseCloudflaredCert(pem)
        #expect(parsedCert.isValid)
        #expect(parsedCert.accountID == "acc_9988776655")
        #expect(parsedCert.zoneID == "zone_1122334455")
        #expect(!CredentialParser.parseCloudflaredCert("-----BEGIN CERTIFICATE-----").isValid)
        #expect(!CredentialParser.parseCloudflaredCert(pem + "\n" + pem).isValid)
    }

    @Test("Enforces 0700 directory and 0600 file permissions")
    func testSecureFilePermissions() throws {
        let (root, paths, storage) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }

        let id = UUID()
        try storage.saveCredential(makeSampleCFJSON(oauthToken: "tok_1", refreshToken: "ref_1"), for: id, tool: .cf)

        let rootAttrs = try FileManager.default.attributesOfItem(atPath: paths.storageRootURL.path)
        let rootPerms = (rootAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect((rootPerms & 0o777) == 0o700)

        let fileAttrs = try FileManager.default.attributesOfItem(
            atPath: paths.storedCredentialURL(for: id, tool: .cf).path
        )
        let filePerms = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect((filePerms & 0o777) == 0o600)
    }

    @Test("Symlink switching writes cf OAuth rotations directly into account storage and purges temporary account cache")
    func testCFSymlinkWriteThroughAndSwitch() async throws {
        let (root, paths, storage) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }

        let mockAPI = MockCloudflareAPI(
            cfByToken: [
                "tok_a_v1": ResolvedCFIdentity(
                    email: "a@example.com",
                    accounts: [CloudflareAccountRef(id: "acc_a", name: "Account A")]
                ),
                "tok_b_v1": ResolvedCFIdentity(
                    email: "b@example.com",
                    accounts: [CloudflareAccountRef(id: "acc_b", name: "Account B")]
                )
            ]
        )

        let coordinator = AccountSwitchCoordinator(storage: storage, apiClient: mockAPI)

        try storage.writeSecureString(
            makeSampleCFJSON(oauthToken: "tok_a_v1", refreshToken: "ref_a_v1"),
            to: paths.cfDefaultAuthURL
        )
        try storage.writeSecureString("{\"account_id\":\"stale\"}", to: paths.cfTemporaryAccountURL)

        var state = try storage.loadState()
        let (s1, accA) = try await coordinator.importLiveCredential(for: .cf, in: state)
        state = s1

        let liveURL = paths.cfDefaultAuthURL
        #expect(storage.symlinkTargetURL(at: liveURL) == paths.storedCredentialURL(for: accA.id, tool: .cf).standardizedFileURL)
        #expect(!FileManager.default.fileExists(atPath: paths.cfTemporaryAccountURL.path))

        let (s2, accB) = try await coordinator.addAccountFromContent(
            tool: .cf,
            content: makeSampleCFJSON(oauthToken: "tok_b_v1", refreshToken: "ref_b_v1"),
            markActive: false,
            writeToLiveDisk: false,
            in: state
        )
        state = s2

        // Simulate `cf` CLI's `fs.writeFileSync` writing rotated single-use refresh_token through the symlink
        let rotatedPayload = makeSampleCFJSON(oauthToken: "tok_a_v99", refreshToken: "ref_a_v99_single_use")
        let handle = try FileHandle(forWritingTo: liveURL)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(rotatedPayload.utf8))
        try handle.close()

        let (reconciled, status) = try coordinator.inspectAndReconcileState(state)
        state = reconciled
        #expect(state.activeCFID == accA.id)
        #expect(status.hasUnsavedCF == false)
        #expect(status.needsAsyncCFVerify == false)

        (state, _) = try await coordinator.switchToAccount(accB.id, in: state)
        #expect(try storage.readString(at: liveURL).contains("tok_b_v1"))

        (state, _) = try await coordinator.switchToAccount(accA.id, in: state)
        #expect(try storage.readString(at: liveURL).contains("ref_a_v99_single_use"))
    }

    @Test("Unverified logins and shared Cloudflare membership cannot replace a saved user")
    func testUnknownUser() async throws {
        let (root, paths, storage) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = CloudflareAccountRef(id: "shared", name: "Team")
        let api = MockCloudflareAPI(cfByToken: [
            "a": ResolvedCFIdentity(email: "a@example.com", accounts: [shared]),
            "b": ResolvedCFIdentity(email: "b@example.com", accounts: [shared])
        ])
        let coordinator = AccountSwitchCoordinator(storage: storage, apiClient: api)
        let original = makeSampleCFJSON(oauthToken: "a", refreshToken: "one")
        let (initial, account) = try await coordinator.addAccountFromContent(
            tool: .cf, content: original, markActive: true, writeToLiveDisk: true, in: PersistedAppState()
        )
        var state = initial
        for token in ["offline", "b"] {
            let incoming = makeSampleCFJSON(oauthToken: token, refreshToken: token)
            try storage.writeSecureString(incoming, to: paths.cfDefaultAuthURL)
            let (verified, status) = try await coordinator.verifyAndSyncLiveCF(in: state)
            #expect(verified.activeCFID == nil)
            #expect(status.hasUnsavedCF)
            #expect(storage.symlinkTargetURL(at: paths.cfDefaultAuthURL) == nil)
            #expect(try storage.readString(at: paths.storedCredentialURL(for: account.id, tool: .cf)) == original)
            state = verified
        }
        let (imported, second) = try await coordinator.importLiveCredential(for: .cf, in: state)
        #expect(imported.accounts.count == 2)
        #expect(second.id != account.id)
        let other = try storage.readString(at: paths.cfDefaultAuthURL)
        await #expect(throws: SecureStorageError.identityMismatch) {
            try await coordinator.addAccountFromContent(
                tool: .cf, content: other, markActive: true, writeToLiveDisk: true,
                replacing: account.id, in: imported
            )
        }
        #expect(try storage.readString(at: paths.storedCredentialURL(for: account.id, tool: .cf)) == original)
    }

    @Test("An asynchronous identity response cannot overwrite a newer CLI login")
    func testStaleVerification() async throws {
        let (root, paths, storage) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = makeSampleCFJSON(oauthToken: "old", refreshToken: "old")
        let account = SavedAccount(tool: .cf, name: "A", email: "a@example.com",
                                   contentFingerprint: CredentialParser.sha256Hex(original))
        try storage.saveCredential(original, for: account.id, tool: .cf)
        try storage.writeSecureString(makeSampleCFJSON(oauthToken: "new", refreshToken: "new"),
                                      to: paths.cfDefaultAuthURL)
        let latest = makeSampleCFJSON(oauthToken: "latest", refreshToken: "latest")
        let api = MockCloudflareAPI(cfByToken: ["new": ResolvedCFIdentity(email: account.email)]) {
            try? storage.writeSecureString(latest, to: paths.cfDefaultAuthURL)
        }
        let coordinator = AccountSwitchCoordinator(storage: storage, apiClient: api)
        await #expect(throws: SecureStorageError.credentialChanged) {
            try await coordinator.verifyAndSyncLiveCF(in: PersistedAppState(accounts: [account]))
        }
        #expect(try storage.readString(at: paths.cfDefaultAuthURL) == latest)
        #expect(try storage.readString(at: paths.storedCredentialURL(for: account.id, tool: .cf)) == original)
    }

    @Test("Keyring profiles switch as opaque files and preserve unrelated caches")
    func testKeyringSwitch() async throws {
        let (root, paths, storage) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = paths.cfConfigRootURL.appendingPathComponent("preferences.json")
        try storage.writeSecureString(#"{"keyring_enabled":true}"#, to: preferences)
        let live = paths.cfDefaultAuthURL
        #expect(live.lastPathComponent == "default.enc")
        let first = #"{"v":1,"alg":"opaque","iv":"iv","tag":"tag","ciphertext":"first"}"#
        let second = first.replacingOccurrences(of: "first", with: "second")
        let coordinator = AccountSwitchCoordinator(storage: storage, apiClient: MockCloudflareAPI {
            Issue.record("Encrypted credentials must not be sent to the identity API")
        })
        try storage.writeSecureString(first, to: live)
        let (state, account) = try await coordinator.importLiveCredential(for: .cf, in: PersistedAppState())
        let (updated, _) = try await coordinator.addAccountFromContent(
            tool: .cf, content: second, markActive: true, writeToLiveDisk: true, in: state
        )
        #expect(try storage.readString(at: live) == second)
        let unrelated = paths.cfCacheDirectoryURL.appendingPathComponent("cloudflare-account-other.json")
        try storage.writeSecureString("other", to: unrelated)
        let (switched, _) = try await coordinator.switchToAccount(account.id, in: updated)
        #expect(try storage.readString(at: live) == first)
        #expect(try storage.readString(at: unrelated) == "other")
        let deleted = try coordinator.deleteAccount(account.id, in: switched)
        #expect(deleted.activeCFID == nil)
        #expect(storage.symlinkTargetURL(at: live) == nil)
        #expect(!FileManager.default.fileExists(atPath: live.path))
    }

    @Test("Different zones in one account are backed up independently")
    func testZoneBackup() async throws {
        let (root, paths, storage) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = AccountSwitchCoordinator(storage: storage, apiClient: MockCloudflareAPI())
        let original = try makeSampleCertPEM(accountID: "shared", zoneID: "first", apiToken: "a")
        let (state, account) = try await coordinator.addAccountFromContent(
            tool: .cloudflared, content: original, markActive: false, writeToLiveDisk: false, in: PersistedAppState()
        )
        let other = try makeSampleCertPEM(accountID: "shared", zoneID: "second", apiToken: "b")
        try storage.writeSecureString(other, to: paths.cloudflaredCertURL)
        let (updated, backups) = try await coordinator.switchToAccount(account.id, in: state)
        let path = try #require(backups.first)
        #expect(try storage.readString(at: URL(fileURLWithPath: path)) == other)
        #expect(try storage.readString(at: paths.cloudflaredCertURL) == original)
        try storage.writeSecureString(other, to: paths.cloudflaredCertURL)
        _ = try coordinator.deleteAccount(account.id, in: updated)
        #expect(try storage.readString(at: paths.cloudflaredCertURL) == other)
    }

    @Test("A missing saved credential leaves the previous login and selection intact")
    func testFailedSwitch() async throws {
        let (root, paths, storage) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = AccountSwitchCoordinator(storage: storage, apiClient: MockCloudflareAPI())
        let first = makeSampleCFJSON(oauthToken: "a", refreshToken: "one")
        let (initial, account) = try await coordinator.addAccountFromContent(
            tool: .cf, content: first, markActive: true, writeToLiveDisk: true, in: PersistedAppState()
        )
        let (state, missing) = try await coordinator.addAccountFromContent(
            tool: .cf, content: makeSampleCFJSON(oauthToken: "b", refreshToken: "two"),
            markActive: false, writeToLiveDisk: false, in: initial
        )
        try storage.deleteCredential(for: missing.id, tool: .cf)
        await #expect(throws: SecureStorageError.accountNotFound) {
            try await coordinator.switchToAccount(missing.id, in: state)
        }
        #expect(try storage.loadState().activeCFID == account.id)
        #expect(try storage.readString(at: paths.cfDefaultAuthURL) == first)
    }

    @Test("Damaged or incompatible configuration cannot silently become an empty account list")
    func testInvalidState() throws {
        let (root, paths, storage) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        try storage.writeSecureString("{broken", to: paths.configFileURL)
        #expect(throws: SecureStorageError.invalidState) { try storage.loadState() }
        #expect(try storage.readString(at: paths.configFileURL) == "{broken")
        try storage.saveState(PersistedAppState(schemaVersion: 999))
        #expect(throws: SecureStorageError.invalidState) { try storage.loadState() }
    }

    @Test("Cancelling an in-progress CLI login restores the original link")
    func testLoginCancellation() async throws {
        let (root, paths, storage) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = CLILoginRunner(storage: storage)
        let command = ResolvedCommand(executableURL: URL(fileURLWithPath: "/bin/sleep"),
                                      arguments: ["5"], environment: [:], description: "sleep")
        let original = makeSampleCFJSON(oauthToken: "original", refreshToken: "r")
        let url = paths.storedCredentialURL(for: UUID(), tool: .cf)
        try storage.writeSecureString(original, to: url)
        try storage.activateSymlink(at: paths.cfDefaultAuthURL, pointingTo: url)
        let login = Task {
            try await runner.runLogin(for: .cf, command: command, activateImmediately: false)
        }
        for _ in 0..<100 {
            if storage.symlinkTargetURL(at: paths.cfDefaultAuthURL) == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(storage.symlinkTargetURL(at: paths.cfDefaultAuthURL) == nil)
        login.cancel()
        await #expect(throws: (any Error).self) { try await login.value }
        #expect(storage.symlinkTargetURL(at: paths.cfDefaultAuthURL) == url.standardizedFileURL)
        #expect(try storage.readString(at: url) == original)
    }

    @Test("A new login restores an unmanaged certificate until the app commits the replacement")
    func testStagedCertificateLogin() async throws {
        let (root, paths, storage) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = CLILoginRunner(storage: storage)
        let original = try makeSampleCertPEM(accountID: "old", zoneID: "one", apiToken: "a")
        let incoming = try makeSampleCertPEM(accountID: "new", zoneID: "two", apiToken: "b")
        let fixture = root.appendingPathComponent("new.pem")
        try storage.writeSecureString(original, to: paths.cloudflaredCertURL)
        try storage.writeSecureString(incoming, to: fixture)
        let command = ResolvedCommand(
            executableURL: URL(fileURLWithPath: "/bin/cp"),
            arguments: [fixture.path, paths.cloudflaredCertURL.path], environment: [:], description: "cp"
        )
        let result = try await runner.runLogin(for: .cloudflared, command: command, activateImmediately: false)
        #expect(result == incoming)
        #expect(try storage.readString(at: paths.cloudflaredCertURL) == original)
        try storage.writeSecureString("invalid", to: fixture)
        await #expect(throws: SecureStorageError.invalidCloudflaredCertificate) {
            try await runner.runLogin(for: .cloudflared, command: command, activateImmediately: false)
        }
        #expect(try storage.readString(at: paths.cloudflaredCertURL) == original)
    }
}
