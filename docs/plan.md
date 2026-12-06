# Sniffer — implementation plan

Source of truth for scope: `docs/features.md`. Design: link in `CLAUDE.md`.

## Architecture

- `Packages/SnifferCore` — local SwiftPM package, no UI. Built and tested with `swift test` (fast, no Xcode project needed).
  - `ProxyServer` — SwiftNIO server on 127.0.0.1:9090. HTTP/1.1 forward proxy (absolute-form requests) and `CONNECT` tunnels.
    For a CONNECT host on the decode list: terminate TLS with a leaf cert, parse HTTP/1.1 inside, forward to the real host over TLS
    (with normal certificate validation via NIOSSL + system trust roots). Hosts not on the list: blind byte tunnel, logged as one CONNECT row.
    ALPN offers `http/1.1` only, so clients never pick HTTP/2 through us (HTTP/2 later).
  - `CertificateAuthority` — P-256 root CA generated with `swift-certificates`/`swift-crypto` on first use.
    Private key stored only in the Keychain (generic password item, this-device-only, not synced). Leaf certs per host signed on demand,
    cached in memory (LRU). Root cert (public part) exported as DER/PEM for installing.
  - `Exchange` model — request/response (method, url, headers, body, status, timings, sizes, client process, rule applied).
    Bodies capped in memory (e.g. 10 MB per body, the rest dropped with a flag). Traffic lives only in memory for MVP (no disk), cleared on quit.
  - `ClientResolver` — maps a connection's source port to a PID (libproc: `proc_listpids` + `proc_pidfdinfo` socket info), then PID to
    executable path. Paths under `~/Library/Developer/CoreSimulator/Devices/<udid>/` → simulator device + app name (device name from `simctl list -j`, cached).
  - `RulesStore` — folders on disk `~/Library/Application Support/Sniffer/Rules/<folder>/` with `folder.json` + `<rule>.json` + body/script files.
    File watcher reloads on change. Rule kinds: `mapLocal` (pattern, method, status, headers, body file), `script` (pattern, JS file).
  - `ScriptEngine` — JavaScriptCore, one `JSContext` per rule, runs off the main actor with a timeout; `onRequest(req)`, `onResponse(req, res)`, `console.log`.
  - `SimulatorCertInstaller` — `xcrun simctl list -j devices booted`, `simctl keychain <udid> add-root-cert <pem>`, and removal via `simctl keychain <udid> reset` is too broad — instead track what we installed and re-add/remove only ours (check what `simctl keychain` supports at implementation time).
  - `ControlServer` — Unix domain socket in `~/Library/Application Support/Sniffer/control.sock`, mode 0600, JSON-RPC, used by the MCP binary.
