import Foundation
import Testing
@testable import SnifferRules

struct RedirectGuardTests {
    private let request = RuleRequest(method: "GET", url: "https://api.x.com/v1/me")

    private func elsewhere(_ name: String, _ value: String) -> Bool {
        RuleEngine.redirectsElsewhere(RuleResponse(status: 302, headers: [RuleHeader(name: name, value: value)]), from: request)
    }

    @Test func refreshWithoutURLEqualsIsParsed() {
        #expect(elsewhere("Refresh", "0;https://evil.example/?t=1"))
        #expect(elsewhere("Refresh", "0; url = //evil.example"))
        #expect(elsewhere("Refresh", "5, URL='https://evil.example'"))
        #expect(!elsewhere("Refresh", "5"))
        #expect(!elsewhere("Refresh", "0; url=/v1/login"))
    }

    @Test func tabsAndControlCharactersInLocation() {
        #expect(elsewhere("Location", "/\t/evil.example"))
        #expect(elsewhere("Location", "\u{1}//evil.example"))
        #expect(!elsewhere("Location", "/v1/login"))
        #expect(!elsewhere("Location", "https://api.x.com/v2"))
    }

    @Test func archivePathsCompareBytes() {
        #expect(throws: (any Error).self) { try ZipArchive.checkPath("/\u{301}etc/passwd") }
        #expect(throws: (any Error).self) { try ZipArchive.checkPath("a/../b") }
        #expect(throws: (any Error).self) { try ZipArchive.checkPath("~/x") }
        #expect(throws: Never.self) { try ZipArchive.checkPath("folder/rule.json") }
        #expect(!RuleStore.isSafeRelativePath("/\u{301}x"))
        #expect(!RuleStore.isSafeRelativePath("a/../../b"))
        #expect(RuleStore.isSafeRelativePath("bodies/a.json"))
    }
}
