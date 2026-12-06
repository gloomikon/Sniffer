import Foundation
import Testing
@testable import SnifferCore

struct DecodePolicyTests {
    @Test func listedHostsOnly() {
        let policy = DecodePolicy(hosts: ["api.example.com", "*.vercel.app"])
        #expect(policy.shouldDecode("api.example.com"))
        #expect(policy.shouldDecode("API.example.com"))
        #expect(!policy.shouldDecode("www.example.com"))
        #expect(policy.shouldDecode("sprava-web.vercel.app"))
        #expect(policy.shouldDecode("vercel.app"))
        #expect(!policy.shouldDecode("notvercel.app"))
    }

    @Test func decodeAllKeepsAppleOut() {
        let policy = DecodePolicy(decodeAll: true)
        #expect(policy.shouldDecode("firestore.googleapis.com"))
        #expect(!policy.shouldDecode("gateway.icloud.com"))
        #expect(!policy.shouldDecode("apple.com"))
    }
}

struct DecodePolicyAppTests {
    private func client(bundle: String?, path: String, device: String? = nil) -> Client {
        Client(pid: 1, name: "Plantzam", device: device, bundleIdentifier: bundle, executablePath: path)
    }

    @Test func listedAppDecodesEveryHost() {
        let policy = DecodePolicy(apps: ["com.example.plantzam"])
        let app = client(bundle: "com.example.plantzam", path: "/x/Plantzam.app/Plantzam", device: "iPhone 17")
        #expect(policy.shouldDecode(host: "api.plantzam.com", client: app))
        #expect(policy.shouldDecode(host: "firestore.googleapis.com", client: app))
        #expect(!policy.shouldDecode(host: "api.plantzam.com", client: nil))
        #expect(!policy.shouldDecode("api.plantzam.com"))
        #expect(!policy.shouldDecode(host: "api.plantzam.com", client: client(bundle: "com.other", path: "/y")))
    }

    @Test func simulatorAppMatchesOnEverySimulator() {
        let policy = DecodePolicy(apps: ["com.example.plantzam"])
        let onA = client(bundle: "com.example.plantzam", path: "/Devices/A/Plantzam.app/Plantzam", device: "iPhone 17")
        let onB = client(bundle: "com.example.plantzam", path: "/Devices/B/Plantzam.app/Plantzam", device: "iPad Air")
        #expect(onA.decodeKey == onB.decodeKey)
        #expect(policy.shouldDecode(host: "a.com", client: onB))
        #expect(onB.appName == "Plantzam")
    }

    @Test func processOutsideABundleIsKeyedByPath() {
        let tool = client(bundle: nil, path: "/usr/bin/curl")
        #expect(tool.decodeKey == "/usr/bin/curl")
        #expect(DecodePolicy(apps: ["/usr/bin/curl"]).shouldDecode(host: "a.com", client: tool))
        #expect(client(bundle: "", path: "/usr/bin/curl").decodeKey == "/usr/bin/curl")
    }

    @Test func excludedHostWinsOverApp() {
        let policy = DecodePolicy(apps: ["com.example.plantzam"])
        let app = client(bundle: "com.example.plantzam", path: "/x")
        #expect(!policy.shouldDecode(host: "gateway.icloud.com", client: app))
        #expect(!DecodePolicy(decodeAll: true, apps: ["com.example.plantzam"]).shouldDecode(host: "apple.com", client: app))
        // A fully qualified name with a trailing dot is still excluded.
        #expect(!policy.shouldDecode(host: "gateway.icloud.com.", client: app))
        #expect(!DecodePolicy(decodeAll: true).shouldDecode("Apple.COM."))
    }

    @Test func listedHostsStillWorkWithAClient() {
        let policy = DecodePolicy(hosts: ["*.vercel.app"])
        #expect(policy.shouldDecode(host: "sprava-web.vercel.app", client: client(bundle: "com.other", path: "/y")))
    }

    @Test func dependsOnClientOnlyWhenItCanChangeTheDecision() {
        #expect(!DecodePolicy().decisionDependsOnClient(host: "a.com"))
        let policy = DecodePolicy(hosts: ["listed.com"], apps: ["com.example.plantzam"])
        #expect(policy.decisionDependsOnClient(host: "a.com"))
        #expect(!policy.decisionDependsOnClient(host: "listed.com"))
        #expect(!policy.decisionDependsOnClient(host: "apple.com"))
    }

    @Test func oldSavedPolicyDecodesWithoutApps() throws {
        let json = #"{"decodeAll":false,"hosts":["api.example.com"],"excluded":["*.apple.com"]}"#
        let policy = try JSONDecoder().decode(DecodePolicy.self, from: Data(json.utf8))
        #expect(policy.apps == [])
        #expect(policy.hosts == ["api.example.com"])
        #expect(policy.excluded == ["*.apple.com"])
    }

    @Test func appsSurviveARoundTrip() throws {
        let policy = DecodePolicy(hosts: ["a.com"], apps: ["com.example.plantzam", "/usr/bin/curl"])
        let decoded = try JSONDecoder().decode(DecodePolicy.self, from: JSONEncoder().encode(policy))
        #expect(decoded == policy)
    }
}
