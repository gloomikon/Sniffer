import Foundation

// Root launch daemon: points the system web proxies at Sniffer and always puts them back.
// Runs from /Library/PrivilegedHelperTools, never from the app bundle.

umask(0o077)

let core = HelperCore(controller: ProxyController(
    backend: SystemConfigurationBackend(),
    store: SavedStateFileStore(url: URL(fileURLWithPath: HelperConstants.savedProxiesPath)),
    host: HelperConstants.proxyHost
))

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
