import Testing
@testable import SnifferCore

struct HeaderValidationTests {
    @Test func rejectsLineBreaksInValues() {
        #expect(ProxyConnectionHandler.isValidHeader(name: "X-Test", value: "plain value"))
        // "\r\n" is one Swift Character: the check must look at scalars.
        #expect(!ProxyConnectionHandler.isValidHeader(name: "X-Test", value: "a\r\nInjected: yes"))
        #expect(!ProxyConnectionHandler.isValidHeader(name: "X-Test", value: "a\nb"))
        #expect(!ProxyConnectionHandler.isValidHeader(name: "X-Test", value: "a\rb"))
        #expect(!ProxyConnectionHandler.isValidHeader(name: "X-Test", value: "a\u{0}b"))
    }

    @Test func rejectsBadNames() {
        #expect(!ProxyConnectionHandler.isValidHeader(name: "", value: "x"))
        #expect(!ProxyConnectionHandler.isValidHeader(name: "Bad Name", value: "x"))
        #expect(!ProxyConnectionHandler.isValidHeader(name: "X\r\nY", value: "x"))
    }
}
