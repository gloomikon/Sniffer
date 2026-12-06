import Testing
@testable import SnifferCore

@Test func versionIsSet() { #expect(!SnifferCore.version.isEmpty) }
