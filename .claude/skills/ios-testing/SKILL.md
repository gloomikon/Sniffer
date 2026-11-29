---
name: ios-testing
description: iOS testing expert for unit tests, UI tests, and test-driven 
  development. Use when working with XCTest, Swift Testing, testing SwiftUI 
  views, or implementing test strategies.
---
# iOS Testing Expert

## IMPORTANT: Always prefer Swift Testing framework over XCTest

### Swift Testing (ALWAYS use for new tests)
- Use `import Testing` instead of `import XCTest`
- Use `@Test` attribute instead of `func testXxx()`
- Use `#expect(condition)` instead of `XCTAssertTrue`
- Use `#expect(a == b)` instead of `XCTAssertEqual`
- Use `#expect(throws: SomeError.self) { ... }` instead of `XCTAssertThrowsError`
- Use `@Suite` to group related tests
- Use `@Test("descriptive name")` for readable test names
- Use `@Test(.enabled(if: condition))` for conditional tests
- Use `@Test(arguments: [...])` for parameterized tests

### Example
```swift
import Testing

@Suite("Authentication Tests")
struct AuthenticationTests {
    @Test("Login succeeds with valid credentials")
    func loginSuccess() async throws {
        let service = AuthService()
        let result = try await service.login(email: "test@test.com", password: "pass")
        #expect(result.isAuthenticated)
    }
    
    @Test("Login fails with wrong password")
    func loginFailure() async throws {
        let service = AuthService()
        await #expect(throws: AuthError.invalidCredentials) {
            try await service.login(email: "test@test.com", password: "wrong")
        }
    }
    
    @Test("Validate email formats", arguments: [
        ("valid@email.com", true),
        ("invalid", false),
        ("@no-user.com", false),
    ])
    func emailValidation(email: String, isValid: Bool) {
        #expect(EmailValidator.isValid(email) == isValid)
    }
}
```

### When XCTest is still needed
- UI tests (XCUITest) — Swift Testing does not support UI testing yet
- Performance tests (`measure {}`)
- Existing test suites that are already in XCTest — don't rewrite unless asked

### Best Practices
- Test behavior, not implementation
- Use dependency injection for testability
- Mock external dependencies with protocols
- Use async/await in tests
- One assertion focus per test
- Descriptive test names via @Test("...")
