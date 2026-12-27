import Foundation

public final class AccountSwitchCoordinator: @unchecked Sendable {
    public let storage: SecureStorage
    private let apiClient: CloudflareIdentityResolving
    private let fileManager: FileManager

    public init(
        storage: SecureStorage = SecureStorage(),
        apiClient: CloudflareIdentityResolving = CloudflareAPIClient(),
        fileManager: FileManager = .default
    ) {
        self.storage = storage
        self.apiClient = apiClient
        self.fileManager = fileManager
    }

    public func inspectAndReconcileState(_ currentState: PersistedAppState) throws -> (PersistedAppState, LiveStatus) {
        try Task.checkCancellation()
        var state = currentState
        var status = LiveStatus()
        for tool in SwitchTargetTool.allCases {
            let liveURL = storage.paths.liveCredentialURL(for: tool)
            state.setActiveAccount(nil, for: tool)
            guard fileManager.fileExists(atPath: liveURL.path) else { continue }
            let content = try storage.readString(at: liveURL)
            let target = storage.symlinkTargetURL(at: liveURL)
            let linkedIndex = state.accounts.firstIndex {
                $0.tool == tool && storedURL(for: $0).standardizedFileURL == target
            }

            switch tool {
            case .cf:
                let parsed = CredentialParser.parseCFJSON(content)
                guard parsed.isValid, parsed.isEncrypted == (liveURL.pathExtension == "enc") else { continue }
                if let index = linkedIndex {
                    state.accounts[index].updateCF(parsed)
                    state.activeCFID = state.accounts[index].id
                } else if target == nil,
                          let index = matchingCredential(for: parsed, in: state) {
                    try syncCF(content, parsed: parsed, index: index, state: &state)
                } else {
                    status.needsAsyncCFVerify = target == nil && parsed.oauthToken != nil
                        && parsed.apiToken == nil && state.accounts.contains { $0.tool == .cf && $0.email != nil }
                    status.hasUnsavedCF = !status.needsAsyncCFVerify
                }
            case .cloudflared:
                let parsed = CredentialParser.parseCloudflaredCert(content)
                guard parsed.isValid else { continue }
                let exactIndex = state.accounts.firstIndex {
                    $0.tool == tool && $0.contentFingerprint == parsed.contentFingerprint
                }
                if let index = linkedIndex {
                    state.accounts[index].contentFingerprint = parsed.contentFingerprint
                    state.accounts[index].accountID = parsed.accountID
                    state.accounts[index].zoneID = parsed.zoneID
                    state.activeCloudflaredID = state.accounts[index].id
                } else if target == nil, let index = exactIndex {
                    let account = state.accounts[index]
                    try storage.saveCredential(content, for: account.id, tool: tool)
                    try storage.activateSymlink(at: liveURL, pointingTo: storedURL(for: account))
                    state.activeCloudflaredID = account.id
                } else {
                    status.hasUnsavedCloudflared = true
                }
            }
        }
        if state != currentState { try storage.saveState(state) }
        return (state, status)
    }

    public func verifyAndSyncLiveCF(in currentState: PersistedAppState) async throws -> (PersistedAppState, LiveStatus) {
        var (state, status) = try inspectAndReconcileState(currentState)
        guard status.needsAsyncCFVerify else { return (state, status) }
        let liveURL = storage.paths.cfDefaultAuthURL
        let content = try storage.readString(at: liveURL)
        let parsed = CredentialParser.parseCFJSON(content)
        guard let token = parsed.oauthToken else { throw SecureStorageError.credentialChanged }
        let identity = await apiClient.resolveCFIdentity(bearerToken: token)
        try Task.checkCancellation()
        guard storage.symlinkTargetURL(at: liveURL) == nil,
              liveURL == storage.paths.cfDefaultAuthURL,
              try storage.readString(at: liveURL) == content else {
            throw SecureStorageError.credentialChanged
        }

        status.needsAsyncCFVerify = false
        guard let index = matchingUser(identity.email, in: state) else {
            status.hasUnsavedCF = true
            return (state, status)
        }

        try syncCF(content, parsed: parsed, index: index, state: &state)
        try storage.saveState(state)
        return (state, status)
    }

    public func importLiveCredential(
        for tool: SwitchTargetTool,
        customName: String? = nil,
        in currentState: PersistedAppState
    ) async throws -> (PersistedAppState, SavedAccount) {
        let url = storage.paths.liveCredentialURL(for: tool)
        return try await addAccountFromContent(
            tool: tool,
            content: storage.readString(at: url),
            customName: customName,
            markActive: true,
            writeToLiveDisk: true,
            in: currentState
        )
    }