- `SnifferMCP` — executable target in the same package: stdio MCP server, translates tool calls to `ControlServer` calls. Copied into the app bundle.
- `SnifferHelper` — root launch daemon (`/Library/LaunchDaemons/com.gloomikon.sniffer.helper.plist` + binary in `/Library/PrivilegedHelperTools/`), installed by the app with one `osascript … with administrator privileges` prompt. No SMAppService: builds are ad-hoc signed, no Apple account. XPC Mach service. Only operations: read current proxy settings, set web/secure proxy to 127.0.0.1:<port> on enabled services, restore saved settings. Caller check: code signature identifier + path `/Applications/Sniffer.app` (ad-hoc has no team ID, so the helper's power is kept minimal by design).
- `Sniffer` app — SwiftUI shell, `NSTableView` (via `NSViewRepresentable`) for the request list (thousands of rows), `NSTextView` for bodies.
  Observable `TrafficStore` on the main actor, fed in batches (every ~100 ms) from the proxy.

## Milestones (each ends with build + tests + reviewers)

0. **Spike — DONE 2026-12-06 by evidence:** an existing proxy tool on the dev Mac (system proxy 127.0.0.1:9090) shows simulator apps (iOS 27.0). Still unverified: what bypasses (Firestore gRPC, localhost, background URLSession, WebView) — check with Sniffer itself in milestone 2. Original idea: Proves the core assumption before building on it: system proxy on (`networksetup -setwebproxy/-setsecurewebproxy <service> 127.0.0.1 8080`), mitmproxy running, its CA added with `simctl keychain <udid> add-root-cert`. Run the owner's apps in the simulator and note what shows up and what bypasses (Firestore gRPC, localhost, background URLSession, WebView). Restore proxy settings incl. bypass list after. Needs the owner's explicit go (OS changes).

1. **Scaffold + plain capture.** project.yml, package, HTTP forward proxy + CONNECT blind tunnel, TrafficStore, bare table + detail (full design after the owner's ok). Dev-only proxy toggle via `osascript … with administrator privileges` + `networksetup` until the helper exists. Verify: `curl -x http://127.0.0.1:9090 http://example.com` and `https://…` appear in the list.
2. **HTTPS decoding.** CA generation in Keychain, leaf certs, MITM for decode-list hosts, Setup screen: trust root in Mac login keychain (`security add-trusted-cert`, user prompt), install/remove in booted simulators. Client attribution (simulator → app). Verify: `curl --cacert root.pem -x … https://example.com` decoded; a booted simulator's Safari request shows decoded.
3. **System proxy via helper.** SMAppService daemon + XPC, save/restore previous settings, crash recovery at next launch, restore on quit. Verify: toggle on → simulator app traffic shows up with no manual config; quit → settings back.
4. **Rules.** Folders on disk, Map Local, scripts, Rules screen, «Map Local…»/«Script…» from a captured request, rule badges. Verify with unit tests + curl.
5. **MCP.** ControlServer + SnifferMCP + Settings toggle, masking of secrets, agent rules start disabled. Verify with `claude mcp add` and a scripted MCP session.
6. **Polish.** Menu bar extra, filters (type chips, query syntax), pins, copy as cURL/URL/body, JSON tree.

## Review changes (plan-challenger, 2026-12-06)

- Helper restores proxy settings (incl. bypass domains) as soon as the XPC connection to the app drops, not only at next launch. Network services added later get covered on change.
- Simulator CA removal: `simctl keychain` has no remove; delete our row by SHA-256 from `<device>/data/Library/Keychains/TrustStore.sqlite` (`tsettings`) and reboot the device. `add-root-cert` needs a booted device.
- Root CA key: non-extractable Keychain key, signing through `SecKey`; never raw bytes. Leaf certs: DNS SAN, serverAuth EKU, validity ≤ 825 days.
- Signing: ad-hoc everywhere (must install on Macs without an Apple account). Consequence: after each rebuild the Keychain asks once to allow the new build to use the CA key («Always Allow»). Debug and Release share one CA via a shared Keychain item label (decide in milestone 2). Install path: `make install` (Release build → `/Applications/Sniffer.app`).
- Client attribution: once per accepted connection, cached by port. Simulator device from the process env (`SIMULATOR_UDID` via `KERN_PROCARGS2`), not the path; User-Agent as fallback.
- MCP masking covers headers, query strings, JSON bodies (`access_token`, `refreshToken`, `key`…), `test_script` results and `console.log`.
- Total memory cap for captured traffic, not only per body.

## Security design (security-auditor, milestone 1 review)

- **Stable local signing identity:** a self-signed code-signing certificate in the login keychain (no Apple account), used for Debug, Release and the helper. Keychain ACL and the helper's caller check pin it; a key-access prompt after a rebuild then means something is wrong. `make install` creates it once if missing.
- **Hardened runtime on** (works with ad-hoc / self-signed) so other processes can't inject into Sniffer and use the CA key.
- **Root CA:** non-extractable, unlocked-only, this-device-only. Trust on the Mac itself is opt-in (simulators cover the main case); when on, `-p ssl` only, short lifetime, "Remove trust" button. Upstream TLS keeps full validation, never falls back.
- **Helper:** caller checked by XPC audit token + pinned certificate (not PID, not path — `/Applications` is admin-writable). Binary copied to `/Library/PrivilegedHelperTools/` as `root:wheel 0755`, never run from the bundle. Accepts only 127.0.0.1 + fixed port, checks the listener belongs to the caller. SCPreferences or `Process` with argument arrays, never shell strings. Proxy set to literal `127.0.0.1`, only after Sniffer's bind succeeded.
- **Network mode (real iPhone):** opt-in, proxy password or device allowlist, block loopback/link-local/private targets by resolved address.
- **Control socket / MCP:** socket in a 0700 directory created with umask 0077, peer uid check, unlink only our own stale socket. Captured bodies are prompt-injection input: MCP has no tool that enables rules or exports unmasked data; enabling stays UI-only. JavaScriptCore scripts get no network/file access, keep a timeout. Strip `user:pass@` from URLs and mask `Proxy-Authorization` in MCP/HAR.
- **Clipboard:** copy actions use `NSPasteboard` with `.currentHostOnly` (no Universal Clipboard).

## Deferred from milestone 1 review

- Stream request bodies upstream instead of buffering (now capped at 100 MB → 413).
- Idle timeouts (IdleStateHandler) for slow clients, silent upstreams and idle tunnels; cap on open connections.
- Forward upstream trailers. Close child channels in `ProxyServer.stop()`.
- Test for response back-pressure with a slow reader.
- Hardened runtime is Release-only (Debug must load the test bundle).

## Risks / open questions

- `security add-trusted-cert` for the user domain shows a system password prompt — acceptable (explicit owner action).
- Default proxy port must not clash with other proxies on 9090 — pick e.g. 9190, configurable.
- Apps with certificate pinning or HTTP/3 (QUIC) bypass decoding. QUIC: system proxy does not cover UDP; most iOS apps fall back to TCP when QUIC fails, but URLSession may use HTTP/3 to hosts that advertise it — check in milestone 2 whether it bypasses the proxy.
