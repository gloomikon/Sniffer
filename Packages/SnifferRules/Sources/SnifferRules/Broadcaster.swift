import Foundation
import Synchronization

/// Fan-out of values to any number of `AsyncStream` subscribers.
final class Broadcaster<Value: Sendable>: Sendable {
    private let continuations = Mutex<[UUID: AsyncStream<Value>.Continuation]>([:])

    func stream(bufferingNewest limit: Int = 256) -> AsyncStream<Value> {
        let (stream, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingNewest(limit))
        let id = UUID()
        continuations.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.continuations.withLock { _ = $0.removeValue(forKey: id) }
        }
        return stream
    }

    func yield(_ value: Value) {
        let targets = continuations.withLock { Array($0.values) }
        for c in targets { c.yield(value) }
    }

    func finish() {
        let targets = continuations.withLock { dict in
            defer { dict.removeAll() }
            return Array(dict.values)
        }
        for c in targets { c.finish() }
    }
}
