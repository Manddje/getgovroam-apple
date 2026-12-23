#if os(macOS)
import CoreWLAN
import Foundation
import Models
import OSLog
import Security

/// Configures a Mac for a network without installing a configuration profile.
///
/// The client certificate is imported into the default (login) keychain of the user and marked as the identity to use for the network.
/// That is the same thing macOS does itself when a user picks a certificate while joining an enterprise network, and it doesn't need administrator rights.
///
/// What this can't do is tell macOS which server to trust: there is no API for that outside of configuration profiles.
/// On managed Macs the Wi-Fi network and the trusted server certificate are expected to be provided by MDM,
/// otherwise macOS asks the user to verify the server certificate when first joining.
final class MacEAPConfigurator {
    
    /// The certificate of the identity this app imported last, so it can be cleaned up when it's replaced.
    static let importedCertificateKey = "ImportedClientCertificate"
    
    let defaults: UserDefaults
    
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }
    
    /// Configure the network for an Identity Provider
    /// - Parameters:
    ///   - identityProvider: The Identity Provider
    ///   - credentials: Credentials entered by user
    ///   - dryRun: If true only checks if information is complete without actually importing anything
    /// - Returns: Expected SSIDs for connection
    func configure(
        identityProvider: EAPIdentityProvider,
        credentials: Credentials? = nil,
        dryRun: Bool
    ) throws -> [String] {
        let name = identityProvider.providerInfo?.displayName?.localized() ?? "unnamed identity provider"
        Logger.eap.info("Started configuring for \(name) \(dryRun ? "with dry run" : "")")
        
        let ssids = identityProvider
            .credentialApplicability
            .IEEE80211
            .compactMap {
                $0.ssid
            }
        
        // Hotspot 2.0 can't be set up without a profile, so we need at least one SSID
        guard !ssids.isEmpty else {
            Logger.eap.error("configure: No SSID in configuration")
            throw EAPConfiguratorError.noOIDOrSSID
        }
        
        // Only EAP-TLS with a client certificate can be set up this way
        let clientSideCredential = identityProvider
            .authenticationMethods
            .methods
            .first(where: { $0.EAPMethod.type == 13 && $0.clientSideCredential?.clientCertificate != nil })?
            .clientSideCredential
        
        guard let clientSideCredential, let clientCertificate = clientSideCredential.clientCertificate else {
            Logger.eap.error("configure: No authentication method with a client certificate in configuration")
            throw EAPConfiguratorError.requiresProfile
        }
        
        guard clientCertificate.encoding == "base64",
              clientCertificate.format == "PKCS12",
              let pkcs12 = Data(base64Encoded: clientCertificate.value, options: .ignoreUnknownCharacters),
              !pkcs12.isEmpty
        else {
            throw EAPConfiguratorError.noValidClientCertificate
        }
        
        guard !dryRun else {
            Logger.eap.info("Finished configuring for \(name) with dry run")
            return ssids
        }
        
        let passphrase = clientSideCredential.passphrase ?? credentials?.password ?? ""
        
        Logger.eap.info("Importing client certificate")
        let identity = try importIdentity(pkcs12: pkcs12, passphrase: passphrase)
        
        for ssid in ssids {
            Logger.eap.info("Setting identity for network \(ssid)")
            try setIdentity(identity, forSSID: ssid)
        }
        
        // Only now that the new identity is in place, the one it replaces can go
        let importedCertificateData = certificateData(for: identity)
        if let previousCertificateData = defaults.data(forKey: Self.importedCertificateKey), previousCertificateData != importedCertificateData {
            Logger.eap.info("Removing previous client certificate")
            deleteIdentity(matching: previousCertificateData)
        }
        defaults.set(importedCertificateData, forKey: Self.importedCertificateKey)
        
        Logger.eap.info("Finished configuring for \(name)")
        return ssids
    }
    
    // MARK: - Keychain
    
    /// Import a PKCS12 into the default keychain of the user
    /// - Parameters:
    ///   - pkcs12: The PKCS12 data
    ///   - passphrase: Passphrase needed to decrypt the PKCS12
    /// - Returns: The imported identity
    private func importIdentity(pkcs12: Data, passphrase: String) throws -> SecIdentity {
        // On macOS this adds the identity to the default keychain, unlike on iOS where a separate SecItemAdd is needed
        let options = [kSecImportExportPassphrase as String: passphrase]
        var rawItems: CFArray?
        let status = SecPKCS12Import(pkcs12 as CFData, options as CFDictionary, &rawItems)
        guard status == errSecSuccess else {
            Logger.eap.error("importIdentity: SecPKCS12Import: \(String(status), privacy: .public)")
            throw EAPConfiguratorError.failedSecPKCS12Import(status)
        }
        let items = (rawItems as? [[String: Any]]) ?? []
        if items.count > 1 {
            Logger.eap.warning("importIdentity: SecPKCS12Import: more than one result - using only first one")
        }
        guard let value = items.first?[kSecImportItemIdentity as String] else {
            Logger.eap.error("importIdentity: SecPKCS12Import: no identity in result")
            throw EAPConfiguratorError.noValidClientCertificate
        }
        return value as! SecIdentity
    }
    
    /// Mark the identity as the one to authenticate with on the network with this SSID
    ///
    /// macOS stores this as an identity preference named `com.apple.network.eap.user.identity.wlan.ssid.<SSID>` in the keychain of the user.
    private func setIdentity(_ identity: SecIdentity, forSSID ssid: String) throws {
        let status = CWKeychainSetWiFiEAPIdentity(.user, Data(ssid.utf8), identity)
        guard status != errSecSuccess else {
            return
        }
        Logger.eap.warning("setIdentity: CWKeychainSetWiFiEAPIdentity: \(String(status), privacy: .public) - trying identity preference")
        
        let preferenceName = "com.apple.network.eap.user.identity.wlan.ssid.\(ssid)"
        let fallbackStatus = SecIdentitySetPreferred(identity, preferenceName as CFString, nil)
        guard fallbackStatus == errSecSuccess else {
            Logger.eap.error("setIdentity: SecIdentitySetPreferred: \(String(fallbackStatus), privacy: .public)")
            throw EAPConfiguratorError.cannotSetIdentity
        }
    }
    
    private func certificateData(for identity: SecIdentity) -> Data? {
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else {
            return nil
        }
        return SecCertificateCopyData(certificate) as Data
    }
    
    /// Remove the certificate and private key of an identity that was imported earlier. Failing to do so is not an error, it only leaves an unused certificate behind.
    private func deleteIdentity(matching previousCertificateData: Data) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnRef as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let identities = result as? [SecIdentity] else {
            Logger.eap.info("deleteIdentity: SecItemCopyMatching: \(String(status), privacy: .public)")
            return
        }
        
        for identity in identities where certificateData(for: identity) == previousCertificateData {
            var certificate: SecCertificate?
            var privateKey: SecKey?
            _ = SecIdentityCopyCertificate(identity, &certificate)
            _ = SecIdentityCopyPrivateKey(identity, &privateKey)
            
            // On macOS items are deleted by reference with kSecMatchItemList, kSecValueRef is for iOS
            if let privateKey {
                let keyQuery: [String: Any] = [
                    kSecClass as String: kSecClassKey,
                    kSecMatchItemList as String: [privateKey]
                ]
                let keyStatus = SecItemDelete(keyQuery as CFDictionary)
                Logger.eap.info("deleteIdentity: private key: \(String(keyStatus), privacy: .public)")
            }
            if let certificate {
                let certificateQuery: [String: Any] = [
                    kSecClass as String: kSecClassCertificate,
                    kSecMatchItemList as String: [certificate]
                ]
                let certificateStatus = SecItemDelete(certificateQuery as CFDictionary)
                Logger.eap.info("deleteIdentity: certificate: \(String(certificateStatus), privacy: .public)")
            }
        }
    }
}
#endif
