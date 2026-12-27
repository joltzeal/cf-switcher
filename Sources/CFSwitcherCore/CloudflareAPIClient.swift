import Foundation

public struct ResolvedCFIdentity: Sendable, Equatable {
    public var email: String?
    public var accounts: [CloudflareAccountRef]

    public init(email: String? = nil, accounts: [CloudflareAccountRef] = []) {
        self.email = email
        self.accounts = accounts
    }
}

public struct ResolvedCloudflaredIdentity: Sendable, Equatable {
    public var accountName: String?
    public var zoneName: String?

    public init(accountName: String? = nil, zoneName: String? = nil) {
        self.accountName = accountName
        self.zoneName = zoneName
    }
}

public protocol CloudflareIdentityResolving: Sendable {
    func resolveCFIdentity(bearerToken: String) async -> ResolvedCFIdentity
    func resolveCloudflaredIdentity(
        parsedCert: ParsedCloudflaredCert,
        knownAccounts: [CloudflareAccountRef]
    ) async -> ResolvedCloudflaredIdentity
}

public struct CloudflareAPIClient: CloudflareIdentityResolving {
    private let session: URLSession
    private let baseURL = URL(string: "https://api.cloudflare.com/client/v4")!

    public init(timeoutSeconds: TimeInterval = 8) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds
        self.session = URLSession(configuration: config)
    }

    public func resolveCFIdentity(bearerToken: String) async -> ResolvedCFIdentity {
        async let emailTask = fetchUserEmail(bearerToken: bearerToken)
        async let accountsTask = fetchAccounts(bearerToken: bearerToken)
        let (email, accounts) = await (emailTask, accountsTask)
        return ResolvedCFIdentity(email: email, accounts: accounts)
    }

    public func resolveCloudflaredIdentity(
        parsedCert: ParsedCloudflaredCert,
        knownAccounts: [CloudflareAccountRef]
    ) async -> ResolvedCloudflaredIdentity {
        var accountName = parsedCert.accountID.flatMap { id in
            knownAccounts.first(where: { $0.id == id })?.name
        }
        var zoneName: String?

        if let token = parsedCert.apiToken, !token.isEmpty {
            if let zoneID = parsedCert.zoneID, !zoneID.isEmpty {
                let zoneResult = await fetchZoneDetails(zoneID: zoneID, bearerToken: token)
                if let fetchedZone = zoneResult.zoneName {
                    zoneName = fetchedZone
                }
                if accountName == nil, let fetchedAccount = zoneResult.accountName {
                    accountName = fetchedAccount
                }
            }

            if accountName == nil, let accountID = parsedCert.accountID, !accountID.isEmpty {
                accountName = await fetchAccountName(accountID: accountID, bearerToken: token)
            }
        }

        return ResolvedCloudflaredIdentity(accountName: accountName, zoneName: zoneName)
    }

    private func fetchUserEmail(bearerToken: String) async -> String? {
        guard let json = await performGET(path: "/user", bearerToken: bearerToken),
              let result = json["result"] as? [String: Any],
              let email = result["email"] as? String,
              !email.isEmpty else {
            return nil
        }
        return email
    }

    private func fetchAccounts(bearerToken: String) async -> [CloudflareAccountRef] {
        guard let json = await performGET(path: "/accounts?per_page=50", bearerToken: bearerToken),
              let items = json["result"] as? [[String: Any]] else {
            return []
        }
        return items.compactMap { item in
            guard let id = item["id"] as? String,
                  let name = item["name"] as? String,
                  !id.isEmpty else {
                return nil
            }
            return CloudflareAccountRef(id: id, name: name)
        }
    }

    private func fetchZoneDetails(zoneID: String, bearerToken: String) async -> (zoneName: String?, accountName: String?) {
        guard let json = await performGET(path: "/zones/\(zoneID)", bearerToken: bearerToken),
              let result = json["result"] as? [String: Any] else {
            return (nil, nil)
        }
        let zoneName = result["name"] as? String
        let accountDict = result["account"] as? [String: Any]
        let accountName = accountDict?["name"] as? String
        return (zoneName, accountName)
    }

    private func fetchAccountName(accountID: String, bearerToken: String) async -> String? {
        guard let json = await performGET(path: "/accounts/\(accountID)", bearerToken: bearerToken),
              let result = json["result"] as? [String: Any],
              let name = result["name"] as? String,
              !name.isEmpty else {
            return nil
        }
        return name
    }

    private func performGET(path: String, bearerToken: String) async -> [String: Any]? {
        guard let url = URL(string: baseURL.absoluteString + path) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["success"] as? Bool) != false else {
                return nil
            }
            return json
        } catch {
            return nil
        }
    }
}
