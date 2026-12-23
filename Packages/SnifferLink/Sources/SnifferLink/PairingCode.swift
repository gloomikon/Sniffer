import Foundation
import Security

/// What the Mac shows as a QR code. Whoever has it can connect, so the Mac hides it once a phone is paired and
/// "Unpair" replaces the key.
public struct PairingCode: Codable, Sendable, Hashable {
    static let scheme = "sniffer-pair"
    static let version = "1"
    static let keyLength = 32

    /// Bonjour instance name: random, so the network learns nothing about the Mac.
    public let service: String
    public let key: Data
    /// Shown on the phone.
    public let macName: String

    public init(service: String, key: Data, macName: String) {
        self.service = service
        self.key = key
        self.macName = macName
    }

    public static func generate(macName: String) -> PairingCode {
        PairingCode(service: "sniffer-" + random(6).map { String(format: "%02x", $0) }.joined(), key: random(keyLength), macName: macName)
    }

    private static func random(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        // A guessable key would open the link to anyone nearby.
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { fatalError("No random numbers") }
        return Data(bytes)
    }

    public var text: String {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.version
        components.queryItems = [
            URLQueryItem(name: "s", value: service),
            URLQueryItem(name: "k", value: key.map { String(format: "%02x", $0) }.joined()),
            URLQueryItem(name: "n", value: macName),
        ]
        return components.string ?? ""
    }

    /// Nil for anything but a code made by `text`.
    public init?(text: String) {
        guard let components = URLComponents(string: text), components.scheme == Self.scheme, components.host == Self.version else { return nil }
        func item(_ name: String) -> String? { components.queryItems?.first { $0.name == name }?.value }
        guard let service = item("s"), !service.isEmpty, service.utf8.count <= 63,
              let digits = item("k").map({ $0.compactMap(\.hexDigitValue) }), digits.count == Self.keyLength * 2,
              digits.count == item("k")?.count else { return nil }
        let key = Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) })
        self.init(service: service, key: key, macName: String((item("n") ?? "Mac").prefix(80)))
    }
}
