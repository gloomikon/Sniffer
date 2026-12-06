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
