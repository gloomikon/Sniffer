import Foundation
import Testing
@testable import SnifferControl

@Suite("SecretMasker")
struct SecretMaskerTests {
    let masker = SecretMasker.standard
    let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.c2lnbmF0dXJlLXZhbHVl"

    @Test func maskFormatKeepsLengthHint() {
        #expect(SecretMasker.mask("abcde") == "•••• (masked, 5 chars)")
        #expect(SecretMasker.isMasked(SecretMasker.mask("x")))
    }

    @Test func authorizationKeepsScheme() {
        #expect(masker.maskHeaderValue(name: "Authorization", value: "Bearer abc123") == "Bearer •••• (masked, 6 chars)")
        #expect(masker.maskHeaderValue(name: "proxy-authorization", value: "Basic dXNlcjpwYXNz") == "Basic •••• (masked, 12 chars)")
        #expect(masker.maskHeaderValue(name: "Authorization", value: "rawtoken") == "•••• (masked, 8 chars)")
    }

    @Test func cookiesKeepNamesAndAttributes() {
        #expect(masker.maskHeaderValue(name: "Cookie", value: "sid=abc; theme=dark")
            == "sid=•••• (masked, 3 chars); theme=•••• (masked, 4 chars)")
        #expect(masker.maskHeaderValue(name: "Set-Cookie", value: "session=xyz123; Path=/; HttpOnly")
            == "session=•••• (masked, 6 chars); Path=/; HttpOnly")
    }

    @Test func sensitiveHeaderNames() {
        let headers = [
            HTTPHeader(name: "X-Api-Key", value: "k1"),
            HTTPHeader(name: "X-CSRF-Token", value: "t1"),
            HTTPHeader(name: "X-Client-Secret", value: "s1"),
            HTTPHeader(name: "Content-Type", value: "application/json"),
            HTTPHeader(name: "X-Trace", value: "Bearer \(jwt)"),
        ]
        let masked = masker.maskHeaders(headers)
        #expect(masked[0].value == "•••• (masked, 2 chars)")
        #expect(masked[1].value == "•••• (masked, 2 chars)")
        #expect(masked[2].value == "•••• (masked, 2 chars)")
        #expect(masked[3].value == "application/json")
        #expect(masked[4].value == "Bearer •••• (masked, \(jwt.count) chars)")
        #expect(masked.map(\.name) == headers.map(\.name))
    }

    @Test func fieldNames() {
        for name in ["access_token", "refresh_token", "refreshToken", "id_token", "token", "password", "secret",
                     "api_key", "apiKey", "key", "session", "jwt", "csrfToken", "client_secret", "newPassword", "X-API-KEY"] {
            #expect(masker.isSensitiveFieldName(name), "\(name) should be sensitive")
        }
        for name in ["page", "keyboard", "user", "tokens_count_x", "id", "keys_total"] {
            #expect(!masker.isSensitiveFieldName(name), "\(name) should not be sensitive")
        }
        #expect(SecretMasker(extraSensitiveNames: ["deviceId"]).isSensitiveFieldName("device_id"))
    }

    @Test func queryParameters() {
        let url = "https://api.example.com/v1/me?page=2&access_token=abc&refreshToken=xyz1&api%5Fkey=k&flag#frag"
        #expect(masker.maskURL(url)
            == "https://api.example.com/v1/me?page=2&access_token=•••• (masked, 3 chars)&refreshToken=•••• (masked, 4 chars)&api%5Fkey=•••• (masked, 1 chars)&flag#frag")
    }

    @Test func urlUserInfo() {
        #expect(masker.maskURL("https://user:pa55@example.com/path?q=1") == "https://•••• (masked, 9 chars)@example.com/path?q=1")
        // An @ after the authority is not userinfo.
        #expect(masker.maskURL("https://example.com/users/@me") == "https://example.com/users/@me")
        #expect(masker.maskURL("https://example.com/") == "https://example.com/")
    }

    @Test func jwtInURLPath() {
        #expect(masker.maskURL("https://example.com/verify/\(jwt)") == "https://example.com/verify/•••• (masked, \(jwt.count) chars)")
    }

    @Test func nestedJSON() throws {
        let body = """
        {"user":{"name":"Ann","refreshToken":"r-123"},"items":[{"token":"t1","n":1}],
         "session":{"id":"abc","active":true},"password":1234,"note":"\(jwt)","count":3}
        """
        let masked = try #require(masker.maskJSON(body))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(masked.utf8)) as? [String: Any])
        let user = try #require(object["user"] as? [String: Any])
        #expect(user["name"] as? String == "Ann")
        #expect(user["refreshToken"] as? String == "•••• (masked, 5 chars)")
        let items = try #require(object["items"] as? [[String: Any]])
        #expect(items[0]["token"] as? String == "•••• (masked, 2 chars)")
        #expect(items[0]["n"] as? Int == 1)
        let session = try #require(object["session"] as? [String: Any])
        #expect(session["id"] as? String == "•••• (masked, 3 chars)")
        #expect(session["active"] as? Bool == true)
        #expect(object["password"] as? String == "•••• (masked, 4 chars)")
        #expect(object["note"] as? String == "•••• (masked, \(jwt.count) chars)")
        #expect(object["count"] as? Int == 3)
        #expect(!masked.contains("r-123"))
    }

    @Test func jsonValueMasking() {
        let value: JSONValue = ["a": ["access_token": "zzz", "list": [["key": 42]]], "ok": "fine"]
        let masked = masker.maskJSON(value)
        #expect(masked == ["a": ["access_token": "•••• (masked, 3 chars)", "list": [["key": "•••• (masked, 2 chars)"]]], "ok": "fine"])
    }

    @Test func jwtInPlainText() {
        let text = "Your token is \(jwt). Use it once."
        #expect(masker.maskBody(text, contentType: "text/plain") == "Your token is •••• (masked, \(jwt.count) chars). Use it once.")
        #expect(masker.maskText("no secrets here") == "no secrets here")
    }

    @Test func formBody() {
        #expect(masker.maskBody("username=ann&password=hunter2", contentType: "application/x-www-form-urlencoded")
            == "username=ann&password=•••• (masked, 7 chars)")
    }

    @Test func nonJSONBraceTextStillGetsJWTMasking() {
        let text = "{not json \(jwt)}"
        #expect(masker.maskBody(text, contentType: nil) == "{not json •••• (masked, \(jwt.count) chars)}")
    }

    @Test func requestDetailMasksEverything() {
        let summary = RequestSummary(id: "1", method: "POST", url: "https://a:b@api.example.com/login?token=t", host: "api.example.com", startedAt: .now)
        let detail = RequestDetail(
            summary: summary,
            requestHeaders: [HTTPHeader(name: "Authorization", value: "Bearer secret1")],
            requestBody: BodyPayload(body: Data(#"{"password":"p"}"#.utf8), contentType: "application/json", maxBytes: 1000),
            responseHeaders: [HTTPHeader(name: "Set-Cookie", value: "sid=s; Path=/")],
            responseBody: BodyPayload(body: Data(#"{"access_token":"\#(jwt)","user":"ann"}"#.utf8), contentType: "application/json", maxBytes: 1000)
        )
        let masked = masker.mask(detail)
        let encoded = (try? JSONValue(encoding: masked).compactString()) ?? ""
        for secret in ["secret1", "a:b@", "\"p\"", "sid=s;", jwt] {
            #expect(!encoded.contains(secret), "leaked \(secret)")
        }
        #expect(masked.responseBody?.data.contains("ann") == true)
        #expect(masked.summary.url == "https://•••• (masked, 3 chars)@api.example.com/login?token=•••• (masked, 1 chars)")
    }

    @Test func testScriptResultLogsAreMasked() {
        let result = TestScriptResult(outcome: .answered, status: 200, logs: ["got \(jwt)"], error: nil)
        #expect(masker.mask(result).logs == ["got •••• (masked, \(jwt.count) chars)"])
    }

    @Test func binaryBodiesPassThrough() {
        let body = BodyPayload(body: Data([0xFF, 0xFE, 0x00]), contentType: "image/png", maxBytes: 100)
        #expect(body.encoding == .base64)
        #expect(masker.maskBody(body) == body)
    }

    @Test func bodyPayloadTruncatesOnCharacterBoundary() {
        let body = BodyPayload(body: Data("aé".utf8), contentType: "text/plain", maxBytes: 2)  // "a" + first byte of "é"
        #expect(body.encoding == .text)
        #expect(body.data == "a")
        #expect(body.truncated)
        #expect(body.size == 3)
    }
}
