import Foundation

extension FileManager {
    /// The directory for files this app caches.
    ///
    /// A sandboxed app has a caches directory of its own. A Mac app that isn't sandboxed shares `~/Library/Caches` with all other apps
    /// and therefore gets a subdirectory named after its bundle identifier.
    public var appCachesDirectoryURL: URL? {
        guard let directoryURL = urls(for: .cachesDirectory, in: .userDomainMask).last else {
            return nil
        }
#if os(macOS)
        let isSandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        if !isSandboxed, let bundleIdentifier = Bundle.main.bundleIdentifier {
            let appDirectoryURL = directoryURL.appendingPathComponent(bundleIdentifier, isDirectory: true)
            try? createDirectory(at: appDirectoryURL, withIntermediateDirectories: true)
            return appDirectoryURL
        }
#endif
        return directoryURL
    }
}
