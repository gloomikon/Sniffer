import Foundation
import Testing
@testable import SnifferControl

@Suite("SecretMasker: IP addresses and path tokens")
struct MaskerIPAndPathTokenTests {
    let masker = SecretMasker.standard
    let off = SecretMasker(masksIPAddresses: false, masksPathTokens: false)
    let signed = "a6836101e6e02312e9e6d1d2d6106f8d:2026121921:V3hLSm1HbTVCSkFUSXprMGVCTktzT0t3cFF3azhrbS9M=="

    // MARK: IP

    @Test func publicIPv4IsMaskedInText() {
        #expect(masker.maskText("client 93.184.216.34 connected") == "client •••• (masked, 13 chars) connected")
    }

    @Test func privateAndVersionLikeIPv4StayReadable() {
        for text in ["127.0.0.1", "10.0.0.5", "192.168.1.20", "172.20.3.4", "169.254.1.1", "100.64.0.9",
                     "Chrome/158.0.0.0", "v1.2.3.4", "999.1.1.1", "1.2.3.4.5", "224.0.0.251"] {
            #expect(masker.maskText(text) == text, "\(text)")
        }
    }

    @Test func ipNamedFieldsAreMaskedWhateverTheValue() {
        let html = #"initPlayer({"geo_ip":"2001:db8::1","geo_iso":"UA"})"#
        let masked = masker.maskBody(html, contentType: "text/html")
        #expect(!masked.contains("2001:db8::1"))
        #expect(masked.contains(#""geo_iso":"UA""#))
        #expect(masker.maskHeaderValue(name: "X-Forwarded-For", value: "203.0.113.7, 10.0.0.1") == "•••• (masked, 21 chars)")
        #expect(masker.maskHeaderValue(name: "X-Real-IP", value: "fe80::1") == "•••• (masked, 7 chars)")
        let json = masker.maskJSON(#"{"ip":"8.8.8.8","zip":"12345","tooltip":"x"}"#)!
        #expect(json.contains(#""zip":"12345""#) && json.contains(#""tooltip":"x""#) && !json.contains("8.8.8.8"))
    }

    @Test func ipMaskingCanBeTurnedOff() {
        #expect(off.maskText("from 93.184.216.34") == "from 93.184.216.34")
        #expect(off.maskHeaderValue(name: "X-Real-IP", value: "93.184.216.34") == "93.184.216.34")
    }

    // MARK: Path tokens

    @Test func signedPathSegmentIsMaskedInURL() {
        let url = "https://stream.example.one/\(signed)/1/5/2v0g4.mp4:hls:manifest.m3u8?t=1"
        let masked = masker.maskURL(url)
        #expect(masked == "https://stream.example.one/\(SecretMasker.mask(signed))/1/5/2v0g4.mp4:hls:manifest.m3u8?t=1")
    }

    @Test func escapedURLsInsideTextAreMasked() {
        let text = #"{"streams":"[360p]https:\/\/stream.example.one\/"# + signed + #"\/1\/2v0g4.mp4 or https:\/\/b.example\/x"}"#
        let masked = masker.maskText(text)
        #expect(!masked.contains("V3hLSm1H"))
        #expect(masked.contains(#"https:\/\/stream.example.one\/•••• (masked, "#))
        #expect(masked.contains(#"\/1\/2v0g4.mp4 or https:\/\/b.example\/x"#))
    }

    @Test func ordinaryPathSegmentsStay() {
        for url in [
            "https://example.com/series/drama/18662-dryan-2016.html",
            "https://api.example.com/users/550e8400-e29b-41d4-a716-446655440000/orders",
            "https://example.com/this-is-a-very-long-slug-with-words-2024-and-more",
            "https://example.com/ThisIsAVeryLongControllerNameWithoutDigits/x",
            "https://static.example.ac/uploads/fotos/2025/1/30/t03626ba249dbvu27o64f.jpg",
        ] {
            #expect(masker.maskURL(url) == url, "\(url)")
        }
    }

    @Test func hostIsNeverTreatedAsPath() {
        let host = "https://a6836101e6e02312e9e6d1d2d6106f8d.cdn.example.net/x"
        #expect(masker.maskURL(host) == host)
    }

    @Test func pathTokenMaskingCanBeTurnedOffAndIsIdempotent() {
        let url = "https://s.example/\(signed)/a.mp4"
        #expect(off.maskURL(url) == url)
        let once = masker.maskURL(url)
        #expect(masker.maskURL(once) == once)
    }

    // MARK: Review regressions

    @Test func escapedURLWithPlainURLInQueryStillMasksPath() {
        let text = #"{"u":"https:\/\/cdn.example\/"# + signed + #"\/a.mp4?next=https://x.example/y"}"#
        #expect(!masker.maskText(text).contains("V3hLSm1H"))
    }

    @Test func summaryHostIsMasked() {
        let summary = RequestSummary(id: "1", method: "GET", url: "http://93.184.216.34:8080/api", host: "93.184.216.34",
                                     status: nil, durationMs: nil, size: nil, clientApp: nil, ruleBadges: [], startedAt: Date())
        let masked = masker.mask(summary)
        #expect(masked.host == "•••• (masked, 13 chars)")
        #expect(!masked.url.contains("93.184"))
        #expect(off.mask(summary).host == "93.184.216.34")
    }

    @Test func hexIdsAndCommitsStay() {
        for url in [
            "https://api.example.com/users/550e8400e29b41d4a716446655440000/orders",
            "https://github.com/o/r/commit/0123456789abcdef0123456789abcdef01234567",
        ] {
            #expect(masker.maskURL(url) == url, "\(url)")
        }
    }

    @Test func versionsStayReadable() {
        #expect(masker.maskHeaderValue(name: "X-App-Version", value: "2.3.1.45") == "2.3.1.45")
        #expect(masker.maskHeaderValue(name: "User-Agent", value: "MyApp/2.3.1.45 (iPhone)") == "MyApp/2.3.1.45 (iPhone)")
        #expect(masker.maskJSON(#"{"version":"1.2.3.4"}"#) == #"{"version":"1.2.3.4"}"#)
        // An IP-named field inside still masks.
        #expect(!masker.maskJSON(#"{"build":{"ip":"8.8.8.8"}}"#)!.contains("8.8.8.8"))
        // A URL host is not a version.
        #expect(masker.maskText("see http://93.184.216.34/x") == "see http://•••• (masked, 13 chars)/x")
    }

    @Test func trailingPunctuationIsKept() {
        let masked = masker.maskText("see https://cdn.example/\(signed). Then")
        #expect(masked.hasSuffix("). Then"))
        #expect(masked.contains("(masked, \(signed.count) chars)"))
    }
}
