import Foundation

public struct EnvironmentPaths: Sendable, Equatable {
    public var homeDirectory: URL
    public var xdgConfigHome: URL?
    public var storageRootURL: URL

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        xdgConfigHome: URL? = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].flatMap {
            $0.isEmpty ? nil : URL(fileURLWithPath: $0)
        },
        storageRootURL: URL? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.xdgConfigHome = xdgConfigHome
        self.storageRootURL = storageRootURL ?? homeDirectory
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("cf-switcher", isDirectory: true)
    }

    public var configFileURL: URL {
        storageRootURL.appendingPathComponent("config.json", isDirectory: false)
    }

    public var accountsDirectoryURL: URL {
        storageRootURL.appendingPathComponent("accounts", isDirectory: true)
    }

    public var backupsDirectoryURL: URL {
        storageRootURL.appendingPathComponent("backups", isDirectory: true)
    }

    public func storedCredentialURL(for id: UUID, tool: SwitchTargetTool) -> URL {
        let ext = (tool == .cf) ? "json" : "pem"
        return accountsDirectoryURL.appendingPathComponent("\(id.uuidString.lowercased()).\(ext)", isDirectory: false)
    }

    /// Matches `cf` CLI's `getCfConfigPath()` (`~/Library/Preferences/cloudflare` on macOS, or `$XDG_CONFIG_HOME/cloudflare`).
    public var cfConfigRootURL: URL {
        if let xdgConfigHome {
            return xdgConfigHome.appendingPathComponent("cloudflare", isDirectory: true)
        }
        return homeDirectory
            .appendingPathComponent("Library/Preferences/cloudflare", isDirectory: true)
    }

    var cfPlainAuthURL: URL { cfConfigRootURL.appendingPathComponent("config/default.json") }
    var cfEncryptedAuthURL: URL { cfConfigRootURL.appendingPathComponent("config/default.enc") }

    public var cfDefaultAuthURL: URL {
        if let setting = ProcessInfo.processInfo.environment["CLOUDFLARE_AUTH_USE_KEYRING"] {
            if ["true", "1"].contains(setting.lowercased()) { return cfEncryptedAuthURL }
            if ["false", "0"].contains(setting.lowercased()) { return cfPlainAuthURL }
        }
        let preferences = cfConfigRootURL.appendingPathComponent("preferences.json")
        if let data = try? Data(contentsOf: preferences),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let enabled = json["keyring_enabled"] as? Bool {
            return enabled ? cfEncryptedAuthURL : cfPlainAuthURL
        }
        return FileManager.default.fileExists(atPath: cfEncryptedAuthURL.path) ? cfEncryptedAuthURL : cfPlainAuthURL
    }

    public func liveCredentialURL(for tool: SwitchTargetTool) -> URL {
        switch tool {
        case .cf: return cfDefaultAuthURL
        case .cloudflared: return cloudflaredCertURL
        }
    }

    /// `~/Library/Preferences/cloudflare/cloudflare-temporary-account.json`
    public var cfTemporaryAccountURL: URL {
        cfConfigRootURL.appendingPathComponent("cloudflare-temporary-account.json", isDirectory: false)
    }

    /// `~/Library/Caches/cloudflare` (used by `cf` config cache for default account_id caching)
    public var cfCacheDirectoryURL: URL {
        homeDirectory.appendingPathComponent("Library/Caches/cloudflare", isDirectory: true)
    }

    /// `~/.cloudflared/cert.pem`
    public var cloudflaredCertURL: URL {
        homeDirectory
            .appendingPathComponent(".cloudflared", isDirectory: true)
            .appendingPathComponent("cert.pem", isDirectory: false)
    }
}

public enum SecureStorageError: LocalizedError {
    case invalidCFCredential
    case invalidCloudflaredCertificate
    case accountNotFound
    case invalidState
    case credentialChanged
    case credentialModeChanged
    case identityMismatch

    public var errorDescription: String? {
        switch self {
        case .invalidCFCredential: return "无效的 CF 凭证"
        case .invalidCloudflaredCertificate: return "无效的 Cloudflared 证书"
        case .accountNotFound: return "账号不存在"
        case .invalidState: return "配置文件损坏或版本不兼容，请检查 config.json"
        case .credentialChanged: return "凭证已变更，请刷新后重试"
        case .credentialModeChanged: return "CF 凭证存储方式已变更，请重新登录"
        case .identityMismatch: return "登录身份与原账号不符，请使用「添加账号」"
        }
    }
}

