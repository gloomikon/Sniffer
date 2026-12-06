import Foundation
import Testing
@testable import SnifferControl

@Suite("SecretMasker hardening")
struct MaskerHardeningTests {
    let masker = SecretMasker.standard
    let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.c2lnbmF0dXJlLXZhbHVl"

    // MARK: Item 1 — mask before cutting, loose fallback

    @Test func maskBeforeCutHidesTokenSplitByTheCut() {
        let secret = String(repeating: "S", count: 200)
        let body = Data(#"{"user":"ann","access_token":"\#(secret)","more":"x"}"#.utf8)
        let payload = BodyPayload(body: body, contentType: "application/json", maxBytes: 60, masker: masker)
        #expect(payload.truncated)
        #expect(payload.encoding == .text)
        #expect(!payload.data.contains("SSSS"))
        #expect(payload.data.utf8.count <= 60)
        #expect(payload.size == body.count)
    }

    @Test func noMaskerKeepsOldBehaviour() {
        let payload = BodyPayload(body: Data("hello".utf8), contentType: "text/plain", maxBytes: 3, masker: nil)
        #expect(payload == BodyPayload(body: Data("hello".utf8), contentType: "text/plain", maxBytes: 3))
    }

    @Test func unterminatedJSONStringAtEnd() {
        let cut = #"{"user":"ann","access_token":"abcdef"#
        #expect(masker.maskBody(cut, contentType: "application/json") == #"{"user":"ann","access_token":"•••• (masked, 6 chars)"#)
    }

    @Test func ndjson() {
        let text = "{\"id\":1,\"token\":\"t-one\"}\n{\"id\":2,\"refreshToken\":\"t-two\"}\n"
        let masked = masker.maskBody(text, contentType: "application/x-ndjson")
        #expect(!masked.contains("t-one") && !masked.contains("t-two"))
        #expect(masked.contains(#""id":2"#))
    }

    @Test func serverSentEvents() {
        let text = "event: auth\ndata: {\"session\":\"abc123\",\"ok\":true}\n\ndata: key=zzz\n\n"
        let masked = masker.maskBody(text, contentType: "text/event-stream")
        #expect(!masked.contains("abc123"))
        #expect(!masked.contains("zzz"))
        #expect(masked.contains("\"ok\":true"))
    }

    @Test func xssiPrefixedJSONIsMaskedStructurally() {
        let text = ")]}'\n{\"token\":\"secret-value\",\"n\":1}"
        let masked = masker.maskBody(text, contentType: "application/json")
        #expect(masked.hasPrefix(")]}'\n{"))
        #expect(!masked.contains("secret-value"))
        #expect(masked.contains("\"n\":1"))
    }

    @Test func numbersAndAssignmentsInText() {
        #expect(masker.maskLoose(#"oops "password": 123456, "count": 3"#) == #"oops "password": •••• (masked, 6 chars), "count": 3"#)
        #expect(masker.maskLoose("retry with api_key=abc123&page=2") == "retry with api_key=•••• (masked, 6 chars)&page=2")
    }

    @Test func escapedJSONInsideAString() throws {
        let body = #"{"payload":"{\"token\":\"inner-secret\",\"a\":1}"}"#
        let masked = try #require(masker.maskJSON(body))
        #expect(!masked.contains("inner-secret"))
        let loose = masker.maskLoose(#"log: {\"token\":\"inner-secret\"}"#)
        #expect(!loose.contains("inner-secret"))
    }

    // MARK: Item 7 — headers, fragments, names

    @Test func urlHeaders() {
        let headers = masker.maskHeaders([
            HTTPHeader(name: "Location", value: "myapp://cb#access_token=abc&state=ok"),
            HTTPHeader(name: "Referer", value: "https://x.com/?code=1&token=t"),
            HTTPHeader(name: "Content-Location", value: "https://u:p@x.com/"),
            HTTPHeader(name: "Link", value: #"<https://x.com/page?token=t2>; rel="next""#),
        ])
        #expect(headers[0].value == "myapp://cb#access_token=•••• (masked, 3 chars)&state=ok")
        #expect(headers[1].value == "https://x.com/?code=1&token=•••• (masked, 1 chars)")
        #expect(headers[2].value == "https://•••• (masked, 3 chars)@x.com/")
        #expect(headers[3].value == #"<https://x.com/page?token=•••• (masked, 2 chars)>; rel="next""#)
    }

    @Test func urlFragmentIsMaskedLikeAQuery() {
        #expect(masker.maskURL("https://app.example.com/cb?x=1#access_token=abc&expires_in=3600")
            == "https://app.example.com/cb?x=1#access_token=•••• (masked, 3 chars)&expires_in=3600")
        #expect(masker.maskURL("https://example.com/docs#section-2") == "https://example.com/docs#section-2")
    }

    @Test func newFieldNames() {
        for name in ["signature", "sig", "credential", "credentials", "secretKey", "secret_access_key",
                     "AccessKeyId", "cookie", "bearer", "hmac_key", "X-Amz-Signature"] {
            #expect(masker.isSensitiveFieldName(name), "\(name)")
        }
    }

    @Test func headerNamesUseFieldNameRules() {
        for name in ["X-Session-Id", "X-Auth", "X-CSRF", "X-XSRF-TOKEN", "X-Sig", "X-Credential"] {
            #expect(masker.isSensitiveHeaderName(name), "\(name)")
        }
        for name in ["Accept", "Content-Type", "User-Agent", "X-Request-Id", ":authority"] {
            #expect(!masker.isSensitiveHeaderName(name), "\(name)")
        }
    }

    // MARK: Item 8 — binary bodies

    @Test func binaryBodiesWithMasking() {
        let bytes = Data([0x89, 0x50, 0xFF, 0xFE, 0x00, 0x01])
        let image = BodyPayload(body: bytes, contentType: "image/png", maxBytes: 100, masker: masker)
        #expect(image.encoding == .base64)
        #expect(image.data == bytes.base64EncodedString())

        let proto = BodyPayload(body: bytes, contentType: "application/x-protobuf", maxBytes: 100, masker: masker)
        #expect(proto.encoding == .text)
        #expect(proto.data == "binary body withheld (6 bytes)")

        let unknown = BodyPayload(body: bytes, contentType: nil, maxBytes: 100, masker: masker)
        #expect(unknown.data == "binary body withheld (6 bytes)")

        // octet-stream that is actually text goes through text masking.
        let textual = BodyPayload(body: Data("token=abc".utf8), contentType: "application/octet-stream", maxBytes: 100, masker: masker)
        #expect(textual.encoding == .text)
        #expect(textual.data == "token=•••• (masked, 3 chars)")
    }

    @Test func maskingAnExistingBase64Payload() {
        let bytes = Data([0xFF, 0xFE, 0x01])
        let proto = BodyPayload(body: bytes, contentType: "application/grpc", maxBytes: 100)
        #expect(masker.maskBody(proto).data == "binary body withheld (3 bytes)")
        let audio = BodyPayload(body: bytes, contentType: "audio/mpeg", maxBytes: 100)
        #expect(masker.maskBody(audio) == audio)
    }

    // MARK: Item 9 — script source

    @Test func scriptSourceIsMasked() {
        let source = """
        const apiToken = "sk_live_abcdefghijklmnopqrstuvwxyz";
        const greeting = "hello there, this is a long harmless string";
        res.headers["Authorization"] = 'Bearer 0123456789abcdefghijkl';
        const short = { key: "tiny" };
        const json = '{"password":"hunter2"}';
        res.body = JSON.stringify({ premium: true });
        """
        let masked = masker.maskScriptSource(source)
        #expect(!masked.contains("sk_live_"))
        #expect(!masked.contains("0123456789abcdefghijkl"))
        #expect(!masked.contains("hunter2"))
        #expect(masked.contains("hello there, this is a long harmless string"))
        #expect(masked.contains(#"key: "tiny""#))
        #expect(masked.contains("premium: true"))
        #expect(masked.components(separatedBy: "\n").count == 6)
    }

    @Test func ruleMaskingCoversScriptSource() {
        let rule = RuleDTO(id: "1", folder: "f", name: "n", enabled: false, kind: .script, pattern: "*", patternKind: .wildcard,
                           createdBy: .user, script: ScriptPayload(source: "const token = \"\(jwt)\";"))
        #expect(masker.mask(rule).script?.source.contains(jwt) == false)
    }
}
