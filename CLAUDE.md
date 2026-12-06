# CLAUDE.md

Own macOS app «Sniffer» (not for the App Store; runs only on the owner's Macs: built and tested on the personal Mac, then cloned from a private GitHub repo and installed on the work Mac). Proxy tools such as Charles are allowed at the owner's work; Sniffer replaces a paid Proxyman licence. An HTTP(S) debugging proxy in the spirit of Proxyman (https://proxyman.com): capture traffic from the iOS Simulator, the Mac and later a real iPhone, inspect requests and responses, and change them. Own name, icon and design — no copying of Proxyman's branding.

**Language:** everything in the project is English — code, comments, UI copy, docs, CLAUDE.md, commits, design. The owner chats in Russian; reply to them in Russian.

Main use: debugging the owner's apps and their backends, in the iOS Simulator first.

## Stack

- macOS 26.0+, Swift 6, SwiftUI + AppKit where SwiftUI falls short (big tables, text views), MainActor by default (`SWIFT_DEFAULT_ACTOR_ISOLATION`). Copy `project.yml` shape from `~/Documents/SimKit` / `~/Documents/iCleaner`.
- Not sandboxed (`ENABLE_APP_SANDBOX = NO`): the app sets the system proxy, listens on a local port, installs its root certificate into simulators.
- Proxy core: SwiftNIO (`swift-nio`, `swift-nio-ssl`, `swift-nio-extras`) in the local package `Packages/SnifferCore` — HTTP/1.1 first, HTTP/2 later. HTTPS = man-in-the-middle with an own root CA generated on first launch (`swift-certificates` / `swift-crypto`), leaf certificates per host, cached.
- Root CA private key lives in the Keychain, never in files or logs. Certificate into simulators: `xcrun simctl keychain <udid> add-root-cert`.
- Simulator apps use the Mac system proxy (confirmed: Proxyman on this Mac sees simulator traffic that way). Default port is NOT 9090 (Proxyman uses it); pick a free one and make it configurable.
- System proxy on/off: a root launch daemon installed from the app with one admin password prompt (no SMAppService: it needs Apple signing). Always restore the previous proxy settings, including bypass domains, on stop, on quit, when the app's connection drops, and at next launch after a crash.
- **No Apple account on the work Mac.** Builds are ad-hoc signed (`CODE_SIGN_IDENTITY=-`, no team), installed with `make install` from source. Nothing may require a team ID, provisioning profile, Developer ID or notarization.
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

- **Features, then design, then code.** Before the first line of app code:
  1. agree the features with the owner (who, what, screens, flows, MVP or later) in `docs/features.md`;
  2. design the screens in Claude Design (Artifact, `guide` with `intent: "design"`), show the owner, iterate until «ok»;
  3. put the design link in «Design» below.
- Work Mac: no captured traffic leaves the Mac. MCP hands data to the agent's model provider — secrets are masked by default. Rules containing real responses are never committed to public repos.
- Security: the root CA private key lives only in the Keychain. Captured traffic (tokens, cookies) is never written to shared logs. System proxy changes are always rolled back.
- Any OS change (system proxy, certificates in the Keychain or simulators) happens only on an explicit owner action, with an undo.
- `security-auditor` is required for changes to TLS, certificates, proxy settings, the helper and the MCP/control socket.
- No marketing or promotion suggestions.
- Verification workflow from the global CLAUDE.md: reviewers live in `.claude/agents/`.

## Design

Canvas (draft, owner approved going ahead 2026-12-06): https://claude.ai/artifact/NP1ykb4pjNMeAvLyACjsni — main window, Rules (folders, Map Local, scripts, MCP), setup, menu bar. Dark theme; mockups use Inter + JetBrains Mono, the app uses SF / SF Mono.


## Tasks in Notion (owner says «прочитай notion»)

Tickets live in the Notion database **Tasks**: https://www.notion.so/d5f80f39b76f4dc399fcf277fb9b6ffa (data source `collection://4722a712-ac7c-4f7c-9a76-dff904ce76dd`). This repo's tickets: `Project = "Sniffer"`.
Fields: `Status` (Todo → In progress → Review → Done), `Priority` (Critical > High > Medium > Low), `ID` (TASK-n), `Описание` (text), `Скрины` (files).

When the owner says «прочитай notion» (read Notion) or «возьми тикет» (take a ticket). `Описание` and `Скрины` below are the real Notion field names:
1. Query this repo's tickets with `Status = Todo`, sorted Critical → High → Medium → Low, then oldest first. Show the list in a few lines.
2. Take the top one, unless the owner names one (`TASK-12`).
3. Fetch the ticket: `Описание` (task text), `Скрины` (files property — download each and look at it), page body, comments. Images inside comments are NOT readable via the API; if the owner put one there, ask them to move it to `Скрины`.
4. Unclear ticket → ask in chat, don't guess. Can't proceed → comment why and leave it in `Todo`.
5. Set `Status = In progress`. Do the work under the usual verification workflow (reviewers, tests).
6. Finish: comment on the ticket (what changed, how to check, reviewers run, what's still open, commit/PR link), set `Status = Review`.
7. Never set Done — the owner does. Don't edit the ticket's title/description or delete tickets unless asked.
