<p align="center">
  <img src="Sniffer/Assets.xcassets/AppIcon.appiconset/icon_512x512@2x.png" width="160" alt="Sniffer icon: a hedgehog sniffing the air">
</p>

<h1 align="center">Sniffer</h1>

<p align="center">
  <b>A local HTTP(S) debugging proxy for macOS.</b><br>
  See what your iOS Simulator and Mac apps send, decode HTTPS, rewrite responses with rules,<br>
  and let your coding agent do the digging over MCP.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-26%2B-000?logo=apple" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <img src="https://img.shields.io/badge/SwiftNIO-proxy-1f6feb" alt="SwiftNIO">
  <img src="https://img.shields.io/badge/MCP-ready-8957e5" alt="MCP ready">
  <img src="https://img.shields.io/badge/Apple%20account-not%20needed-2ea043" alt="No Apple account needed">
</p>

---

Everything stays on your Mac: no accounts, no analytics, no network calls of its own. Built from source in one command,
ad-hoc signed — no Apple Developer account, no notarization.

## What it does

| | |
|---|---|
| **Capture** | Every booted iOS Simulator and any Mac app, through the system proxy. Each request is tagged with the app that sent it: `iPhone 17 Pro → MyApp`, `Safari`. |
| **Decode HTTPS** | A root CA of your own, generated on first launch; its private key never leaves the Keychain. One click installs it into simulators (and Android emulators/devices over `adb`). Decode per domain or per app. |
| **Inspect** | Headers, query, cookies, bodies. JSON as a tree, images inline, body search, copy as cURL. Fast with thousands of rows. |
| **Map Local** | Answer a request from a file: status, headers, body, delay. The request never reaches the server. |
| **Map Remote · Block** | Send `prod` to `localhost:3000`, or answer 403 / drop the connection. |
| **Scripts** | JavaScript hooks `onRequest` / `onResponse` with state between requests and JWT helpers — enough for multi-step flows like a faked 2FA challenge. |
| **Rule folders** | Plain JSON + body files on disk: edit by hand, keep in git, share a folder as one `.snifferrules` file. |
| **Agent access (MCP)** | A coding agent lists traffic, reads requests, writes and tests rules. Secrets are masked; agent-made rules start disabled. |

## Install

Needs macOS 26+, Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
git clone https://github.com/gloomikon/Sniffer.git && cd Sniffer
make doctor         # optional: checks Xcode, SDK, xcodegen and port 9190
make install        # Release build → /Applications/Sniffer.app
open /Applications/Sniffer.app
```

Update later with `git pull && make install`.

**Setting up a Mac with a coding agent?** Point it at [INSTALL.md](INSTALL.md): commands, checks, the steps to hand
to a person (passwords) and troubleshooting.

## First run

1. The **Welcome to Sniffer** window (opens on first launch; later Window → Welcome to Sniffer) sets everything up with one button:
   - installs the system proxy helper (one admin password prompt). It points the Mac's web proxy at Sniffer and puts your
     previous settings back when you turn it off, quit Sniffer, or Sniffer crashes;
   - installs Sniffer's root certificate on the booted simulators (later: Certificate → Install Certificate on iOS → Simulators…; for Android: Install Certificate on Android → Devices & Emulators…).
2. macOS asks for your login password because Sniffer uses the «Sniffer Root CA key» in your Keychain («export» only reads
   its public half; the private key is non-extractable). Click **Always Allow**. If you click Deny, quit and reopen Sniffer to be asked again.
3. Check that Tools → **Override macOS Proxy** is on (⌥⌘O toggles it) and use your app in the simulator.
4. HTTPS starts encrypted. Select a request and click **Enable only this domain** (⌥↩) or **Enable all domains from "App"**.
   Tools → SSL Proxying List shows what is decoded.

After each rebuild (`make install` again) repeat steps 1–2 once: the helper and the Keychain key only trust the exact build they were set up for.

Quick check from a terminal: `curl -x http://127.0.0.1:9190 http://example.com`.

## Rules

Rules live in folders under `~/Library/Application Support/Sniffer/Rules` as plain files, so you can keep them in git
(never commit real tokens or real customer data). From a captured request: right-click → Map Local from This Response… or Script from This Request….

A script that pretends the user has a subscription:

```js
function onResponse(req, res, ctx) {
  const body = res.json()
  body.plan = "premium"
  body.expiresAt = "2099-01-01T00:00:00Z"
  res.setJSON(body)
}
```

Full script API and file format: [`Packages/SnifferRules/SCRIPTING.md`](Packages/SnifferRules/SCRIPTING.md).

## Coding agents (MCP)

Settings → Agent → turn on agent access. Then connect any MCP client to the stdio server inside the app:

```bash
claude mcp add sniffer -- "/Applications/Sniffer.app/Contents/MacOS/sniffer-mcp"   # Claude Code
codex mcp add sniffer -- "/Applications/Sniffer.app/Contents/MacOS/sniffer-mcp"    # Codex
```

Settings → Agent shows the command or JSON config for other clients (Gemini CLI, Cursor, …).

Then ask things like *“why does the profile screen spin forever?”* or *“make the app think the subscription expired”*:
the agent finds the request, writes a rule, tests it on the captured response, and you switch it on.

Whatever the agent reads goes to its model provider. By default tokens, cookies, secret-looking fields, public IP
addresses and signed URL paths are masked; rules the agent creates start disabled, and it can't change rules you made.

Masking protects what goes through these tools. An agent that can also run shell commands as you can read files as you,
including the iPhone pairing key.

## Limits

- Traffic with no app shown («System process») comes from macOS services running as root, which Sniffer can't attribute.
- Apps that pin certificates, and HTTP/3 (QUIC) traffic, can't be decoded.
- HTTP/1.1 today; HTTP/2 and WebSocket frames are on the list.

## How it's built

SwiftUI + AppKit app, a SwiftNIO proxy core, a JavaScriptCore rule engine and an MCP server, as local Swift packages:

```
Packages/SnifferCore    proxy, TLS interception, certificates
Packages/SnifferRules   rule store, matching, scripts
Packages/SnifferMCP     control socket + stdio MCP server
Packages/SnifferLink    encrypted link to Sniffer on an iPhone
SnifferHelper           root launch daemon that sets and restores the system proxy
```

Build and test commands: [`CLAUDE.md`](CLAUDE.md). Scope: [`docs/features.md`](docs/features.md). Architecture: [`docs/plan.md`](docs/plan.md).
