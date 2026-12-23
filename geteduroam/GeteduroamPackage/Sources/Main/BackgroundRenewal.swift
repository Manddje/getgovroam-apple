#if os(macOS)
import Connect
import Foundation

/// Lets the app renew the network access without showing itself, when started with the `--renew` argument by a LaunchAgent.
public enum BackgroundRenewal {
    
    public static let argument = "--renew"
    
    public static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(argument)
    }
    
    /// Renews if needed and exits the process. Call this before the app itself is started.
    public static func runAndExit() -> Never {
        // Never keep hanging around in the background
        DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
            exit(EXIT_FAILURE)
        }
        Task {
            let succeeded = await AutomaticRenewal.run()
            exit(succeeded ? EXIT_SUCCESS : EXIT_FAILURE)
        }
        dispatchMain()
    }
}
#endif
