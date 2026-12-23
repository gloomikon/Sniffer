import CryptoKit
import Foundation
import SnifferRules

/// One finished request of a phone recording.
public struct LinkExchange: Codable, Sendable, Hashable {
    public struct Field: Codable, Sendable, Hashable {
        public var name: String
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    /// Unique together with `id`: exchange ids start over in every recording.
    public var recording: String
    public var id: Int
    public var startedAt: Date
    public var method: String
    public var url: String
    public var status: Int?
    public var failure: String?
    public var duration: Double?
    public var rewrites: [String]
    /// An agent's script saw this request's real values and could have copied them anywhere in it.
    public var touchedByAgent: Bool
    public var requestHeaders: [Field]
    public var responseHeaders: [Field]
    /// Captured bytes; `…Size` is the size on the wire, bigger when the capture was cut.
    public var requestBody: Data
    public var requestSize: Int
    public var responseBody: Data
    public var responseSize: Int

    public init(
        recording: String, id: Int, startedAt: Date, method: String, url: String, status: Int?, failure: String?,
        duration: Double?, rewrites: [String], touchedByAgent: Bool, requestHeaders: [Field], responseHeaders: [Field],
        requestBody: Data, requestSize: Int, responseBody: Data, responseSize: Int
    ) {
        self.recording = recording
        self.id = id
        self.startedAt = startedAt
        self.method = method
        self.url = url
        self.status = status
        self.failure = failure
        self.duration = duration
        self.rewrites = rewrites
        self.touchedByAgent = touchedByAgent
        self.requestHeaders = requestHeaders
        self.responseHeaders = responseHeaders
        self.requestBody = requestBody
        self.requestSize = requestSize
        self.responseBody = responseBody
        self.responseSize = responseSize
    }
}

/// A rewrite made by an agent, with everything needed to store it on the other side.
public struct LinkRule: Codable, Sendable, Hashable {
    public var folder: String
    public var rule: Rule
    public var content: Data

    public init(folder: String, rule: Rule, content: Data) {
        self.folder = folder
        self.rule = rule
        self.content = content
    }

    /// Changes when anything but the switch does: file names, order and dates differ between the two stores.
    public var fingerprint: String {
        var hash = SHA256()
        func add(_ data: Data) {
            withUnsafeBytes(of: UInt64(data.count).littleEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: data)
        }
        for text in [folder, rule.name, rule.kind.rawValue, rule.method ?? "", rule.pattern, rule.patternKind.rawValue] { add(Data(text.utf8)) }
        if let config = rule.mapLocal {
            add(Data("\(config.status) \(config.delayMs ?? 0)".utf8))
            for header in config.headers {
                add(Data(header.name.utf8))
                add(Data(header.value.utf8))
            }
        }
        add(content)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public struct LinkVersion: Codable, Sendable, Hashable {
    public var fingerprint: String
    public var enabled: Bool

    public init(_ rule: LinkRule) {
        fingerprint = rule.fingerprint
        enabled = rule.rule.enabled
    }
}

/// An agent's edit on its way to the phone.
public struct LinkEdit: Codable, Sendable, Hashable {
    public enum Change: Codable, Sendable, Hashable {
        case put(LinkRule)
        case delete
    }

    public var id: String
    public var change: Change
    /// The phone's version the edit started from, nil for a new rule. What the owner changed on the phone since then stays.
    public var base: LinkVersion?

    public init(id: String, change: Change, base: LinkVersion?) {
        self.id = id
        self.change = change
        self.base = base
    }
}

public enum LinkMessage: Codable, Sendable, Hashable {
    // MARK: Phone to Mac

    /// First message. `recording` is what the phone is about to send traffic of.
    case hello(device: String, recording: String?)
    case exchange(LinkExchange)
    /// Connections to hosts that stay encrypted, with their count so far.
    case encrypted(recording: String, hosts: [String: Int])
    /// All agent-made rewrites on the phone and the domains it decrypts. Sent by the app after connecting and whenever they change.
    /// `mayEnable`: the owner lets agents switch rewrites on.
    case rules([LinkRule], decrypted: [String], mayEnable: Bool)
    /// The answer to `edits`: ids that are now stored on the phone, and why others were refused.
    case edited(done: [String], refused: [String: String])

    // MARK: Mac to phone

    /// Requests of `recording` the Mac already has.
    case have(recording: String, ids: [Int])
    case edits([LinkEdit])
}
