import Foundation
import Testing
@testable import SnifferRules

@Suite struct MatcherTests {
    private func m(_ pattern: String, _ kind: PatternKind = .wildcard, method: String? = nil) throws -> RuleMatcher {
        try RuleMatcher(pattern: pattern, kind: kind, method: method)
    }

    @Test func wildcardWithoutSchemeMatchesBothSchemesAndAnyQuery() throws {
        let p = try m("api.x.com/v1/*")
        #expect(p.matches(method: "GET", url: "https://api.x.com/v1/me"))
        #expect(p.matches(method: "GET", url: "http://api.x.com/v1/me?a=1&b=2"))
        #expect(p.matches(method: "GET", url: "https://api.x.com/v1/users/42/posts"))
        #expect(!p.matches(method: "GET", url: "https://api.x.com/v2/me"))
        #expect(!p.matches(method: "GET", url: "https://evil.com/api.x.com/v1/me"))
    }

    @Test func wildcardHostIsCaseInsensitivePathIsNot() throws {
        let p = try m("API.X.com/v1/me")
        #expect(p.matches(method: "GET", url: "https://api.X.COM/v1/me"))
        #expect(!p.matches(method: "GET", url: "https://api.x.com/V1/ME"))
    }

    @Test func wildcardQuestionMarkAndScheme() throws {
        let p = try m("https://api.x.com/v?/me")
        #expect(p.matches(method: "GET", url: "https://api.x.com/v1/me"))
        #expect(p.matches(method: "GET", url: "https://api.x.com:443/v2/me?x=1"))
        #expect(!p.matches(method: "GET", url: "http://api.x.com/v1/me"))
        #expect(!p.matches(method: "GET", url: "https://api.x.com/v10/me"))
    }

    @Test func wildcardWithQueryMatchesQuery() throws {
        let p = try m("api.x.com/search?q=cats*")
        #expect(p.matches(method: "GET", url: "https://api.x.com/search?q=cats&page=2"))
        #expect(!p.matches(method: "GET", url: "https://api.x.com/search?q=dogs"))
        #expect(!p.matches(method: "GET", url: "https://api.x.com/search"))
    }

    @Test func wildcardHostOnlyAndHostWildcard() throws {
        #expect(try m("api.x.com").matches(method: "GET", url: "https://api.x.com/"))
        #expect(try m("api.x.com").matches(method: "GET", url: "https://api.x.com"))
        #expect(try m("*.x.com/*").matches(method: "GET", url: "https://cdn.x.com/a.png"))
        #expect(try m("*").matches(method: "GET", url: "https://anything.org/x?y=1"))
    }

    @Test func regexMatchesFullURL() throws {
        let p = try m(#"^https://api\.x\.com/v1/users/\d+$"#, .regex)
        #expect(p.matches(method: "GET", url: "https://api.x.com/v1/users/42"))
        #expect(!p.matches(method: "GET", url: "https://api.x.com/v1/users/abc"))
        #expect(try m("profile", .regex).matches(method: "PATCH", url: "https://a.com/v1/profile?x=1"))
        #expect(throws: RuleMatcher.MatcherError.self) { try m("([", .regex) }
    }

    @Test func methodFilterIsCaseInsensitiveAndOptional() throws {
        let patch = try m("a.com/*", method: "patch")
        #expect(patch.matches(method: "PATCH", url: "https://a.com/profile"))
        #expect(!patch.matches(method: "GET", url: "https://a.com/profile"))
        #expect(try m("a.com/*", method: "*").matches(method: "DELETE", url: "https://a.com/x"))
        #expect(try m("a.com/*", method: "").matches(method: "DELETE", url: "https://a.com/x"))
    }
}
