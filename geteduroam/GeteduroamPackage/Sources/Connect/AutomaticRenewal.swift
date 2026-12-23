#if os(macOS)
import ComposableArchitecture
import EAPConfigurator
import Foundation
import Models
import NotificationClient
import OSLog
@preconcurrency import XMLCoder

extension Logger {
    static let renewal = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Connect", category: "renewal")
}

/// Renews the client certificate before it expires, without the user having to log in again.
///
/// This is only available when the app configures the network directly (see `ConfigurationMethod`) and the organization hands out a refresh token.
/// When the network is configured the refresh token is stored in the keychain. A run of the app with the `--renew` argument, started daily by a LaunchAgent,
/// uses it to request a new certificate once the current one is about to expire.
public enum AutomaticRenewal {
    
    /// Key in the user defaults to turn automatic renewal off, e.g. with a managed preference. It is on by default.
    public static let userDefaultsKey = "AutomaticRenewal"
    
    static let recordKey = "AutomaticRenewalRecord"
    
    /// What is needed to renew, apart from the refresh token which is kept in the keychain
    struct Record: Codable, Equatable {
        var tokenEndpoint: URL
        var eapConfigEndpoint: URL
        var clientId: String
        var organizationId: String
        var organizationURLString: String?
        var profileId: String
        var issuedAt: Date
        var validUntil: Date
        
        /// Renew during the last third of the validity, but not earlier than 30 days and not later than 1 day before expiration.
        /// For anything valid longer than 15 days that is before the user gets the reminder to renew, 5 days before expiration.
        func shouldRenew(at date: Date) -> Bool {
            let day: TimeInterval = 24 * 60 * 60
            let lifetime = validUntil.timeIntervalSince(issuedAt)
            let leadTime = min(30 * day, max(lifetime / 3, day))
            return validUntil.timeIntervalSince(date) <= leadTime
        }
    }
    
    enum RenewalError: Error {
        /// The server doesn't accept the refresh token (anymore), the user has to log in again
        case refreshRejected(Int)
        case requestFailed(Int)
        case noValidProviderFound
    }
    
