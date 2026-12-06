import Foundation

/// A request as rules see it: everything the client sent, body in full.
public struct InterceptedRequest: Sendable, Hashable {
    public var method: String
    public var url: String
    public var headers: [Header]
    public var body: Data

    public init(method: String, url: String, headers: [Header], body: Data) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

/// A response as rules see it. The proxy recomputes framing (Content-Length / chunked) itself.
public struct InterceptedResponse: Sendable, Hashable {
    public var status: Int
    public var headers: [Header]
    public var body: Data

    public init(status: Int, headers: [Header], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

public enum RequestDecision: Sendable {
    /// Send (the possibly changed) request upstream. `responseHooks` non-empty: buffer the response
    /// and pass it to `interceptResponse` before the client sees it.
    case forward(InterceptedRequest, responseHooks: [String], applied: [String])
    /// Answer without contacting the server.
    case respond(InterceptedResponse, applied: [String])
    /// Close the client connection without an answer (a Block List rule set to "drop").
    case drop(applied: [String])
}

/// Rewrites traffic (Map Local, scripts). Called off the event loop; may be slow.
public protocol TrafficInterceptor: Sendable {
    /// Fast check on the request line only: false skips buffering and the async round trip.
    func mightIntercept(method: String, url: String) -> Bool
    func interceptRequest(_ request: InterceptedRequest) async -> RequestDecision
    func interceptResponse(
        _ request: InterceptedRequest,
        _ response: InterceptedResponse,
        hooks: [String]
    ) async -> (InterceptedResponse, applied: [String])
}
