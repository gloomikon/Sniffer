import Foundation

// Root launch daemon: points the system web proxies at Sniffer and always puts them back.
// Runs from /Library/PrivilegedHelperTools, never from the app bundle.

umask(0o077)

let core = HelperCore(controller: ProxyController(
    backend: SystemConfigurationBackend(),
    store: SavedStateFileStore(url: URL(fileURLWithPath: HelperConstants.savedProxiesPath)),
    host: HelperConstants.proxyHost
))

// Used by the app's admin-password removal script when the running helper can't be reached:
// put the saved proxy settings back synchronously, then exit 0 (restored or nothing saved) or 1 (failed).
if CommandLine.arguments.dropFirst().first == "--restore-and-exit" {
    exit(core.recoverAtLaunch() ? 0 : 1)
}

// Crash or reboot while enabled: restore before accepting anyone (RunAtLoad runs this at boot too).
core.recoverAtLaunch()

// launchctl bootout and shutdown send SIGTERM: restore first.
signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: core.queue)
termination.setEventHandler {
    core.restoreForTermination()
    exit(0)
}
termination.resume()

let delegate = HelperListenerDelegate(core: core)
let listener = NSXPCListener(machServiceName: HelperConstants.machServiceName)
listener.delegate = delegate
listener.resume()

dispatchMain()
