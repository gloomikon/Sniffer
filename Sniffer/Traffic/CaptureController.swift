import Foundation
import Observation
import SnifferCore

/// Owns the proxy server and feeds its events into the store.
@Observable
final class CaptureController {
    enum Status: Equatable {
        case stopped
        case listening(port: Int)
        case failed(String)
    }

    let store = TrafficStore()
    private(set) var status = Status.stopped
    /// Paused: the proxy keeps forwarding, but new requests are not added to the list.
    /// Requests already in the list still get their responses.
    var isRecording = true

    private let feed = TrafficFeed()
    private var server: ProxyServer?
    private var drainTask: Task<Void, Never>?
    /// Applied to the proxy now and on every start.
    private var interception = ProxyServer.Interception()

    var port: Int? {
        if case .listening(let port) = status { return port }
        return nil
    }

    var isListening: Bool { port != nil }

    func setInterception(_ change: (inout ProxyServer.Interception) -> Void) {
        change(&interception)
        server?.setInterception(interception)
    }

    func start(port: Int = ProxyServer.defaultPort) async {
        guard server == nil else { return }
        let feed = feed
        _ = feed.drain()
        store.reset()
        let server = ProxyServer(port: port, resolvesClients: true) { feed.push($0) }
        server.setInterception(interception)
        do {
            try await server.start()
            self.server = server
            status = .listening(port: server.boundPort ?? port)
            startDraining()
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func stop() async {
        drainTask?.cancel()
        drainTask = nil
        await server?.stop()
        server = nil
        store.apply(recorded(feed.drain()))
        skippedIDs = []
        status = .stopped
    }

    /// Requests that started while paused: their later updates must not add them after Resume.
    private var skippedIDs = Set<Int>()

    private func recorded(_ batch: [Exchange]) -> [Exchange] {
        guard !isRecording || !skippedIDs.isEmpty else { return batch }
        return batch.filter { exchange in
            if skippedIDs.contains(exchange.id) {
                if exchange.state != .active { skippedIDs.remove(exchange.id) }
                return false
            }
            guard !isRecording, store.exchange(id: exchange.id) == nil else { return true }
            if exchange.state == .active { skippedIDs.insert(exchange.id) }
            return false
        }
    }

    /// Batches UI updates: at most ~10 per second however busy the proxy is.
    private func startDraining() {
        drainTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { return }
                self.store.apply(self.recorded(self.feed.drain()))
            }
        }
    }
}
