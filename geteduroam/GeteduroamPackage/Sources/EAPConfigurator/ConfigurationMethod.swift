import Dependencies
import Foundation

/// How the app applies the network settings to the device.
public enum ConfigurationMethod: String, Sendable {
    /// The app applies the settings itself.
    ///
    /// This is what always happens on iOS. On macOS it means the client certificate is stored in the keychain of the user and linked to the network,
    /// without installing a configuration profile. That works for standard users on managed Macs where installing profiles is not allowed.
    case direct
    
    /// macOS only: a configuration profile is downloaded and handed to System Settings for the user to install.
    case profile
}

extension ConfigurationMethod {
    /// Key in the user defaults that overrides the method, e.g. with a managed preference. Valid values are `direct` and `profile`.
    public static let userDefaultsKey = "ConfigurationMethod"
    
    /// The method that applies to this build of the app.
    ///
    /// On macOS the sandboxed (App Store) build uses a profile, as before. A build that isn't sandboxed configures the network directly.
    public static var current: ConfigurationMethod {
#if os(macOS)
        if let override = UserDefaults.standard.string(forKey: userDefaultsKey), let method = ConfigurationMethod(rawValue: override) {
            return method
        }
        let isSandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        return isSandboxed ? .profile : .direct
#else
        return .direct
#endif
    }
}

extension DependencyValues {
    public var configurationMethod: ConfigurationMethod {
        get { self[ConfigurationMethodKey.self] }
        set { self[ConfigurationMethodKey.self] = newValue }
    }
    
    public enum ConfigurationMethodKey: DependencyKey {
        public static var liveValue: ConfigurationMethod { .current }
        
        public static var testValue: ConfigurationMethod {
#if os(macOS)
            // Tests aren't sandboxed, keep them on the behaviour of the App Store build
            return .profile
#else
            return .direct
#endif
        }
    }
}
