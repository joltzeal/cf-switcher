import Foundation

public enum SwitchTargetTool: String, Codable, CaseIterable, Identifiable, Sendable {
    case cf
    case cloudflared

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .cf: return "CF"
        case .cloudflared: return "Cloudflared"
        }
    }
}

public struct CloudflareAccountRef: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct SavedAccount: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var tool: SwitchTargetTool
    public var name: String
    public var subtitle: String?
    public var email: String?
    public var accountID: String?
    public var zoneID: String?
    public var expirationTime: String?
    public var refreshTokenHash: String?
    public var contentFingerprint: String
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        tool: SwitchTargetTool,
        name: String,
        subtitle: String? = nil,
        email: String? = nil,
        accountID: String? = nil,
        zoneID: String? = nil,
        expirationTime: String? = nil,
        refreshTokenHash: String? = nil,
        contentFingerprint: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.tool = tool
        self.name = name
        self.subtitle = subtitle
        self.email = email
        self.accountID = accountID
        self.zoneID = zoneID
        self.expirationTime = expirationTime
        self.refreshTokenHash = refreshTokenHash
        self.contentFingerprint = contentFingerprint
        self.createdAt = createdAt
    }

    public static func shortID(_ value: String) -> String {
        guard value.count > 10 else { return value }
        return "\(value.prefix(6))…\(value.suffix(4))"
    }

    mutating func updateCF(_ parsed: ParsedCFAuth) {
        contentFingerprint = parsed.contentFingerprint
        refreshTokenHash = parsed.refreshTokenHash
        expirationTime = parsed.expirationTime
    }
}

public struct AppPreferences: Codable, Equatable, Sendable {
    public var showNameInMenuBar: Bool

    public init(showNameInMenuBar: Bool = false) {
        self.showNameInMenuBar = showNameInMenuBar
    }
}

public struct PersistedAppState: Codable, Equatable, Sendable {
    public static let currentVersion = 4
    public var schemaVersion: Int
    public var accounts: [SavedAccount]
    public var activeCFID: UUID?
    public var activeCloudflaredID: UUID?
    public var preferences: AppPreferences

    public init(
        schemaVersion: Int = PersistedAppState.currentVersion,
        accounts: [SavedAccount] = [],
        activeCFID: UUID? = nil,
        activeCloudflaredID: UUID? = nil,
        preferences: AppPreferences = AppPreferences()
    ) {
        self.schemaVersion = schemaVersion
        self.accounts = accounts
        self.activeCFID = activeCFID
        self.activeCloudflaredID = activeCloudflaredID
        self.preferences = preferences
    }

    public func accounts(for tool: SwitchTargetTool) -> [SavedAccount] {
        accounts.filter { $0.tool == tool }
    }

    public func activeAccountID(for tool: SwitchTargetTool) -> UUID? {
        switch tool {
        case .cf: return activeCFID
        case .cloudflared: return activeCloudflaredID
        }
    }

    mutating func setActiveAccount(_ id: UUID?, for tool: SwitchTargetTool) {
        switch tool {
        case .cf: activeCFID = id
        case .cloudflared: activeCloudflaredID = id
        }
    }
}

public struct LiveStatus: Equatable, Sendable {
    public var hasUnsavedCF: Bool
    public var hasUnsavedCloudflared: Bool
    public var needsAsyncCFVerify: Bool

    public init(
        hasUnsavedCF: Bool = false,
        hasUnsavedCloudflared: Bool = false,
        needsAsyncCFVerify: Bool = false
    ) {
        self.hasUnsavedCF = hasUnsavedCF
        self.hasUnsavedCloudflared = hasUnsavedCloudflared
        self.needsAsyncCFVerify = needsAsyncCFVerify
    }

    public func hasUnsaved(for tool: SwitchTargetTool) -> Bool {
        switch tool {
        case .cf: return hasUnsavedCF
        case .cloudflared: return hasUnsavedCloudflared
        }
    }
}
