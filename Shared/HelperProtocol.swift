import Foundation

/// Names and paths shared by the app and the privileged helper.
nonisolated enum HelperConstants {
    /// Bump when the XPC protocol or helper behaviour changes; the app reinstalls a helper that reports another version.
    static let version = "2"
    static let label = "com.gloomikon.sniffer.helper"
    static let machServiceName = "com.gloomikon.sniffer.helper"

    static let installedBinaryPath = "/Library/PrivilegedHelperTools/com.gloomikon.sniffer.helper"
    static let launchDaemonPlistPath = "/Library/LaunchDaemons/com.gloomikon.sniffer.helper.plist"
    static let supportDirectoryPath = "/Library/Application Support/Sniffer"
    static let savedProxiesPath = "/Library/Application Support/Sniffer/helper-saved-proxies.plist"
    static let allowedCallersPath = "/Library/Application Support/Sniffer/helper-allowed.plist"

    /// Where the helper binary and its launchd plist live inside the app bundle.
    static let bundleSubdirectory = "Contents/Library/LaunchServices"

    /// The only ports the helper points the system proxy at.
    static let allowedPorts = 1024...65535
    static let proxyHost = "127.0.0.1"
}

/// XPC interface of the root helper. Every call is checked against the pinned caller requirement.
/// Error replies carry a human-readable message; nil means success.
@objc nonisolated protocol SnifferHelperProtocol {
    func version(reply: @escaping @Sendable (String) -> Void)
    /// Saves the current proxy settings (first time only), then points web + secure web proxy of every enabled
    /// network service at 127.0.0.1:`port`. The caller must already listen on that port.
    func enableProxy(port: Int, reply: @escaping @Sendable (String?) -> Void)
    /// Restores the saved settings. No-op when nothing is saved.
    func disableProxy(reply: @escaping @Sendable (String?) -> Void)
    /// (proxy enabled by the helper, its port or 0, an enabled service uses a PAC file / auto-discovery).
    func status(reply: @escaping @Sendable (Bool, Int, Bool) -> Void)
    /// Restores settings, removes the helper's files and unloads it.
    func uninstall(reply: @escaping @Sendable (String?) -> Void)
}
