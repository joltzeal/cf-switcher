import CryptoKit
import Foundation

public struct ParsedCFAuth: Sendable, Equatable {
    public var oauthToken: String?
    public var apiToken: String?
    public var refreshToken: String?
    public var expirationTime: String?
    public var contentFingerprint: String
    public var isEncrypted = false

    public var bearerToken: String? {
        if let apiToken, !apiToken.isEmpty { return apiToken }
        if let oauthToken, !oauthToken.isEmpty { return oauthToken }
        return nil
    }

    public var refreshTokenHash: String? {
        guard let refreshToken, !refreshToken.isEmpty else { return nil }
        return CredentialParser.sha256Hex(refreshToken)
    }

    public var isValid: Bool {
        isEncrypted || bearerToken != nil
    }
}

public struct ParsedCloudflaredCert: Sendable, Equatable {
    public var accountID: String?
    public var zoneID: String?
    public var apiToken: String?
    public var hasCertificateBlock: Bool
    public var contentFingerprint: String

    public var isValid: Bool {
        hasCertificateBlock && zoneID != nil && apiToken != nil
    }
}

public enum CredentialParser {
    public static func sha256Hex(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // Keyring-backed profiles stay opaque. Only the CLI reads their contents.
    public static func parseCFJSON(_ content: String) -> ParsedCFAuth {
        guard let json = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any] else {
            return ParsedCFAuth(contentFingerprint: sha256Hex(content))
        }

        if json["v"] as? Int == 1,
           ["alg", "iv", "tag", "ciphertext"].allSatisfy({ nonEmpty(json[$0] as? String) != nil }) {
            return ParsedCFAuth(contentFingerprint: sha256Hex(content), isEncrypted: true)
        }

        return ParsedCFAuth(
            oauthToken: nonEmpty(json["oauth_token"] as? String),
            apiToken: nonEmpty(json["api_token"] as? String),
            refreshToken: nonEmpty(json["refresh_token"] as? String),
            expirationTime: nonEmpty(json["expiration_time"] as? String),
            contentFingerprint: sha256Hex(content)
        )
    }

    public static func parseCloudflaredCert(_ content: String) -> ParsedCloudflaredCert {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
        let fingerprint = sha256Hex(content)
        guard normalized.components(separatedBy: "-----BEGIN ARGO TUNNEL TOKEN-----").count == 2,
              let body = extractPEMBlock(named: "ARGO TUNNEL TOKEN", from: normalized),
              let data = Data(base64Encoded: body),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ParsedCloudflaredCert(hasCertificateBlock: false, contentFingerprint: fingerprint)
        }

        return ParsedCloudflaredCert(
            accountID: nonEmpty(json["accountID"] as? String ?? json["accountTag"] as? String ?? json["a"] as? String),
            zoneID: nonEmpty(json["zoneID"] as? String ?? json["zoneId"] as? String),
            apiToken: nonEmpty(json["apiToken"] as? String ?? json["token"] as? String),
            hasCertificateBlock: true,
            contentFingerprint: fingerprint
        )
    }

    static func validate(_ content: String, for tool: SwitchTargetTool, at liveURL: URL? = nil) throws {
        switch tool {
        case .cf:
            let parsed = parseCFJSON(content)
            guard parsed.isValid else { throw SecureStorageError.invalidCFCredential }
            if let liveURL, parsed.isEncrypted != (liveURL.pathExtension == "enc") {
                throw SecureStorageError.credentialModeChanged
            }
        case .cloudflared:
            guard parseCloudflaredCert(content).isValid else {
                throw SecureStorageError.invalidCloudflaredCertificate
            }
        }
    }

    private static func extractPEMBlock(named blockName: String, from content: String) -> String? {
        let beginMarker = "-----BEGIN \(blockName)-----"
        let endMarker = "-----END \(blockName)-----"
        guard let beginRange = content.range(of: beginMarker),
              let endRange = content.range(of: endMarker, range: beginRange.upperBound..<content.endIndex) else {
            return nil
        }
        let body = content[beginRange.upperBound..<endRange.lowerBound]
        return body.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