    public func addAccountFromContent(
        tool: SwitchTargetTool,
        content: String,
        customName: String? = nil,
        markActive: Bool,
        writeToLiveDisk: Bool,
        replacing existingID: UUID? = nil,
        in currentState: PersistedAppState
    ) async throws -> (PersistedAppState, SavedAccount) {
        let liveURL = storage.paths.liveCredentialURL(for: tool)
        let activate = markActive && writeToLiveDisk
        try CredentialParser.validate(content, for: tool, at: activate ? liveURL : nil)
        let previousLive = activate ? try readIfPresent(liveURL) : nil
        let previousTarget = storage.symlinkTargetURL(at: liveURL)
        let trimmed = customName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = trimmed.isEmpty ? nil : trimmed
        let existing = currentState.accounts.first { $0.id == existingID && $0.tool == tool }
        if existingID != nil && existing == nil { throw SecureStorageError.accountNotFound }

        let account: SavedAccount
        switch tool {
        case .cf:
            account = try await resolveCFAccount(
                CredentialParser.parseCFJSON(content), name: name, replacing: existing, in: currentState
            )
        case .cloudflared:
            account = try await resolveCertAccount(
                CredentialParser.parseCloudflaredCert(content), name: name, replacing: existing, in: currentState
            )
        }

        try Task.checkCancellation()
        if activate {
            guard liveURL == storage.paths.liveCredentialURL(for: tool),
                  storage.symlinkTargetURL(at: liveURL) == previousTarget,
                  try readIfPresent(liveURL) == previousLive else {
                throw SecureStorageError.credentialChanged
            }
        }
        var state = currentState
        if let index = state.accounts.firstIndex(where: { $0.id == account.id }) {
            state.accounts[index] = account
        } else {
            state.accounts.append(account)
        }
        if markActive { state.setActiveAccount(account.id, for: tool) }

        let url = storedURL(for: account)
        let previous = try readIfPresent(url)
        try storage.saveCredential(content, for: account.id, tool: tool)
        do {
            try storage.saveState(state)
            if activate { _ = try activateLiveSymlink(for: account) }
        } catch {
            if let previous {
                try storage.writeSecureString(previous, to: url)
            } else {
                try storage.unlinkIfPresent(url)
            }
            try storage.saveState(currentState)
            throw error
        }
        return (state, account)
    }

    @discardableResult
    public func switchToAccount(
        _ accountID: UUID,
        in currentState: PersistedAppState
    ) async throws -> (PersistedAppState, [String]) {
        guard let account = currentState.accounts.first(where: { $0.id == accountID }) else {
            throw SecureStorageError.accountNotFound
        }
        var (state, status) = try inspectAndReconcileState(currentState)
        if account.tool == .cf && status.needsAsyncCFVerify {
            (state, _) = try await verifyAndSyncLiveCF(in: state)
        }
        try Task.checkCancellation()
        let previous = state
        state.setActiveAccount(account.id, for: account.tool)
        try storage.saveState(state)
        do {
            return (state, try activateLiveSymlink(for: account))
        } catch {
            try storage.saveState(previous)
            throw error
        }
    }

    public func deleteAccount(_ accountID: UUID, in currentState: PersistedAppState) throws -> PersistedAppState {
        var state = currentState
        guard let index = state.accounts.firstIndex(where: { $0.id == accountID }) else {
            throw SecureStorageError.accountNotFound
        }
        let account = state.accounts.remove(at: index)
        if state.activeAccountID(for: account.tool) == accountID {
            state.setActiveAccount(nil, for: account.tool)
        }
        try storage.saveState(state)
        do {
            try storage.deleteCredential(for: accountID, tool: account.tool)
        } catch {
            try storage.saveState(currentState)
            throw error
        }
        return state
    }

    private func resolveCFAccount(
        _ parsed: ParsedCFAuth, name: String?, replacing existing: SavedAccount?, in state: PersistedAppState
    ) async throws -> SavedAccount {
        let identity: ResolvedCFIdentity
        if let token = parsed.bearerToken {
            identity = await apiClient.resolveCFIdentity(bearerToken: token)
        } else {
            identity = ResolvedCFIdentity()
        }
        var match = existing
        if match == nil && name == nil {
            let exact = matchingCredential(for: parsed, in: state)
            let user = parsed.apiToken == nil ? matchingUser(identity.email, in: state) : nil
            match = (exact ?? user).map { state.accounts[$0] }
        }
        let first = identity.accounts.first
        if var account = match {
            if let email = account.email, let newEmail = identity.email,
               email.caseInsensitiveCompare(newEmail) != .orderedSame {
                throw SecureStorageError.identityMismatch
            }
            account.updateCF(parsed)
            account.email = identity.email ?? account.email
            account.accountID = account.accountID ?? first?.id
            return account
        }
        let title = name ?? identity.email ?? first?.name ?? "CF \(state.accounts(for: .cf).count + 1)"
        return SavedAccount(
            tool: .cf,
            name: title,
            subtitle: title == first?.name ? identity.email : first?.name,
            email: identity.email,
            accountID: first?.id,
            expirationTime: parsed.expirationTime,
            refreshTokenHash: parsed.refreshTokenHash,
            contentFingerprint: parsed.contentFingerprint
        )
    }

