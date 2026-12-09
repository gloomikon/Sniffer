import AppKit
import Foundation
import Testing
@testable import Sniffer

@MainActor
struct TextSearchTests {
    @Test func findsEveryMatchIgnoringCase() {
        let found = TextSearch.ranges(of: "user", in: "User 🦔 user_id SUPERUSER")
        #expect(found.map(\.location) == [0, 8, 21])
        #expect(TextSearch.ranges(of: "aa", in: "aaaa").count == 2)
        #expect(TextSearch.ranges(of: "", in: "abc").isEmpty)
        #expect(TextSearch.ranges(of: "x", in: "").isEmpty)
        #expect(TextSearch.ranges(of: "a", in: "aaaaa", limit: 3).count == 3)
    }

    @Test func searchMovesWrapsAndFollowsNewText() async throws {
        let view = NSTextView(usingTextLayoutManager: false)
        let search = TextSearch()
        view.string = "a b a b a"
        search.attach(view, text: view.string)
        search.query = "a"
        try await until { search.count == 3 }
        search.previous()
        #expect(search.current == 2)
        search.next()
        #expect(search.current == 0)

        view.string = "a"
        search.attach(view, text: "a")
        search.next()   // the old ranges must not be used on the shorter text
        try await until { search.count == 1 }

        search.query = ""
        #expect(search.count == 0)
        search.next()
    }

    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done())
    }
}
