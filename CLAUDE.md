# CLAUDE.md

Sniffer is a macOS HTTP(S) debugging proxy: capture traffic from the iOS Simulator and Mac apps, inspect requests and responses, and rewrite them with rules (Map Local, JavaScript scripts). A local MCP server lets a coding agent read traffic and set up rules. Not for the App Store; built from source with `make install`.

**Language:** everything in the repo is English — code, comments, UI copy, docs, commits.

Scope: `docs/features.md`. Implementation plan and milestones: `docs/plan.md`.

## Stack

- macOS 26.0+, Swift 6, SwiftUI + AppKit where SwiftUI falls short (big tables, text views), MainActor by default (`SWIFT_DEFAULT_ACTOR_ISOLATION`). Copy `project.yml` shape from `~/Documents/SimKit` / `~/Documents/iCleaner`.
- Not sandboxed (`ENABLE_APP_SANDBOX = NO`): the app sets the system proxy, listens on a local port, installs its root certificate into simulators.
- Proxy core: SwiftNIO (`swift-nio`, `swift-nio-ssl`, `swift-nio-extras`) in the local package `Packages/SnifferCore` — HTTP/1.1 first, HTTP/2 later. HTTPS = man-in-the-middle with an own root CA generated on first launch (`swift-certificates` / `swift-crypto`), leaf certificates per host, cached.
- Root CA private key lives in the Keychain, never in files or logs. Certificate into simulators: `xcrun simctl keychain <udid> add-root-cert`.
- Simulator apps use the Mac system proxy. Default port is 9190 (9090 is often taken by other proxies); configurable.
- System proxy on/off: a root launch daemon installed from the app with one admin password prompt (no SMAppService: it needs Apple signing). Always restore the previous proxy settings, including bypass domains, on stop, on quit, when the app's connection drops, and at next launch after a crash.
- **No Apple account required.** Builds are ad-hoc signed (`CODE_SIGN_IDENTITY=-`, no team), installed with `make install` from source. Nothing may require a team ID, provisioning profile, Developer ID or notarization.
- No backend, no analytics. Captured traffic stays local (may contain tokens).
- XcodeGen: `project.yml` is the source of truth; `Sniffer.xcodeproj` is generated and not in git.
- Bundle ID `com.gloomikon.sniffer` (Debug: `com.gloomikon.sniffer.debug`).

## Build

Not scaffolded yet. When `project.yml` exists:

```bash
xcodegen generate                                   # `make open` = generate + open in Xcode
xcodebuild -project Sniffer.xcodeproj -scheme Sniffer -destination 'platform=macOS' \
  -derivedDataPath build.noindex CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Sniffer.xcodeproj -scheme Sniffer -destination 'platform=macOS' \
  -derivedDataPath build.noindex CODE_SIGNING_ALLOWED=NO test   # unit tests (Swift Testing)
open "build.noindex/Build/Products/Debug/Sniffer Debug.app"
```

Keep these commands up to date: the `verifier` agent reads them.

## Rules

- Security: the root CA private key lives only in the Keychain, never in files or logs. Captured traffic (tokens, cookies) is never written to shared logs and never leaves the Mac. MCP masks secrets by default.
- Any OS change (system proxy, certificates in the Keychain or simulators) happens only on an explicit user action, with an undo. System proxy changes are always rolled back.
- `security-auditor` is required for changes to TLS, certificates, proxy settings, the helper and the MCP/control socket.
- Verification workflow: reviewers live in `.claude/agents/`.