    private func resolveCertAccount(
        _ parsed: ParsedCloudflaredCert, name: String?, replacing existing: SavedAccount?, in state: PersistedAppState
    ) async throws -> SavedAccount {
        if let existing, existing.accountID != parsed.accountID || existing.zoneID != parsed.zoneID {
            throw SecureStorageError.identityMismatch
        }
        if existing == nil && name == nil,
           let saved = state.accounts.first(where: {
               $0.tool == .cloudflared && $0.contentFingerprint == parsed.contentFingerprint
           }) {
            return saved
        }
        let knownAccounts = state.accounts.compactMap { account -> CloudflareAccountRef? in
            guard let id = account.accountID else { return nil }
            return CloudflareAccountRef(id: id, name: account.subtitle ?? account.name)
        }
        let identity = await apiClient.resolveCloudflaredIdentity(parsedCert: parsed, knownAccounts: knownAccounts)
        let fallback = parsed.accountID.map { "Account \(SavedAccount.shortID($0))" }
            ?? "Cloudflared \(state.accounts(for: .cloudflared).count + 1)"
        let title = existing?.name ?? name ?? identity.zoneName ?? identity.accountName ?? fallback
        let subtitle: String?
        if let accountName = identity.accountName, accountName != title {
            subtitle = accountName
        } else if let zone = parsed.zoneID, identity.zoneName == nil {
            subtitle = "Zone \(SavedAccount.shortID(zone))"
        } else {
            subtitle = nil
        }
        return SavedAccount(
            id: existing?.id ?? UUID(),
            tool: .cloudflared,
            name: title,
            subtitle: subtitle,
            accountID: parsed.accountID,
            zoneID: parsed.zoneID,
            contentFingerprint: parsed.contentFingerprint,
            createdAt: existing?.createdAt ?? Date()
        )
    }

    private func storedURL(for account: SavedAccount) -> URL {
        storage.paths.storedCredentialURL(for: account.id, tool: account.tool)
    }

    private func readIfPresent(_ url: URL) throws -> String? {
        do {
            return try storage.readString(at: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    private func activateLiveSymlink(for account: SavedAccount) throws -> [String] {
        let stored = storedURL(for: account)
        let live = storage.paths.liveCredentialURL(for: account.tool)
        guard let content = try readIfPresent(stored) else { throw SecureStorageError.accountNotFound }
        try CredentialParser.validate(content, for: account.tool, at: live)
        var backups: [String] = []
        if storage.symlinkTargetURL(at: live) == nil,
           let original = try readIfPresent(live), original != content {
            let label = account.tool == .cf ? "cf-\(live.lastPathComponent)" : "cert.pem"
            backups.append(try storage.createBackup(content: original, label: label).path)
        }
        let other = live == storage.paths.cfEncryptedAuthURL
            ? storage.paths.cfPlainAuthURL : storage.paths.cfEncryptedAuthURL
        let removeOldLink = account.tool == .cf && storage.symlinkTargetURL(at: other) == stored.standardizedFileURL
        if removeOldLink { try storage.unlinkIfPresent(other) }
        do {
            try storage.activateSymlink(at: live, pointingTo: stored)
        } catch {
            if removeOldLink { try storage.activateSymlink(at: other, pointingTo: stored) }
            throw error
        }
        if account.tool == .cf { storage.purgeCFAccountCaches() }
        return backups
    }

    private func matchingCredential(for parsed: ParsedCFAuth, in state: PersistedAppState) -> Int? {
        let hash = parsed.refreshTokenHash
        return state.accounts.firstIndex {
            guard $0.tool == .cf else { return false }
            if $0.contentFingerprint == parsed.contentFingerprint { return true }
            return hash != nil && $0.refreshTokenHash == hash
        }
    }

    // Membership in a Cloudflare account can be shared by several different users.
    private func matchingUser(_ email: String?, in state: PersistedAppState) -> Int? {
        guard let email, !email.isEmpty else { return nil }
        let matches = state.accounts.indices.filter {
            let account = state.accounts[$0]
            return account.tool == .cf && account.refreshTokenHash != nil
                && account.email?.caseInsensitiveCompare(email) == .orderedSame
        }
        return matches.count == 1 ? matches.first : nil
    }

    private func syncCF(_ content: String, parsed: ParsedCFAuth, index: Int, state: inout PersistedAppState) throws {
        let account = state.accounts[index]
        try storage.saveCredential(content, for: account.id, tool: .cf)
        try storage.activateSymlink(at: storage.paths.cfDefaultAuthURL, pointingTo: storedURL(for: account))
        storage.purgeCFAccountCaches()
        state.accounts[index].updateCF(parsed)
        state.activeCFID = account.id
    }
}