public final class SecureStorage: @unchecked Sendable {
    public let paths: EnvironmentPaths
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(paths: EnvironmentPaths = EnvironmentPaths(), fileManager: FileManager = .default) {
        self.paths = paths
        self.fileManager = fileManager

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    public func ensureDirectories() throws {
        let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        for dir in [paths.storageRootURL, paths.accountsDirectoryURL, paths.backupsDirectoryURL] {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: permissions)
            let attributes = try fileManager.attributesOfItem(atPath: dir.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw CocoaError(.fileWriteNoPermission)
            }
            if attributes[.posixPermissions] as? Int != 0o700 {
                try fileManager.setAttributes(permissions, ofItemAtPath: dir.path)
            }
        }
    }

    private func stagingURL(for destination: URL) throws -> URL {
        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        return parent.appendingPathComponent(".cf-switcher-\(UUID())")
    }

    public func writeSecureFile(data: Data, to destinationURL: URL) throws {
        try ensureDirectories()
        let stagingURL = try stagingURL(for: destinationURL)
        defer { try? unlinkIfPresent(stagingURL) }

        guard fileManager.createFile(
            atPath: stagingURL.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }

        try replaceItem(at: destinationURL, with: stagingURL)
    }

    public func writeSecureString(_ string: String, to destinationURL: URL) throws {
        try writeSecureFile(data: Data(string.utf8), to: destinationURL)
    }

    public func readString(at url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return text
    }

    public func symlinkTargetURL(at linkURL: URL) -> URL? {
        guard let destPath = try? fileManager.destinationOfSymbolicLink(atPath: linkURL.path) else {
            return nil
        }
        if destPath.hasPrefix("/") {
            return URL(fileURLWithPath: destPath).standardizedFileURL
        }
        return linkURL.deletingLastPathComponent()
            .appendingPathComponent(destPath)
            .standardizedFileURL
    }

    public func activateSymlink(at linkURL: URL, pointingTo targetURL: URL) throws {
        let tmpLinkURL = try stagingURL(for: linkURL)
        defer { try? unlinkIfPresent(tmpLinkURL) }

        try fileManager.createSymbolicLink(atPath: tmpLinkURL.path, withDestinationPath: targetURL.path)
        try replaceItem(at: linkURL, with: tmpLinkURL)
    }

    func replaceItem(at destination: URL, with source: URL) throws {
        guard Darwin.rename(source.path, destination.path) == 0 else {
            let err = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
    }

    func unlinkIfPresent(_ url: URL) throws {
        if Darwin.unlink(url.path) != 0 && errno != ENOENT {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    public func purgeCFAccountCaches() {
        try? unlinkIfPresent(paths.cfTemporaryAccountURL)
        let inlineCache = paths.cfConfigRootURL.appendingPathComponent("cache", isDirectory: true)
        for directory in [inlineCache, paths.cfCacheDirectoryURL] {
            try? unlinkIfPresent(directory.appendingPathComponent("cloudflare-account.json"))
        }
    }

    public func loadState() throws -> PersistedAppState {
        try ensureDirectories()
        let data: Data
        do {
            data = try Data(contentsOf: paths.configFileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return PersistedAppState()
        }
        guard let decoded = try? decoder.decode(PersistedAppState.self, from: data),
              decoded.schemaVersion == PersistedAppState.currentVersion,
              Set(decoded.accounts.map(\.id)).count == decoded.accounts.count else {
            throw SecureStorageError.invalidState
        }
        return decoded
    }

    public func saveState(_ state: PersistedAppState) throws {
        let data = try encoder.encode(state)
        try writeSecureFile(data: data, to: paths.configFileURL)
    }

    public func saveCredential(_ content: String, for accountID: UUID, tool: SwitchTargetTool) throws {
        try CredentialParser.validate(content, for: tool)
        try writeSecureString(content, to: paths.storedCredentialURL(for: accountID, tool: tool))
    }

    public func deleteCredential(for accountID: UUID, tool: SwitchTargetTool) throws {
        let url = paths.storedCredentialURL(for: accountID, tool: tool)
        let liveURLs = tool == .cf ? [paths.cfPlainAuthURL, paths.cfEncryptedAuthURL] : [paths.cloudflaredCertURL]
        let activeURL = paths.liveCredentialURL(for: tool)
        var removedLinks: [URL] = []
        do {
            for link in liveURLs where symlinkTargetURL(at: link) == url.standardizedFileURL {
                try unlinkIfPresent(link)
                removedLinks.append(link)
            }
            try unlinkIfPresent(url)
        } catch {
            for link in removedLinks { try activateSymlink(at: link, pointingTo: url) }
            throw error
        }
        if tool == .cf && removedLinks.contains(activeURL) { purgeCFAccountCaches() }
    }

    @discardableResult
    public func createBackup(content: String, label: String) throws -> URL {
        let ts = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
        let backupURL = paths.backupsDirectoryURL.appendingPathComponent("\(ts)-\(UUID())-\(label)")
        try writeSecureString(content, to: backupURL)
        return backupURL
    }
}