    struct TokenResponse: Decodable {
        let accessToken: String
        let refreshToken: String?
        
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
        }
    }
    
    public static var isEnabled: Bool {
        guard ConfigurationMethod.current == .direct else {
            return false
        }
        return UserDefaults.standard.object(forKey: userDefaultsKey) as? Bool ?? true
    }
    
    // MARK: - Storing what is needed to renew
    
    /// Call after the network was configured. Stores what is needed to renew later on, or removes what was stored before if renewal isn't possible for this configuration.
    static func store(refreshToken: String?, tokenEndpoint: URL?, eapConfigEndpoint: URL?, clientId: String?, organizationId: String, organizationURLString: String?, profileId: String, validUntil: Date?, now: Date) {
        guard isEnabled, let refreshToken, !refreshToken.isEmpty, let tokenEndpoint, let eapConfigEndpoint, let clientId, let validUntil else {
            Logger.renewal.info("Automatic renewal not available for this configuration")
            clear()
            return
        }
        guard RefreshTokenStore.save(refreshToken) else {
            Logger.renewal.error("Unable to store refresh token")
            clear()
            return
        }
        save(Record(tokenEndpoint: tokenEndpoint, eapConfigEndpoint: eapConfigEndpoint, clientId: clientId, organizationId: organizationId, organizationURLString: organizationURLString, profileId: profileId, issuedAt: now, validUntil: validUntil))
        Logger.renewal.info("Stored information for automatic renewal")
    }
    
    static func clear() {
        RefreshTokenStore.delete()
        UserDefaults.standard.removeObject(forKey: recordKey)
    }
    
    private static func save(_ record: Record) {
        guard let data = try? JSONEncoder().encode(record) else {
            return
        }
        UserDefaults.standard.set(data, forKey: recordKey)
    }
    
    private static func loadRecord() -> Record? {
        guard let data = UserDefaults.standard.data(forKey: recordKey) else {
            return nil
        }
        return try? JSONDecoder().decode(Record.self, from: data)
    }
    
    // MARK: - Renewing
    
    /// Renews the certificate if it is about to expire.
    /// - Returns: False if renewing was needed but failed
    public static func run() async -> Bool {
        guard isEnabled else {
            Logger.renewal.info("Automatic renewal is not enabled")
            return true
        }
        guard let record = loadRecord(), let refreshToken = RefreshTokenStore.load() else {
            Logger.renewal.info("Nothing to renew")
            return true
        }
        let now = Date()
        guard record.shouldRenew(at: now) else {
            Logger.renewal.info("No need to renew yet")
            return true
        }
        
        do {
            Logger.renewal.info("Renewing network access")
            let accessToken = try await refreshAccessToken(record: record, refreshToken: refreshToken)
            let provider = try await fetchProvider(record: record, accessToken: accessToken, now: now)
            
            @Dependency(\.eapClient) var eapClient
            _ = try await eapClient.configure(provider, nil, false, nil, nil)
            
            guard let validUntil = provider.validUntil else {
                // Without knowing how long the new certificate is valid we can't plan the next renewal
                UserDefaults.standard.removeObject(forKey: recordKey)
                return true
            }
            
            var renewedRecord = record
            renewedRecord.issuedAt = now
            renewedRecord.validUntil = validUntil
            save(renewedRecord)
            
            updateConfiguredConnection(validUntil: validUntil, providerInfo: provider.providerInfo)
            
            do {
                @Dependency(\.notificationClient) var notificationClient
                try await notificationClient.scheduleRenewReminder(validUntil: validUntil, organizationId: record.organizationId, organizationURLString: record.organizationURLString, profileId: record.profileId)
            } catch {
                Logger.renewal.error("Unable to schedule renew reminder: \(error.localizedDescription)")
            }
            
            Logger.renewal.info("Renewed network access")
            return true
        } catch let RenewalError.refreshRejected(statusCode) {
            // Trying again won't help, the reminder will ask the user to log in again
            Logger.renewal.error("Refresh token was rejected (\(statusCode)), automatic renewal stopped")
            clear()
            return false
        } catch {
            Logger.renewal.error("Unable to renew network access: \(error.localizedDescription)")
            return false
        }
    }
    
    private static func refreshAccessToken(record: Record, refreshToken: String) async throws -> String {
        @Dependency(\.urlSession) var urlSession
        
        var request = URLRequest(url: record.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = formEncoded([
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", record.clientId)
        ])
        
        let (data, response) = try await urlSession.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(statusCode) else {
            if statusCode == 400 || statusCode == 401 {
                throw RenewalError.refreshRejected(statusCode)
            }
            throw RenewalError.requestFailed(statusCode)
        }
        
        let tokenResponse = try JSONDecoder().decode(TokenResponse.self, from: data)
        // The server may hand out a new refresh token with each use, in which case the old one is no longer valid
        if let newRefreshToken = tokenResponse.refreshToken, !newRefreshToken.isEmpty, newRefreshToken != refreshToken {
            if !RefreshTokenStore.save(newRefreshToken) {
                Logger.renewal.error("Unable to store new refresh token")
            }
        }
        return tokenResponse.accessToken
    }
    
    private static func fetchProvider(record: Record, accessToken: String, now: Date) async throws -> EAPIdentityProvider {
        @Dependency(\.urlSession) var urlSession
        
        var request = URLRequest(url: record.eapConfigEndpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        
        let (data, response) = try await urlSession.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(statusCode) else {
            throw RenewalError.requestFailed(statusCode)
        }
        
        let decoder = XMLDecoder()
        decoder.shouldProcessNamespaces = true
        decoder.dateDecodingStrategy = .iso8601
        let providerList = try decoder.decode(EAPIdentityProviderList.self, from: data)
        let firstValidProvider = providerList
            .providers
            .first(where: { ($0.validUntil?.timeIntervalSince(now) ?? 0) >= 0 })
        guard let firstValidProvider else {
            throw RenewalError.noValidProviderFound
        }
        return firstValidProvider
    }
    
    private static func formEncoded(_ parameters: [(String, String)]) -> Data {
        // Only unreserved characters are left as is, in particular + and / in tokens need to be escaped
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = parameters
            .map { name, value in
                let escapedName = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
                let escapedValue = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "\(escapedName)=\(escapedValue)"
            }
            .joined(separator: "&")
        return Data(body.utf8)
    }
    
    /// Updates what the app shows as the configured connection.
    ///
    /// This writes the file behind the shared `connection` value directly: the process exits right after renewing, before a change to the shared value would be saved.
    private static func updateConfiguredConnection(validUntil: Date, providerInfo: ProviderInfo?) {
        guard let connectionURL = URL.connection(),
              let currentData = try? Data(contentsOf: connectionURL),
              let current = try? JSONDecoder().decode(ConfiguredConnection.self, from: currentData)
        else {
            return
        }
        let updated = ConfiguredConnection(organizationType: current.organizationType, profileId: current.profileId, type: current.type, validUntil: validUntil, providerInfo: providerInfo ?? current.providerInfo)
        guard let updatedData = try? JSONEncoder().encode(updated) else {
            return
        }
        try? updatedData.write(to: connectionURL, options: .atomic)
    }
}

/// Keeps the refresh token in the keychain of the user
enum RefreshTokenStore {
    
    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "geteduroam") + ".renewal",
            kSecAttrAccount as String: "refresh-token"
        ]
    }
    
    static func save(_ refreshToken: String) -> Bool {
        delete()
        var attributes = baseQuery
        attributes[kSecValueData as String] = Data(refreshToken.utf8)
        attributes[kSecAttrLabel as String] = "Network access renewal"
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }
    
    static func load() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
    
    static func delete() {
        _ = SecItemDelete(baseQuery as CFDictionary)
    }
}
#endif
